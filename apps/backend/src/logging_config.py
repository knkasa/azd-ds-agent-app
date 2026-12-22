"""Allowlisted JSON logs with bounded, redacted exception summaries, never payloads."""

import json
import logging
import os
import re
import sqlite3
import sys
from datetime import UTC, datetime
from logging.handlers import RotatingFileHandler
from pathlib import Path
from urllib.parse import quote

from .diagnostics import capture_failure, current_diagnostics
from .error_history import ErrorHistory
from .errors import BackendError, upstream_status_code
from .local_log_lock import LocalLogLock
from .settings import Settings

LOGGER_NAME = "rag_backend"
_FIELDS = (
    "request_id",
    "route",
    "status_code",
    "duration_ms",
    "stage",
    "error_code",
    "exception_type",
    "exception_message",
    "upstream_status_code",
    "operation",
    "code_location",
    "reference_id",
    "related_request_id",
    "attempt",
    "retry_delay_seconds",
)
_SDK_LOGGERS = (
    "azure",
    "openai",
    "httpx",
    "httpx2",
    "httpcore",
    "httpcore2",
    "msal",
    "urllib3",
    "agent_framework",
)


def _exception_message(error: Exception, question: str) -> str:
    """Do not log SDK bodies, headers, URLs, credentials, or the submitted question."""
    try:
        message = str(error)
    except Exception:
        return "Exception message unavailable."
    sensitive = {question, question.strip()} - {""}
    sensitive.update(
        value
        for name, value in os.environ.items()
        if value and re.search(r"(?i)secret|password|token|key|connection_string|sas", name)
    )
    # Inspect the original text first: replacements/truncation can destroy later
    # credential labels or leave a sensitive prompt prefix in an otherwise safe log.
    for value in sensitive:
        for variant in (value, json.dumps(value)[1:-1], quote(value, safe="")):
            if variant in message:
                return "Exception message omitted (contains sensitive input)."
    # SDK status exceptions commonly append a JSON body. Do not serialize or log it.
    message = re.sub(r"(?s)[{\[].*", "[payload omitted]", message)
    message = re.sub(
        r"(?is)\b(?:request|response)[ _-]?(?:body|headers|content)\s*[:=].*",
        "[payload omitted]",
        message,
    )
    message = re.sub(
        r"(?s)-----BEGIN [^-]*PRIVATE KEY-----.*?-----END [^-]*PRIVATE KEY-----",
        "[private key omitted]",
        message,
    )
    message = re.sub(
        r"(?im)\b(?:authorization|proxy-authorization|cookie|set-cookie)\s*[:=][^\r\n]*",
        "[header omitted]",
        message,
    )
    message = re.sub(r"(?i)\b(?:Bearer|Basic)\s+[^\s,;]+", "[credential omitted]", message)
    message = re.sub(r"\beyJ[\w-]*\.[\w-]+\.[\w-]+\b", "[token omitted]", message)
    message = re.sub(r"(?i)https?://[^\s\"'<>]+", "[URL omitted]", message)
    message = re.sub(
        r"(?i)\b[\w.-]*(?:key|token|password|secret|signature|sig|connection_string|sas)"
        r"[\w.-]*\s*[:=]\s*(?:\"[^\"]*\"|'[^']*'|[^\s,;]+)",
        "[credential omitted]",
        message,
    )
    return " ".join(message.split())[:1024] or "Exception message omitted."


def log_chat_failure(
    error: Exception,
    *,
    request_id: str,
    stage: str,
    status_code: int,
    error_code: str,
    question: str,
) -> None:
    capture_failure(error, stage)
    state = current_diagnostics.get()
    fields: dict[str, str | int | float] = {
        "request_id": request_id,
        "route": "/api/chat",
        "stage": state.stage if state and state.exception_type else stage,
        "operation": "chat",
        "status_code": status_code,
        "error_code": error_code,
        "exception_type": type(error).__name__,
    }
    upstream_status = upstream_status_code(error)
    if not isinstance(error, BackendError) and type(upstream_status) is int:
        fields["upstream_status_code"] = upstream_status
    if state:
        if state.upstream_status_code is not None:
            fields["upstream_status_code"] = state.upstream_status_code
        fields["exception_type"] = state.exception_type or type(error).__name__
        fields["code_location"] = state.code_location
        state.logged = True
    # No exc_info/traceback, SDK response body, headers, or request object.
    logging.getLogger(LOGGER_NAME).log(
        logging.ERROR if status_code >= 500 else logging.WARNING,
        "",
        extra={"event": "chat_failed", **fields},
    )


class JsonFormatter(logging.Formatter):
    def __init__(self, *, persistent: bool = True):
        super().__init__()
        self.persistent = persistent

    def format(self, record: logging.LogRecord) -> str:
        payload = {
            "timestamp": datetime.now(UTC).isoformat(),
            "level": record.levelname,
            "event": getattr(record, "event", "server_event"),
        }
        for name in _FIELDS:
            if self.persistent and name == "exception_message":
                continue
            if hasattr(record, name):
                payload[name] = getattr(record, name)
        state = current_diagnostics.get()
        if state and state.account_id:
            payload["account_id"] = state.account_id
        return json.dumps(payload, ensure_ascii=True)


def _sink_failure(event: str) -> None:
    # Never use logging recursively or print a failed record/exception to stderr.
    sys.stderr.write(json.dumps({"level": "ERROR", "event": event}) + "\n")


class SafeRotatingFileHandler(RotatingFileHandler):
    def handleError(self, record: logging.LogRecord) -> None:
        _sink_failure("log_file_write_failed")


class HistoryHandler(logging.Handler):
    def __init__(self, history: ErrorHistory):
        super().__init__(logging.WARNING)
        self.history = history
        self.setFormatter(JsonFormatter(persistent=True))

    def emit(self, record: logging.LogRecord) -> None:
        try:
            self.history.append(json.loads(self.format(record)))
        except (OSError, ValueError, sqlite3.Error):
            _sink_failure("error_history_write_failed")


def configure_logging(settings: Settings | None = None) -> None:
    config = settings or Settings()
    logger = logging.getLogger(LOGGER_NAME)
    for previous in logger.handlers:
        previous.close()
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter())
    handlers: list[logging.Handler] = [handler]
    handlers.extend(_local_handlers(config))
    logger.handlers = handlers
    logger.setLevel(logging.INFO)
    logger.propagate = False

    # Uvicorn access logs otherwise include raw paths/query strings. Exceptions can
    # contain response bodies, so only our explicit operational fields are emitted.
    for name in ("uvicorn", "uvicorn.error"):
        server_logger = logging.getLogger(name)
        server_logger.handlers = handlers
        server_logger.propagate = False
    access = logging.getLogger("uvicorn.access")
    access.handlers = [logging.NullHandler()]
    access.propagate = False
    access.disabled = True
    for name in (*_SDK_LOGGERS, *tuple(logging.Logger.manager.loggerDict)):
        if any(name == prefix or name.startswith(prefix + ".") for prefix in _SDK_LOGGERS):
            sdk_logger = logging.getLogger(name)
            sdk_logger.handlers = [logging.NullHandler()]
            sdk_logger.setLevel(logging.CRITICAL + 1)
            sdk_logger.propagate = False
            sdk_logger.disabled = True


def _local_handlers(config: Settings) -> list[logging.Handler]:
    if not config.local_diagnostics_enabled:
        return []
    directory = Path(config.log_directory).resolve()
    try:
        owner = LocalLogLock(directory)
    except OSError:
        _sink_failure("local_log_ownership_failed")
        return []
    handlers: list[logging.Handler] = []
    try:
        file_handler = SafeRotatingFileHandler(
            directory / "backend.log",
            maxBytes=config.log_max_bytes,
            backupCount=config.log_backup_count,
            encoding="utf-8",
        )
        file_handler.setFormatter(JsonFormatter(persistent=True))
        handlers.append(file_handler)
    except OSError:
        _sink_failure("log_file_setup_failed")
    try:
        history = ErrorHistory(
            directory / "errors.sqlite3",
            max_rows=config.error_history_max_rows,
            retention_days=config.error_history_retention_days,
        )
        history.initialize()
        handlers.append(HistoryHandler(history))
    except (OSError, sqlite3.Error):
        _sink_failure("error_history_setup_failed")
    # Release ownership only after all local writers have been closed.
    handlers.append(owner)
    return handlers


def log_event(event: str, *, level: int | None = None, **fields: str | int | float) -> None:
    safe_fields = {key: value for key, value in fields.items() if key in _FIELDS}
    if level is None:
        level = logging.WARNING if event.endswith("_failed") else logging.INFO
    if level not in {logging.DEBUG, logging.INFO, logging.WARNING, logging.ERROR, logging.CRITICAL}:
        raise ValueError("Unsupported structured log level.")
    logging.getLogger(LOGGER_NAME).log(level, "", extra={"event": event, **safe_fields})


def log_request_failure(
    error: Exception,
    *,
    request_id: str,
    route: str,
    operation: str,
    status_code: int,
    error_code: str,
) -> None:
    capture_failure(error, "request")
    state = current_diagnostics.get()
    if state and state.logged:
        return
    fields: dict[str, str | int | float] = {
        "request_id": request_id,
        "route": route,
        "operation": operation,
        "status_code": status_code,
        "error_code": error_code,
        "stage": state.stage if state else "request",
        "exception_type": state.exception_type if state else type(error).__name__,
    }
    if state:
        fields["code_location"] = state.code_location
        if state.upstream_status_code is not None:
            fields["upstream_status_code"] = state.upstream_status_code
        state.logged = True
    logging.getLogger(LOGGER_NAME).log(
        logging.ERROR if status_code >= 500 else logging.WARNING,
        "",
        extra={"event": "operation_failed", **fields},
    )
