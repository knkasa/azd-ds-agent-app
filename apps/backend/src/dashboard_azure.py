"""Azure log queries and private Blob persistence; never return raw log JSON."""

from contextlib import suppress
from datetime import UTC, datetime

import requests
from azure.core.exceptions import HttpResponseError, ResourceExistsError, ResourceNotFoundError
from azure.storage.blob import BlobLeaseClient, ContainerClient, ContentSettings
from pydantic import ValidationError

from .clients import Credential
from .dashboard_models import (
    BatchState,
    BatchSummary,
    LogEntry,
    LogLevel,
    LogsPage,
    OperationalLog,
    classify,
)
from .settings import Settings

CONTAINER = "diagnostics"
FAILURES = """
| where event in ('chat_failed', 'operation_failed', 'client_error_failed')
| where route !startswith '/api/diagnostics'
| where event != 'client_error_failed' or isempty(tostring(entry.related_request_id))
| extend key = request_id
"""


class DashboardUnavailable(RuntimeError):
    pass


class AzureLogs:
    def __init__(self, settings: Settings, credential: Credential):
        self.settings = settings
        self.credential = credential
        self.session = requests.Session()
        self.session.trust_env = False

    def close(self) -> None:
        self.session.close()

    def base(self, hours: int, *, require_request: bool = True) -> str:
        # Both workspace and app identifiers are validated before this object is created.
        return f"""
ContainerAppConsoleLogs_CL
| where TimeGenerated > ago({hours}h)
| where ContainerAppName_s == '{self.settings.diagnostics_backend_name}'
| extend entry = parse_json(Log_s), ingested_at = ingestion_time()
| extend event = tostring(entry.event), request_id = tostring(entry.request_id),
    operation = tostring(entry.operation), stage = tostring(entry.stage),
    route = tostring(entry.route), error_code = tostring(entry.error_code)
{("| where request_id matches regex '^[a-f0-9-]{36}$'" if require_request else "")}
| extend key = strcat(request_id, ':', event)
"""

    def operational(
        self, hours: int, level: LogLevel | None, offset: int, until: datetime
    ) -> LogsPage:
        anchor = until.astimezone(UTC).isoformat()
        query = (
            self.base(hours, require_request=False).replace(
                f"TimeGenerated > ago({hours}h)", f"TimeGenerated > datetime({anchor}) - {hours}h"
            )
            + f"""
| where TimeGenerated <= datetime({anchor}) and ingested_at <= datetime({anchor})
| where TimeGenerated > datetime({anchor}) - {hours}h
| where isnotempty(event)
| where route !startswith '/api/diagnostics'
| extend level = toupper(tostring(entry.level))
| where level in ('DEBUG', 'INFO', 'WARNING', 'ERROR', 'CRITICAL')
"""
        )
        if level is not None:
            query += f"| where level == '{level}'\n"
        query += f"""
| order by TimeGenerated desc, _ItemId desc
| serialize row_number = row_number()
| where row_number > {offset} and row_number <= {offset + 201}
| project timestamp=TimeGenerated, level, event,
    request_id=iff(request_id matches regex '^[a-f0-9-]{{36}}$', request_id, ''),
    operation, stage, error_code, exception_type=tostring(entry.exception_type),
    status_code=coalesce(toint(entry.status_code), 0),
    duration_ms=coalesce(todouble(entry.duration_ms), 0.0)
"""
        try:
            entries = [
                OperationalLog.model_validate({**row, "request_id": row["request_id"] or None})
                for row in self.query(query)
            ]
        except ValidationError as error:
            raise DashboardUnavailable(
                "Azure operational log metadata failed validation."
            ) from error
        return LogsPage(
            until=until, offset=offset, entries=entries[:200], has_more=len(entries) > 200
        )

    def query(self, query: str) -> list[dict]:
        token = self.credential.get_token("https://api.loganalytics.io/.default")
        response = self.session.post(
            f"https://api.loganalytics.azure.com/v1/workspaces/"
            f"{self.settings.diagnostics_workspace_id}/query",
            headers={"Authorization": f"Bearer {token.token}"},
            json={"query": query},
            timeout=(5, 15),
            allow_redirects=False,
        )
        if response.status_code != 200:
            raise DashboardUnavailable("Azure logs could not be queried.")
        try:
            body = response.json()
            if "error" in body or len(body["tables"]) != 1:
                raise DashboardUnavailable("Azure returned an incomplete log query.")
            table = body["tables"][0]
            names = [column["name"] for column in table["columns"]]
            return [dict(zip(names, row, strict=True)) for row in table["rows"]]
        except (KeyError, TypeError, ValueError) as error:
            raise DashboardUnavailable("Azure returned invalid log query data.") from error

    @staticmethod
    def projection() -> str:
        return """
| project timestamp=TimeGenerated, ingested_at, key, event, request_id, operation, stage,
    error_code, exception_type=tostring(entry.exception_type),
    status_code=coalesce(toint(entry.status_code), 0),
    duration_ms=coalesce(todouble(entry.duration_ms), 0.0),
    account_id=iff(tostring(entry.account_id) == 'shared-app', 'shared-app', 'system')
"""

    def entries(self, query: str) -> list[LogEntry]:
        try:
            return [classify(LogEntry.model_validate(row)) for row in self.query(query)]
        except ValidationError as error:
            raise DashboardUnavailable("Azure log metadata failed validation.") from error

    def errors(self, hours: int) -> list[LogEntry]:
        return self.entries(
            self.base(hours)
            + FAILURES
            + "| summarize arg_min(TimeGenerated, *) by key\n"
            + "| top 200 by TimeGenerated desc\n"
            + self.projection()
        )

    def groups(self, hours: int) -> list[dict]:
        # Group all matching failures, not only the latest 200 displayed records.
        return self.query(
            self.base(hours)
            + FAILURES
            + """
| summarize arg_min(TimeGenerated, *) by key
| extend category = case(
    error_code in ('invalid_request', 'unknown_category', 'http_error'), 'input',
    error_code == 'configuration_unavailable', 'configuration',
    stage == 'search', 'search', stage == 'grounded_generation', 'generation',
    operation == 'preview', 'preview', stage == 'frontend', 'frontend', 'other'),
    status_code = coalesce(toint(entry.status_code), 0)
| extend severity = case(status_code >= 500, 'high', category == 'frontend', 'medium', 'low')
| summarize count=count() by category, severity, error_code
"""
        )

    def activity(self, hours: int) -> list[LogEntry]:
        return self.entries(
            self.base(hours)
            + """
| where tostring(entry.account_id) == 'shared-app'
| where event in ('request_received', 'processing_started', 'processing_completed',
    'request_completed', 'chat_failed', 'operation_failed', 'client_error_failed')
| summarize arg_min(TimeGenerated, *) by key
| top 200 by TimeGenerated desc
"""
            + self.projection()
        )

    def next_errors(self, state: BatchState) -> list[LogEntry]:
        if len(state.pending) == 20:
            return []
        # Cursor keys come from validated metadata, never user query parameters.
        since = state.since.astimezone(UTC).isoformat()
        if state.key and any(c not in "abcdefghijklmnopqrstuvwxyz0123456789_:-" for c in state.key):
            raise DashboardUnavailable("Invalid persisted diagnostics cursor.")
        return self.entries(
            self.base(720)
            + FAILURES
            + f"""
| summarize arg_min(ingested_at, *) by key
| where ingested_at <= ago(2m)
| where ingested_at > datetime({since})
    or (ingested_at == datetime({since}) and key > '{state.key}')
| order by ingested_at asc, key asc
| take {20 - len(state.pending)}
"""
            + self.projection()
        )


class BlobHistory:
    def __init__(self, settings: Settings, credential: Credential):
        self.container = ContainerClient(
            f"https://{settings.storage_account_name}.blob.core.windows.net",
            CONTAINER,
            credential=credential,
            retry_total=0,
            connection_timeout=5,
            read_timeout=10,
            logging_enable=False,
        )
        self.state_blob = self.container.get_blob_client("state.json")

    def close(self) -> None:
        self.container.close()

    def lease(self) -> BlobLeaseClient | None:
        try:
            self.state_blob.get_blob_properties()
        except ResourceNotFoundError:
            with suppress(ResourceExistsError):
                self.state_blob.upload_blob(
                    BatchState(since=datetime.now(UTC)).model_dump_json(), overwrite=False
                )
        lease = BlobLeaseClient(self.state_blob)
        try:
            lease.acquire(lease_duration=60)
        except HttpResponseError as error:
            if error.error_code == "LeaseAlreadyPresent":
                return None
            raise
        return lease

    def state(self, lease: BlobLeaseClient | None = None) -> BatchState:
        try:
            if self.state_blob.get_blob_properties(lease=lease).size > 100_000:
                raise DashboardUnavailable("Diagnostics state exceeds its size limit.")
            data = self.state_blob.download_blob(lease=lease, max_concurrency=1).readall()
        except ResourceNotFoundError:
            if lease is not None:
                raise
            return BatchState(since=datetime.now(UTC))
        if len(data) > 100_000:
            raise DashboardUnavailable("Diagnostics state exceeds its size limit.")
        return BatchState.model_validate_json(data)

    def save(self, state: BatchState, lease: BlobLeaseClient) -> None:
        self.state_blob.upload_blob(
            state.model_dump_json(),
            overwrite=True,
            lease=lease,
            content_settings=ContentSettings(content_type="application/json"),
        )

    def summary(self, identifier: str) -> BatchSummary | None:
        blob = self.container.get_blob_client(f"summaries/{identifier}.json")
        try:
            if blob.get_blob_properties().size > 100_000:
                raise DashboardUnavailable("Diagnostics summary exceeds its size limit.")
            data = blob.download_blob(max_concurrency=1).readall()
        except ResourceNotFoundError:
            return None
        if len(data) > 100_000:
            raise DashboardUnavailable("Diagnostics summary exceeds its size limit.")
        return BatchSummary.model_validate_json(data)

    def add_summary(self, summary: BatchSummary) -> None:
        # Deterministic batch IDs make committed summaries idempotent after a crash.
        with suppress(ResourceExistsError):
            self.container.upload_blob(
                name=f"summaries/{summary.id}.json",
                data=summary.model_dump_json(),
                overwrite=False,
                content_settings=ContentSettings(content_type="application/json"),
                metadata={"created": summary.created_at.isoformat()},
            )

    def recent(self, state: BatchState) -> list[BatchSummary]:
        summaries = []
        for identifier in state.recent_ids:
            summary = self.summary(identifier)
            if summary is not None:
                summaries.append(summary)
        return summaries
