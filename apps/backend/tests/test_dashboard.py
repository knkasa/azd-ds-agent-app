"""Offline tests for authentication, real batch thresholds and durable recovery."""

import json
from datetime import UTC, datetime, timedelta
from threading import Event
from types import SimpleNamespace
from unittest.mock import Mock
from uuid import uuid4

import bcrypt
import pytest
from azure.core.exceptions import HttpResponseError, ResourceNotFoundError
from fastapi.testclient import TestClient

from src.dashboard import DashboardService
from src.dashboard_azure import AzureLogs, BlobHistory, DashboardUnavailable
from src.dashboard_models import BatchState, DashboardSnapshot, LogEntry, LogsPage, classify
from src.main import create_app
from src.settings import Settings

PASSWORD = "dashboard-test-only-password"
HASH = bcrypt.hashpw(PASSWORD.encode(), bcrypt.gensalt(rounds=12)).decode()


def config() -> Settings:
    return Settings(
        DIAGNOSTICS_ENABLED=True,
        DIAGNOSTICS_BASIC_AUTH_SECRET=f"operator:{HASH}",
        DIAGNOSTICS_WORKSPACE_ID=str(uuid4()),
        DIAGNOSTICS_BACKEND_NAME="ca-backend-test",
        AZURE_STORAGE_ACCOUNT_NAME="teststorage",
        AZURE_AI_PROJECT_ENDPOINT="https://foundry.test/api/projects/test",
        CHAT_MODEL_DEPLOYMENT_NAME="test-model",
    )


def entry(index=0, **fields) -> LogEntry:
    identifier = uuid4()
    return classify(
        LogEntry(
            timestamp=datetime.now(UTC),
            ingested_at=datetime.now(UTC) + timedelta(seconds=index),
            key=str(identifier),
            request_id=identifier,
            event="chat_failed",
            operation="chat",
            stage="search",
            status_code=502,
            error_code="upstream_failure",
            account_id="shared-app",
            **fields,
        )
    )


@pytest.fixture
def service():
    instance = DashboardService(config())
    instance.logs = Mock()
    instance.history = Mock()
    instance._model = Mock()
    state = BatchState(since=datetime.now(UTC))
    instance.history.state.side_effect = lambda *args: state.model_copy(deep=True)
    instance.history.save.side_effect = lambda value, lease: (
        setattr(state, "since", value.since),
        setattr(state, "key", value.key),
        setattr(state, "pending", list(value.pending)),
        setattr(state, "recent_ids", list(value.recent_ids)),
        setattr(state, "last_summary_at", value.last_summary_at),
        setattr(state, "analysis_status", value.analysis_status),
    )
    saved = {}
    instance.history.summary.side_effect = saved.get
    instance.history.add_summary.side_effect = lambda summary: saved.setdefault(summary.id, summary)
    instance._model.responses.create.return_value = SimpleNamespace(
        status="completed",
        output_text=json.dumps(
            {
                "summary": "推定される検索サービスの問題です。",
                "findings": [
                    {
                        "category": "search",
                        "explanation": "検索段階で失敗しています。",
                        "likely_cause": "上流サービスの一時的な問題の可能性があります。",
                        "suggested_check": "検索サービスの正常性を確認してください。",
                    }
                ],
            }
        ),
    )
    return instance


def test_exact_twentieth_failure_triggers_analysis_and_excludes_sensitive_data(service):
    service.logs.next_errors.return_value = [entry(i) for i in range(19)]
    service.tick()
    service._model.responses.create.assert_not_called()
    assert len(service.history.state().pending) == 19
    service.logs.next_errors.return_value = [entry(20)]
    service.tick()
    service._model.responses.create.assert_called_once()
    summary = service.history.add_summary.call_args.args[0]
    assert summary.count == 20 and len(summary.request_ids) == 20
    state = service.history.state()
    assert not state.pending and state.recent_ids == [summary.id]
    call = service._model.responses.create.call_args.kwargs
    assert call["store"] is False and "tools" not in call
    payload = json.loads(call["input"])
    assert len(payload) == 20
    assert all(
        set(row)
        == {
            "event",
            "stage",
            "error_code",
            "exception_type",
            "status_code",
            "category",
            "severity",
            "operation",
        }
        for row in payload
    )
    assert PASSWORD not in str(call) and HASH not in str(call)


def test_second_batch_requires_another_twenty_new_errors(service):
    service.logs.next_errors.return_value = [entry(i) for i in range(20)]
    service.tick()
    service.logs.next_errors.return_value = [entry(i) for i in range(19)]
    service.tick()
    assert service._model.responses.create.call_count == 1
    assert len(service.history.state().pending) == 19


def test_failed_model_keeps_batch_for_retry_and_releases_lease(service):
    service.logs.next_errors.return_value = [entry(i) for i in range(20)]
    service._model.responses.create.return_value.status = "incomplete"
    with pytest.raises(DashboardUnavailable):
        service.tick()
    assert len(service.history.state().pending) == 20
    assert service.history.state().analysis_status == "failed"
    service.history.add_summary.assert_not_called()
    service.history.lease.return_value.release.assert_called_once()


def test_recovery_after_summary_commit_does_not_call_model_twice(service):
    service.logs.next_errors.return_value = [entry(i) for i in range(20)]
    save = service.history.save.side_effect
    calls = 0

    def crash_after_summary(state, lease):
        nonlocal calls
        calls += 1
        if calls == 2:
            raise DashboardUnavailable("Simulated state write failure")
        return save(state, lease)

    service.history.save.side_effect = crash_after_summary
    with pytest.raises(DashboardUnavailable):
        service.tick()
    assert len(service.history.state().pending) == 20
    service.history.save.side_effect = save
    service.logs.next_errors.return_value = []
    service.tick()
    service._model.responses.create.assert_called_once()
    assert not service.history.state().pending


def test_another_replica_holding_lease_does_not_read_or_generate(service):
    service.history.lease.return_value = None
    service.tick()
    service.logs.next_errors.assert_not_called()
    service._model.responses.create.assert_not_called()


def test_cursor_uses_ingestion_order_dedup_and_excludes_internal_or_correlated_errors():
    logs = AzureLogs(config(), Mock())
    logs.query = Mock(return_value=[])
    logs.next_errors(BatchState(since=datetime.now(UTC), pending=[entry()]))
    query = logs.query.call_args.args[0]
    assert "take 19" in query and "ingested_at <= ago(2m)" in query
    assert "route !startswith '/api/diagnostics'" in query
    assert "related_request_id" in query
    assert "| extend key = request_id" in query
    assert query.index("summarize arg_min(ingested_at") < query.index("where ingested_at >")
    logs.close()


def test_partial_azure_results_are_failure_not_success_shaped_empty_data():
    credential = Mock()
    logs = AzureLogs(config(), credential)
    logs.session.post = Mock(
        return_value=SimpleNamespace(
            status_code=200, json=lambda: {"error": {"code": "PartialError"}, "tables": []}
        )
    )
    with pytest.raises(DashboardUnavailable):
        logs.query("query")
    assert logs.session.post.call_args.kwargs["allow_redirects"] is False
    logs.close()


def test_only_diagnostics_credentials_can_read_api(monkeypatch):
    snapshot = DashboardSnapshot(
        fetched_at=datetime.now(UTC),
        hours=24,
        total_errors=0,
        groups=[],
        errors=[],
        activity=[],
        summaries=[],
        pending_count=0,
        last_summary_at=None,
    )
    fetch = Mock(return_value=snapshot)
    monkeypatch.setattr(DashboardService, "snapshot", fetch)
    client = TestClient(create_app(settings=config()))
    for auth in (None, ("normal-app", PASSWORD), ("operator", "wrong-password")):
        response = client.get("/api/diagnostics", auth=auth)
        assert response.status_code == 401
        assert response.headers["www-authenticate"] == 'Basic realm="Knowledge Diagnostics"'
    fetch.assert_not_called()
    response = client.get("/api/diagnostics", auth=("operator", PASSWORD))
    assert response.status_code == 200 and response.json()["total_errors"] == 0
    assert response.headers["cache-control"] == "no-store"
    assert client.get("/api/diagnostics?hours=2", auth=("operator", PASSWORD)).status_code == 422


def test_disabled_api_and_invalid_configuration_fail_closed(monkeypatch):
    client = TestClient(create_app(settings=Settings()))
    assert client.get("/api/diagnostics").status_code == 404
    settings = config()
    settings.diagnostics_backend_name = "unsafe' | print secret"
    with pytest.raises(Exception, match="configuration"):
        settings.require_diagnostics()


@pytest.mark.parametrize("level", ["DEBUG", "INFO", "WARNING", "ERROR", "CRITICAL", None])
def test_operational_query_includes_system_events_and_bounded_metadata(level):
    logs = AzureLogs(config(), Mock())
    now = datetime.now(UTC)
    row = {
        "timestamp": now,
        "level": level or "INFO",
        "event": "processing_started",
        "request_id": "",
        "operation": "chat",
        "stage": "",
        "error_code": "",
        "exception_type": "",
        "status_code": 0,
        "duration_ms": 0,
    }
    logs.query = Mock(return_value=[row] * 201)
    page = logs.operational(24, level, 200, now)
    assert len(page.entries) == 200 and page.has_more and page.offset == 200
    assert page.entries[0].request_id is None
    query = logs.query.call_args.args[0]
    assert "row_number > 200 and row_number <= 401" in query
    assert "ingested_at <= datetime(" in query
    assert "ago(24h)" not in query
    assert "where request_id matches" not in query
    assert "route !startswith '/api/diagnostics'" in query
    projection = query.split("| project")[-1]
    assert "Log_s" not in projection and "exception_message" not in projection
    assert (f"| where level == '{level}'" in query) if level else "where level ==" not in query
    logs.close()


def test_operational_logs_do_not_change_error_batch_or_call_model(service):
    now = datetime.now(UTC)
    service.logs.operational.return_value = LogsPage(
        until=now, offset=0, entries=[], has_more=False
    )
    before = service.history.state()
    service.operational(24, "INFO", 0, now)
    service.history.save.assert_not_called()
    service._model.responses.create.assert_not_called()
    assert service.history.state() == before


def test_operational_api_authentication_validation_and_failure(monkeypatch):
    now = datetime.now(UTC)
    fetch = Mock(return_value=LogsPage(until=now, offset=0, entries=[], has_more=False))
    monkeypatch.setattr(DashboardService, "operational", fetch)
    client = TestClient(create_app(settings=config()))
    assert client.get("/api/diagnostics?view=logs").status_code == 401
    fetch.assert_not_called()
    auth = ("operator", PASSWORD)
    response = client.get("/api/diagnostics?view=logs&level=DEBUG", auth=auth)
    assert response.status_code == 200 and response.json()["entries"] == []
    assert response.headers["cache-control"] == "no-store"
    for query in (
        "level=TRACE",
        "offset=-1",
        "offset=10001",
        "view=unknown",
        "until=2026-01-01T00:00:00",
        "until=2999-01-01T00:00:00Z",
    ):
        assert client.get(f"/api/diagnostics?view=logs&{query}", auth=auth).status_code == 422
    fetch.side_effect = DashboardUnavailable("PRIVATE ERROR")
    response = client.get("/api/diagnostics?view=logs", auth=auth)
    assert response.status_code == 503 and "PRIVATE ERROR" not in response.text


def test_structured_levels_preserve_defaults_and_debug_is_opt_in(caplog):
    import logging

    from src.logging_config import log_event

    with caplog.at_level(logging.INFO, logger="rag_backend"):
        log_event("normal")
        log_event("operation_failed")
        log_event("debug_event", level=logging.DEBUG)
    assert [(record.event, record.levelname) for record in caplog.records] == [
        ("normal", "INFO"),
        ("operation_failed", "WARNING"),
    ]
    caplog.clear()
    with caplog.at_level(logging.DEBUG, logger="rag_backend"):
        log_event("debug_event", level=logging.DEBUG, operation="chat", password="PRIVATE")
    assert caplog.records[0].levelname == "DEBUG"
    assert not hasattr(caplog.records[0], "password")
    with pytest.raises(ValueError, match="Unsupported"):
        log_event("invalid", level=15)


def test_snapshot_uses_complete_group_totals_and_caches_queries(service):
    service.logs.groups.return_value = [
        {"category": "search", "severity": "high", "error_code": "upstream_failure", "count": 300}
    ]
    service.logs.errors.return_value = [entry()]
    service.logs.activity.return_value = []
    service.history.recent.return_value = []
    first = service.snapshot(24)
    second = service.snapshot(24)
    assert first.total_errors == 300 and len(first.errors) == 1
    assert first is second and service.logs.groups.call_count == 1


def test_lifecycle_events_do_not_log_message_contents(configured, bundle, caplog):
    from unittest.mock import AsyncMock

    settings = Settings(DIAGNOSTICS_ENABLED=True)
    client = TestClient(
        create_app(settings=settings, client_factory=AsyncMock(return_value=bundle))
    )
    with caplog.at_level("INFO", logger="rag_backend"):
        response = client.post("/api/chat", json={"question": "PRIVATE QUESTION NEVER LOG"})
    assert response.status_code == 200
    records = [
        r
        for r in caplog.records
        if getattr(r, "event", "")
        in {"request_received", "processing_started", "processing_completed", "request_completed"}
    ]
    assert {r.event for r in records} == {
        "request_received",
        "processing_started",
        "processing_completed",
        "request_completed",
    }
    assert len({r.request_id for r in records}) == 1
    assert "PRIVATE QUESTION" not in caplog.text


def test_existing_state_is_not_recreated_when_acquiring_lease(monkeypatch):
    history = BlobHistory(config(), Mock())
    history.state_blob = Mock()
    lease = Mock()
    monkeypatch.setattr("src.dashboard_azure.BlobLeaseClient", Mock(return_value=lease))
    assert history.lease() is lease
    history.state_blob.upload_blob.assert_not_called()
    lease.acquire.assert_called_once_with(lease_duration=60)
    history.close()


def test_lease_contention_is_normal_but_permission_failures_are_not(monkeypatch):
    history = BlobHistory(config(), Mock())
    history.state_blob = Mock()
    lease = Mock()
    monkeypatch.setattr("src.dashboard_azure.BlobLeaseClient", Mock(return_value=lease))
    error = HttpResponseError()
    error.error_code = "LeaseAlreadyPresent"
    lease.acquire.side_effect = error
    assert history.lease() is None
    error.error_code = "AuthorizationPermissionMismatch"
    with pytest.raises(HttpResponseError):
        history.lease()
    history.close()


def test_blob_size_is_checked_before_download_and_expired_summary_can_be_missing():
    history = BlobHistory(config(), Mock())
    history.state_blob = Mock()
    history.state_blob.get_blob_properties.return_value.size = 100_001
    with pytest.raises(DashboardUnavailable):
        history.state()
    history.state_blob.download_blob.assert_not_called()
    blob = Mock()
    blob.get_blob_properties.side_effect = ResourceNotFoundError()
    history.container = Mock()
    history.container.get_blob_client.return_value = blob
    assert history.summary("a" * 64) is None
    blob.download_blob.assert_not_called()
    history.close()


def test_background_worker_failure_does_not_break_chat_health_or_shutdown(monkeypatch):
    attempted = Event()

    def fail_tick(self):
        attempted.set()
        raise DashboardUnavailable("Simulated Azure query outage")

    monkeypatch.setattr(DashboardService, "tick", fail_tick)
    closed = Mock()
    monkeypatch.setattr(DashboardService, "close", closed)
    with TestClient(create_app(settings=Settings(DIAGNOSTICS_ENABLED=True))) as client:
        assert attempted.wait(5)
        assert client.get("/health").status_code == 200
    closed.assert_called_once()


def test_unstructured_model_output_is_rejected_and_pending_batch_is_preserved(service):
    service.logs.next_errors.return_value = [entry(i) for i in range(20)]
    service._model.responses.create.return_value.output_text = "Not structured analysis"
    with pytest.raises(ValueError):
        service.tick()
    service.history.add_summary.assert_not_called()
    assert len(service.history.state().pending) == 20
    assert service.history.state().analysis_status == "failed"
