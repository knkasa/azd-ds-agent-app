"""Offline HTTP contract: inject only an async shopping service, never cloud clients."""

import csv
import logging
from io import StringIO
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock
from uuid import UUID, uuid4

import pytest
from fastapi.testclient import TestClient

from src.errors import BackendError
from src.logging_config import LOGGER_NAME, JsonFormatter
from src.main import create_app
from src.service_agent import ServiceChatTurn
from src.service_catalog import ServiceSearchContext, ServiceSearchResult


@pytest.fixture
def chat_http(monkeypatch, tmp_path, capsys, caplog):
    row = {
        "serviceId": "HTTP-A",
        "serviceName": "テスト施設",
        "categories": '["グルメ", "買物"]',
        "regions": '["東京都", "大阪府"]',
        "benefitPrice": 0,
        "requiredPoints": None,
        "tags": '["一人向け", "屋内"]',
        "summary": 'PRIVATE_ROW_SUMMARY, "quoted"\nsecond line',
        "detailUrl": "/demo/services/HTTP-A",
        "usageCount": 19,
        "reviewRating": 4.5,
    }
    source = tmp_path / "http-services.csv"
    with source.open("w", encoding="utf-8-sig", newline="") as output:
        writer = csv.DictWriter(output, fieldnames=list(row))
        writer.writeheader()
        writer.writerow(row)
    database = tmp_path / "http-services.db"
    monkeypatch.setenv("SERVICE_SEARCH_DATA_PATH", str(source))
    monkeypatch.setenv("SERVICE_SEARCH_DB_PATH", str(database))
    identifier = str(uuid4())
    fake = SimpleNamespace(
        chat=AsyncMock(return_value=ServiceChatTurn("回答", identifier, None)), close=AsyncMock()
    )
    factory = Mock(return_value=fake)
    rag_factory = AsyncMock(side_effect=AssertionError("No RAG/model clients may be created"))
    app = create_app(
        service_search_only=True, service_agent_factory=factory, client_factory=rag_factory
    )
    # Lifespan runs in fixture setup; pytest replaces its capture stream before
    # the test call. Keep the real JSON formatter on a fixture-owned stream so
    # logging itself cannot fail against that closed setup-phase stream.
    log_output = StringIO()
    handler = logging.StreamHandler(log_output)
    handler.setFormatter(JsonFormatter())
    with TestClient(app) as client:
        monkeypatch.setattr(logging.getLogger(LOGGER_NAME), "handlers", [handler])
        yield SimpleNamespace(
            app=app,
            client=client,
            fake=fake,
            identifier=identifier,
            row=row,
            database=database,
            factory=factory,
        )
    factory.assert_called_once()
    fake.close.assert_awaited_once_with()
    rag_factory.assert_not_called()
    with pytest.raises(BackendError):
        app.state.service_catalog.require_ready()
    captured = capsys.readouterr()
    logs = captured.out + captured.err + caplog.text + log_output.getvalue()
    assert "PRIVATE_USER_MESSAGE" not in logs
    assert "PRIVATE_ROW_SUMMARY" not in logs
    assert "PRIVATE_SERVICE_EXCEPTION" not in logs


@pytest.mark.parametrize("table_kind", ["none", "empty", "rows", "truncated"])
def test_chat_response_exact_contract_preserves_camel_case_and_json_text(chat_http, table_kind):
    context = chat_http
    table = None
    if table_kind != "none":
        rows = [] if table_kind == "empty" else [context.row]
        table = ServiceSearchResult(
            rows=rows,
            total_count=0 if table_kind == "empty" else 2 if table_kind == "truncated" else 1,
            truncated=table_kind == "truncated",
        )
    search_context = ServiceSearchContext() if table is not None else None
    context.fake.chat.return_value = ServiceChatTurn(
        "条件を確認しました。", context.identifier, table, search_context
    )
    response = context.client.post(
        "/api/service-search/chat", json={"message": "  PRIVATE_USER_MESSAGE  "}
    )
    assert response.status_code == 200
    body = response.json()
    assert set(body) == {"reply", "conversation_id", "table_update", "request_id", "search_context"}
    assert body["reply"] == "条件を確認しました。"
    assert str(UUID(body["conversation_id"])) == context.identifier
    assert body["table_update"] == (None if table is None else table.model_dump())
    assert body["search_context"] == (
        None if search_context is None else search_context.model_dump()
    )
    assert str(UUID(body["request_id"])) == response.headers["x-request-id"]
    assert response.headers["cache-control"] == "no-store"
    context.fake.chat.assert_awaited_once_with(
        "PRIVATE_USER_MESSAGE",
        database_path=context.database.resolve(),
        conversation_id=None,
        action=None,
    )
    assert context.app.state.service_catalog.database_path == context.database.resolve()
    if table_kind in {"rows", "truncated"}:
        actual = body["table_update"]["rows"][0]
        assert actual == context.row
        assert set(actual) == set(context.row)
        for column in ("categories", "regions", "tags"):
            assert isinstance(actual[column], str) and actual[column] == context.row[column]
        assert actual["benefitPrice"] == 0 and actual["requiredPoints"] is None


def test_followup_forwards_canonical_uuid_and_max_length_message(chat_http):
    context = chat_http
    identifier = str(uuid4())
    response = context.client.post(
        "/api/service-search/chat",
        json={"message": "x" * 4000, "conversation_id": identifier},
    )
    assert response.status_code == 200
    context.fake.chat.assert_awaited_once_with(
        "x" * 4000,
        database_path=context.database.resolve(),
        conversation_id=identifier,
        action=None,
    )


@pytest.mark.parametrize(
    "action",
    [
        {"type": "remove_filter", "field": "tags", "value": "屋内"},
        {"type": "remove_filter", "field": "max_price"},
        {"type": "set_sort", "sort_by": "popularity_desc"},
    ],
)
def test_chat_forwards_typed_action_and_persistent_context(chat_http, action):
    context = ServiceSearchContext(tags=["一人向け"], sort_by="popularity_desc")
    chat_http.fake.chat.return_value = ServiceChatTurn(
        "更新しました。", chat_http.identifier, None, context
    )
    response = chat_http.client.post(
        "/api/service-search/chat",
        json={"message": "操作", "conversation_id": chat_http.identifier, "action": action},
    )
    assert response.status_code == 200
    assert response.json()["search_context"] == context.model_dump()
    assert response.json()["table_update"] is None
    forwarded = chat_http.fake.chat.call_args.kwargs
    assert forwarded["action"].model_dump() == action
    assert forwarded["conversation_id"] == chat_http.identifier


@pytest.mark.parametrize(
    "action",
    [
        {},
        {"type": "unknown"},
        {"type": "set_sort", "sort_by": "popular"},
        {"type": "set_sort", "sort_by": "price_asc", "value": "x"},
        {"type": "remove_filter", "field": "tags"},
        {"type": "remove_filter", "field": "tags", "value": ""},
        {"type": "remove_filter", "field": "tags", "value": 1},
        {"type": "remove_filter", "field": "keyword", "value": "x"},
        {"type": "remove_filter", "field": "sort_by"},
    ],
)
def test_chat_rejects_malformed_actions(chat_http, action):
    response = chat_http.client.post(
        "/api/service-search/chat", json={"message": "操作", "action": action}
    )
    assert response.status_code == 422
    assert response.json()["error"]["code"] == "invalid_request"
    chat_http.fake.chat.assert_not_awaited()


@pytest.mark.parametrize(
    "payload",
    [
        {},
        {"message": ""},
        {"message": " \n "},
        {"message": "x" * 4001},
        {"message": 123},
        {"message": True},
        {"message": None},
        {"message": ["hello"]},
        {"message": "hello", "conversation_id": "invalid"},
        {"message": "hello", "conversation_id": "x" * 36},
        {"message": "hello", "conversation_id": "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"},
        {"message": "hello", "conversation_id": "aaaaaaaaaaaa4aaa8aaaaaaaaaaaaaaa"},
        {"message": "hello", "conversation_id": 123},
        {"message": "hello", "conversationId": str(uuid4())},
        {"message": "hello", "rows": []},
        {"message": "hello", "tool_results": []},
        {"message": "hello", "unexpected": "PRIVATE_USER_MESSAGE"},
    ],
    ids=[
        "missing",
        "empty",
        "blank",
        "too-long",
        "integer",
        "boolean",
        "null",
        "array",
        "uuid-short",
        "uuid-malformed",
        "uuid-uppercase",
        "uuid-unhyphenated",
        "uuid-number",
        "wrong-key",
        "injected-rows",
        "injected-tool-results",
        "extra",
    ],
)
def test_chat_rejects_invalid_input_without_running_service(chat_http, payload):
    response = chat_http.client.post("/api/service-search/chat", json=payload)
    assert response.status_code == 422
    body = response.json()
    assert set(body) == {"error", "request_id"}
    assert body["error"]["code"] == "invalid_request"
    assert body["request_id"] == response.headers["x-request-id"]
    assert "PRIVATE_USER_MESSAGE" not in response.text
    chat_http.fake.chat.assert_not_awaited()


@pytest.mark.parametrize("body", ["{broken", "null", "[]"])
def test_chat_rejects_invalid_json_or_nonobject_body(chat_http, body):
    response = chat_http.client.post(
        "/api/service-search/chat", content=body, headers={"Content-Type": "application/json"}
    )
    assert response.status_code == 422
    assert response.json()["error"]["code"] == "invalid_request"
    chat_http.fake.chat.assert_not_awaited()


@pytest.mark.parametrize(
    ("status", "code"),
    [
        (429, "server_busy"),
        (404, "conversation_expired"),
        (409, "conversation_limit"),
        (502, "invalid_tool_result"),
        (503, "configuration_unavailable"),
        (504, "request_timeout"),
    ],
)
def test_chat_service_errors_use_public_envelope_without_partial_table(chat_http, status, code):
    chat_http.fake.chat.side_effect = BackendError(status, code, "Safe public message")
    response = chat_http.client.post(
        "/api/service-search/chat", json={"message": "PRIVATE_USER_MESSAGE"}
    )
    assert response.status_code == status
    body = response.json()
    assert body == {
        "error": {"code": code, "message": "Safe public message"},
        "request_id": response.headers["x-request-id"],
    }
    assert response.headers["cache-control"] == "no-store"
    chat_http.fake.chat.assert_awaited_once()


def test_unexpected_service_failure_is_sanitized(chat_http):
    chat_http.fake.chat.side_effect = RuntimeError("PRIVATE_SERVICE_EXCEPTION")
    response = chat_http.client.post(
        "/api/service-search/chat", json={"message": "PRIVATE_USER_MESSAGE"}
    )
    assert response.status_code == 500
    assert response.json()["error"]["code"] == "internal_error"
    assert "PRIVATE_" not in response.text
    assert "table_update" not in response.json()


def test_unavailable_catalog_prevents_chat_even_with_injected_service(chat_http):
    catalog = chat_http.app.state.service_catalog
    chat_http.app.state.service_catalog = None
    try:
        response = chat_http.client.post("/api/service-search/chat", json={"message": "hello"})
        assert response.status_code == 503
        assert response.json()["error"]["code"] == "service_data_unavailable"
        chat_http.fake.chat.assert_not_awaited()
    finally:
        chat_http.app.state.service_catalog = catalog


def test_preview_routes_include_chat_without_exposing_rag(chat_http):
    client = chat_http.client
    assert client.get("/health").status_code == 200
    assert client.get("/ready").status_code == 200
    assert set(client.get("/openapi.json").json()["paths"]) == {
        "/health",
        "/ready",
        "/api/service-search",
        "/api/service-search/demo",
        "/api/service-search/chat",
    }
    assert client.post("/api/chat", json={"question": "hello"}).status_code == 404
    assert client.get("/api/diagnostics").status_code == 404
