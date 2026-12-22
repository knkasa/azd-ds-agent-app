import json
import logging
import sqlite3
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime, timedelta
from pathlib import Path
from unittest.mock import AsyncMock, Mock
from uuid import uuid4

import httpx2
import pytest
from fastapi.testclient import TestClient
from openai import APIStatusError, APITimeoutError

from src.error_history import ErrorHistory
from src.logging_config import (
    LOGGER_NAME,
    HistoryHandler,
    SafeRotatingFileHandler,
    configure_logging,
    log_event,
)
from src.main import create_app
from src.settings import Settings


def store():
    return ErrorHistory(Path(Settings().log_directory) / "errors.sqlite3")


def assert_failure(response, operation, stage, code):
    rows = [
        row
        for row in store().read(limit=100)
        if row.get("request_id") == response.headers["x-request-id"]
    ]
    assert len(rows) == 1
    row = rows[0]
    assert row["operation"] == operation
    assert row["stage"] == stage
    assert row["error_code"] == code
    assert "exception_message" not in row
    persisted = json.dumps(rows) + (store().path.parent / "backend.log").read_text()
    assert "PRIVATE_SENTINEL" not in persisted
    return row


@pytest.mark.parametrize(
    ("operation", "stage"),
    [
        ("search", "search"),
        ("generation", "grounded_generation"),
        ("planning", "query_planning"),
    ],
)
@pytest.mark.parametrize("status", [401, 403, 429, 503])
def test_provider_failures_persist_once(
    configured, bundle, response_factory, monkeypatch, operation, stage, status
):
    monkeypatch.setenv("RAG_MAX_RETRIES", "0")
    error = APIStatusError(
        "PRIVATE_SENTINEL",
        response=httpx2.Response(
            status, request=httpx2.Request("POST", "https://provider.test/?token=PRIVATE_SENTINEL")
        ),
        body={"secret": "PRIVATE_SENTINEL"},
    )
    if operation == "search":
        bundle.search.search.side_effect = error
    else:

        async def respond(**request):
            schema = request["text"]["format"]["name"]
            if schema == "search_plan" and operation == "generation":
                return response_factory(
                    text=json.dumps({"search_query": json.loads(request["input"])["question"]})
                )
            assert schema == ("search_plan" if operation == "planning" else "grounded_answer")
            raise error

        bundle.openai.responses.create.side_effect = respond
    factory = AsyncMock(return_value=bundle)
    with TestClient(create_app(client_factory=factory)) as client:
        response = client.post("/api/chat", json={"question": "PRIVATE_SENTINEL"})
        assert response.status_code == 503
    code = "upstream_throttled" if status == 429 else "service_unavailable"
    assert response.json()["error"]["code"] == code
    assert "PRIVATE_SENTINEL" not in response.text
    row = assert_failure(response, "chat", stage, code)
    assert row["upstream_status_code"] == status
    assert row["exception_type"] == "APIStatusError"
    factory.assert_awaited_once()
    bundle.close.assert_awaited_once()
    assert bundle.search.search.await_count == (0 if operation == "planning" else 1)
    assert [
        call.kwargs["text"]["format"]["name"]
        for call in bundle.openai.responses.create.await_args_list
    ] == (["search_plan", "grounded_answer"] if operation == "generation" else ["search_plan"])


def test_timeout_persists(configured, bundle, monkeypatch):
    monkeypatch.setenv("RAG_MAX_RETRIES", "0")
    bundle.search.search.side_effect = APITimeoutError(
        request=httpx2.Request("POST", "https://provider.test")
    )
    factory = AsyncMock(return_value=bundle)
    with TestClient(create_app(client_factory=factory)) as client:
        response = client.post("/api/chat", json={"question": "PRIVATE_SENTINEL"})
    assert response.status_code == 504
    assert response.json()["error"]["code"] == "upstream_timeout"
    assert_failure(response, "chat", "search", "upstream_timeout")
    factory.assert_awaited_once()
    bundle.search.search.assert_awaited_once()
    bundle.openai.responses.create.assert_awaited_once()
    assert bundle.openai.responses.create.await_args.kwargs["text"]["format"]["name"] == (
        "search_plan"
    )
    bundle.close.assert_awaited_once()


def test_invalid_requests_have_queryable_counts():
    with TestClient(create_app()) as client:
        for _ in range(4):
            assert client.post("/api/chat", json={"question": ""}).status_code == 422
    assert store().read(summary=True) == [
        {
            "event": "operation_failed",
            "operation": "chat",
            "error_code": "invalid_request",
            "count": 4,
        }
    ]


def test_configuration_and_client_initialization_failures(configured):
    with TestClient(
        create_app(client_factory=AsyncMock(side_effect=RuntimeError("PRIVATE_SENTINEL")))
    ) as client:
        response = client.post("/api/chat", json={"question": "PRIVATE_SENTINEL"})
    row = assert_failure(response, "chat", "client_initialization", "configuration_unavailable")
    assert row["exception_type"] == "RuntimeError"


def test_readiness_failure_persists_without_credentials():
    with TestClient(create_app()) as client:
        response = client.get("/ready")
        assert response.status_code == 503
    assert_failure(
        response, "configuration", "configuration_validation", "configuration_unavailable"
    )


def test_unexpected_failures_do_not_leak_between_requests():
    app = create_app()

    @app.get("/crash")
    def crash():
        raise ValueError("PRIVATE_SENTINEL")

    with TestClient(app) as client:
        response = client.get("/crash?token=PRIVATE_SENTINEL")
        assert response.status_code == 500
        assert client.get("/health").status_code == 200
    row = assert_failure(response, "request", "request", "internal_error")
    assert row["exception_type"] == "ValueError"
    assert len(store().read()) == 1


def test_preview_failure_records_original_exception(configured):
    documents = Mock()
    documents.prepare.side_effect = sqlite3.OperationalError("PRIVATE_SENTINEL")
    with TestClient(create_app(document_factory=Mock(return_value=documents))) as client:
        response = client.get("/api/sources/test/pdf")
        assert response.status_code == 500
    row = assert_failure(response, "preview", "pdf_delivery", "internal_error")
    assert row["exception_type"] == "OperationalError"


def test_history_retention_and_restart(tmp_path):
    history = ErrorHistory(tmp_path / "errors.sqlite3", max_rows=3, retention_days=2)
    history.initialize()
    for index in range(5):
        history.append(
            {
                "timestamp": datetime.now(UTC).isoformat(),
                "event": "operation_failed",
                "operation": "chat",
                "error_code": "upstream_timeout",
                "request_id": str(index),
            }
        )
    assert [row["request_id"] for row in history.read()] == ["4", "3", "2"]
    assert history.read(summary=True)[0]["count"] == 3
    with sqlite3.connect(history.path) as db:
        db.execute(
            "UPDATE errors SET timestamp=? WHERE id=(SELECT MIN(id) FROM errors)",
            ((datetime.now(UTC) - timedelta(days=3)).isoformat(),),
        )
    history.initialize()
    assert len(ErrorHistory(history.path).read()) == 2


def test_rotating_files_are_bounded():
    config = Settings(LOG_MAX_BYTES=1024, LOG_BACKUP_COUNT=2)
    configure_logging(config)
    for index in range(60):
        log_event("operation_failed", operation="chat", request_id=str(index))
    for handler in logging.getLogger(LOGGER_NAME).handlers:
        handler.flush()
    files = list(Path(config.log_directory).glob("backend.log*"))
    assert len(files) == 3
    assert all(path.stat().st_size <= 1024 for path in files)
    for path in files:
        assert all(
            json.loads(line)["event"] == "operation_failed"
            for line in path.read_text().splitlines()
        )


def test_persistence_failures_are_explicit(monkeypatch, capsys):
    configure_logging()
    handlers = logging.getLogger(LOGGER_NAME).handlers
    file_handler = next(h for h in handlers if isinstance(h, SafeRotatingFileHandler))
    history_handler = next(h for h in handlers if isinstance(h, HistoryHandler))
    monkeypatch.setattr(
        file_handler, "shouldRollover", Mock(side_effect=OSError("PRIVATE_SENTINEL"))
    )
    monkeypatch.setattr(
        history_handler.history,
        "append",
        Mock(side_effect=sqlite3.OperationalError("PRIVATE_SENTINEL")),
    )
    log_event("operation_failed", operation="chat")
    output = capsys.readouterr()
    assert "log_file_write_failed" in output.err
    assert "error_history_write_failed" in output.err
    assert "PRIVATE_SENTINEL" not in output.out + output.err


def payload():
    return {"event": "ui_crash", "operation": "ui", "reference_id": str(uuid4())}


def test_client_reports_deduplication_rate_limit_and_correlation(monkeypatch):
    clock = Mock(return_value=100.0)
    monkeypatch.setattr("src.main.monotonic", clock)
    related = str(uuid4())
    report = {**payload(), "request_id": related}
    with TestClient(create_app()) as client:
        for _ in range(2):
            assert client.post("/api/client-errors", json=report).status_code == 204
        assert len(store().read()) == 1
        row = store().read()[0]
        assert row["event"] == "client_error_failed"
        assert row["related_request_id"] == related
        for _ in range(29):
            assert client.post("/api/client-errors", json=payload()).status_code == 204
        assert client.post("/api/client-errors", json=payload()).status_code == 429
        assert len(store().read(limit=100)) == 30
        clock.return_value = 161.0
        assert client.post("/api/client-errors", json=payload()).status_code == 204


@pytest.mark.parametrize(
    "report",
    [
        {**payload(), "message": "PRIVATE_SENTINEL"},
        {**payload(), "reference_id": "PRIVATE_SENTINEL"},
        {**payload(), "event": "PRIVATE_SENTINEL"},
        {**payload(), "request_id": "PRIVATE_SENTINEL"},
        {**payload(), "operation": "upload"},
    ],
)
def test_report_validation_never_persists_arbitrary_fields(report):
    with TestClient(create_app()) as client:
        response = client.post("/api/client-errors", json=report)
        assert response.status_code == 422
        assert "PRIVATE_SENTINEL" not in response.text
    assert store().read() == []


def test_report_bounds_and_cross_site_rejection():
    with TestClient(create_app()) as client:
        assert (
            client.post(
                "/api/client-errors",
                content=b"x" * 1025,
                headers={"content-type": "application/json"},
            ).status_code
            == 413
        )
        assert (
            client.post(
                "/api/client-errors", json=payload(), headers={"sec-fetch-site": "cross-site"}
            ).status_code
            == 403
        )
    assert store().read() == []


def test_inspection_cli_is_read_only(monkeypatch, capsys):
    from src.error_history import main

    with TestClient(create_app()) as client:
        client.get("/ready")
    capsys.readouterr()
    monkeypatch.setattr(
        "sys.argv",
        [
            "error_history",
            "--directory",
            str(store().path.parent),
            "--summary",
        ],
    )
    main()
    assert json.loads(capsys.readouterr().out)[0]["count"] == 1
    assert len(store().read()) == 1


def test_concurrent_requests_do_not_share_failure_state():
    app = create_app()

    @app.get("/crash")
    def crash():
        raise ValueError("PRIVATE_SENTINEL")

    with TestClient(app) as client, ThreadPoolExecutor(max_workers=4) as executor:
        responses = list(
            executor.map(lambda index: client.get("/crash" if index % 2 else "/ready"), range(10))
        )
    rows = {row["request_id"]: row for row in store().read(limit=100)}
    assert len(rows) == 10
    for index, response in enumerate(responses):
        row = rows[response.headers["x-request-id"]]
        assert row["operation"] == ("request" if index % 2 else "configuration")
        assert row["stage"] == ("request" if index % 2 else "configuration_validation")


def test_history_setup_failure_is_explicit(tmp_path, capsys):
    blocked = tmp_path / "file"
    blocked.write_text("not a directory")
    configure_logging(Settings(LOG_DIRECTORY=str(blocked / "logs")))
    log_event("request_completed", status_code=200)
    output = capsys.readouterr()
    assert "local_log_ownership_failed" in output.err
    assert "request_completed" in output.out
    assert str(blocked) not in output.out + output.err


def test_missing_history_inspection_does_not_create_database(tmp_path, monkeypatch, capsys):
    from src.error_history import main

    missing = tmp_path / "missing"
    monkeypatch.setattr("sys.argv", ["error_history", "--directory", str(missing)])
    with pytest.raises(SystemExit) as error:
        main()
    assert error.value.code == 1
    assert "Error history is unavailable" in capsys.readouterr().err
    assert not missing.exists()


def test_cloud_default_creates_no_files_and_never_serializes_exception(
    monkeypatch, tmp_path, capsys
):
    monkeypatch.delenv("LOCAL_DIAGNOSTICS_ENABLED")
    config = Settings(LOG_DIRECTORY=str(tmp_path / "unused"))
    assert config.local_diagnostics_enabled is False
    with TestClient(create_app(settings=config)) as client:
        response = client.get("/ready")
        assert response.status_code == 503
    lines = [json.loads(line) for line in capsys.readouterr().out.splitlines() if line.strip()]
    assert any(line["event"] == "operation_failed" for line in lines)
    assert all("exception_message" not in line for line in lines)
    assert not (tmp_path / "unused").exists()


def test_all_console_exception_messages_are_excluded(configured, bundle, monkeypatch, capsys):
    monkeypatch.delenv("LOCAL_DIAGNOSTICS_ENABLED")
    monkeypatch.setenv("RAG_MAX_RETRIES", "0")
    bundle.search.search.side_effect = RuntimeError("PRIVATE_SENTINEL unknown document text")
    factory = AsyncMock(return_value=bundle)
    with TestClient(create_app(client_factory=factory)) as client:
        assert client.post("/api/chat", json={"question": "different question"}).status_code == 502
    output = capsys.readouterr()
    assert "PRIVATE_SENTINEL" not in output.out + output.err
    assert "exception_message" not in output.out
    assert "RuntimeError" in output.out
    failures = [
        record
        for line in output.out.splitlines()
        if line.strip() and (record := json.loads(line))["event"] == "chat_failed"
    ]
    assert len(failures) == 1
    assert failures[0]["stage"] == "search"
    assert failures[0]["exception_type"] == "RuntimeError"
    factory.assert_awaited_once()
    bundle.search.search.assert_awaited_once()
    bundle.openai.responses.create.assert_awaited_once()
    assert bundle.openai.responses.create.await_args.kwargs["text"]["format"]["name"] == (
        "search_plan"
    )
    bundle.close.assert_awaited_once()


def test_local_log_ownership_blocks_second_process_and_releases_on_close(tmp_path):
    from src.local_log_lock import LocalLogLock

    configure_logging(Settings(LOCAL_DIAGNOSTICS_ENABLED=False))
    owner = LocalLogLock(tmp_path)
    code = (
        "import sys; from pathlib import Path; "
        "from src.local_log_lock import LocalLogLock; "
        "lock = LocalLogLock(Path(sys.argv[1])); lock.close()"
    )
    try:
        blocked = subprocess.run(
            [sys.executable, "-c", code, str(tmp_path)],
            capture_output=True,
            timeout=15,
            check=False,
        )
        assert blocked.returncode != 0
    finally:
        owner.close()
    released = subprocess.run(
        [sys.executable, "-c", code, str(tmp_path)],
        capture_output=True,
        timeout=15,
        check=False,
    )
    assert released.returncode == 0


def test_second_local_writer_falls_back_to_console(monkeypatch, capsys):
    monkeypatch.setattr(
        "src.logging_config.LocalLogLock", Mock(side_effect=OSError("PRIVATE_SENTINEL"))
    )
    configure_logging()
    log_event("operation_failed", operation="chat")
    output = capsys.readouterr()
    assert "local_log_ownership_failed" in output.err
    assert "operation_failed" in output.out
    assert "PRIVATE_SENTINEL" not in output.out + output.err
    assert not any(
        isinstance(handler, HistoryHandler) for handler in logging.getLogger(LOGGER_NAME).handlers
    )


def test_history_viewer_uses_explicit_env_file_and_directory_override(
    tmp_path, monkeypatch, capsys
):
    from src.error_history import main

    directory = tmp_path / "custom"
    history = ErrorHistory(directory / "errors.sqlite3")
    history.initialize()
    history.append(
        {
            "timestamp": datetime.now(UTC).isoformat(),
            "event": "operation_failed",
            "operation": "chat",
            "error_code": "upstream_timeout",
        }
    )
    env_file = tmp_path / ".env"
    env_file.write_text(
        f"LOG_DIRECTORY='{directory}'\nUNRELATED_SECRET=PRIVATE_SENTINEL\n", encoding="utf-8"
    )
    monkeypatch.delenv("LOG_DIRECTORY")
    monkeypatch.setattr("sys.argv", ["error_history", "--env-file", str(env_file), "--summary"])
    main()
    assert json.loads(capsys.readouterr().out)[0]["count"] == 1
    monkeypatch.setenv("LOG_DIRECTORY", str(tmp_path / "wrong"))
    monkeypatch.setattr(
        "sys.argv",
        [
            "error_history",
            "--env-file",
            str(env_file),
            "--directory",
            str(directory),
            "--summary",
        ],
    )
    main()
    assert json.loads(capsys.readouterr().out)[0]["count"] == 1


def test_history_viewer_missing_env_file_has_explicit_error(tmp_path, monkeypatch, capsys):
    from src.error_history import main

    monkeypatch.setattr("sys.argv", ["error_history", "--env-file", str(tmp_path / "missing")])
    with pytest.raises(SystemExit) as error:
        main()
    assert error.value.code == 1
    assert "environment file could not be read" in capsys.readouterr().err
