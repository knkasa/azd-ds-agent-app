import csv
import json
from concurrent.futures import ThreadPoolExecutor
from unittest.mock import AsyncMock, Mock
from uuid import UUID

import bcrypt
import pytest
from fastapi.testclient import TestClient
from pydantic import ValidationError

from src.dashboard_azure import DashboardUnavailable
from src.errors import BackendError
from src.main import create_app
from src.service_catalog import (
    DemoServiceCandidate,
    ServiceCatalog,
    ServiceSearchFilters,
    get_demo_candidates,
)


@pytest.mark.parametrize("rag_configured", [False, True])
@pytest.mark.parametrize("keyword_search", [False, True])
def test_demo_is_available_without_calling_rag(
    request, monkeypatch, rag_configured, keyword_search
):
    if rag_configured:
        request.getfixturevalue("configured")
    factory = AsyncMock(side_effect=AssertionError("RAG clients must not be created"))
    chat = AsyncMock(side_effect=AssertionError("RAG chat must not run"))
    workflow = AsyncMock(side_effect=AssertionError("RAG workflow must not run"))
    monkeypatch.setattr("src.service.ChatService.chat", chat)
    monkeypatch.setattr("src.agent_workflow.PlannerWriterWorkflow.run", workflow)

    with TestClient(create_app(client_factory=factory)) as client:
        response = (
            client.post("/api/service-search", json={"query": "デモ"})
            if keyword_search
            else client.get("/api/service-search/demo")
        )

    assert response.status_code == 200
    body = response.json()
    expected_fields = {"is_demo", "items", "total", "request_id"}
    if keyword_search:
        expected_fields |= {"search_mode", "keywords", "min_price", "max_price", "sort_order"}
        assert body["search_mode"] == "keyword"
        assert body["keywords"] == ["デモ"]
    assert set(body) == expected_fields
    assert body["is_demo"] is True
    assert body["total"] == len(body["items"]) > 0
    expected_items = get_demo_candidates()
    if keyword_search:
        expected_items.sort(key=lambda item: -item.usage_count)
    assert body["items"] == [item.model_dump() for item in expected_items]
    assert all(item["name"].startswith("デモ") for item in body["items"])
    assert str(UUID(body["request_id"])) == response.headers["x-request-id"]
    assert response.headers["cache-control"] == "no-store"
    factory.assert_not_called()
    chat.assert_not_called()
    workflow.assert_not_called()


@pytest.mark.parametrize("count", [0, 7])
@pytest.mark.parametrize("keyword_search", [False, True])
def test_demo_returns_all_provider_items_without_a_rag_top_n_limit(
    monkeypatch, count, keyword_search
):
    items = [
        DemoServiceCandidate(
            id=f"test-{index}",
            name="[TEST ONLY]",
            description="Synthetic",
            categories=[],
            regions=[],
            benefit_price=None,
            required_points=0,
            tags=[],
            detail_url=f"/demo/services/test-{index}",
            usage_count=0,
            review_rating=None,
        )
        for index in range(count)
    ]
    monkeypatch.setattr("src.service_catalog.get_demo_candidates", lambda: items)

    with TestClient(create_app()) as client:
        response = (
            client.post("/api/service-search", json={"query": "test"})
            if keyword_search
            else client.get("/api/service-search/demo")
        )

    assert response.status_code == 200
    body = response.json()
    assert body["total"] == count
    assert body["items"] == [item.model_dump() for item in items]
    assert body["is_demo"] is True


@pytest.fixture
def demo_csv(monkeypatch, tmp_path):
    path = tmp_path / "services.csv"
    monkeypatch.setattr("src.service_catalog._DEMO_DATA_PATH", path)
    return path


def write_demo_csv(path, rows):
    columns = [
        "serviceId",
        "serviceName",
        "categories",
        "regions",
        "benefitPrice",
        "requiredPoints",
        "tags",
        "summary",
        "detailUrl",
        "usageCount",
        "reviewRating",
    ]
    with path.open("w", encoding="utf-8-sig", newline="") as output:
        writer = csv.DictWriter(output, fieldnames=columns)
        writer.writeheader()
        writer.writerows(rows)


def demo_row(**changes):
    return {
        "serviceId": "S001",
        "serviceName": "デモ施設",
        "categories": '["レジャー", "学習・体験"]',
        "regions": '["東京都", "神奈川県"]',
        "benefitPrice": "0",
        "requiredPoints": "",
        "tags": '["屋内", "家族向け"]',
        "summary": '説明, "全文"\n改行あり',
        "detailUrl": "/demo/services/S001",
        "usageCount": "100",
        "reviewRating": "4.2",
        **changes,
    }


def test_preview_exposes_search_health_and_hides_diagnostics_by_default(monkeypatch):
    monkeypatch.delenv("DIAGNOSTICS_ENABLED", raising=False)
    factory = AsyncMock(side_effect=AssertionError("RAG clients must not be created"))
    dashboard_run = AsyncMock(side_effect=AssertionError("Dashboard must not run"))
    monkeypatch.setattr("src.dashboard.DashboardService.run", dashboard_run)
    with TestClient(create_app(service_search_only=True, client_factory=factory)) as client:
        assert client.get("/health").status_code == 200
        assert client.get("/ready").status_code == 200
        assert client.post("/api/service-search", json={"query": "デモ"}).status_code == 200
        assert client.post("/api/chat", json={"question": "test"}).status_code == 404
        assert client.get("/api/diagnostics").status_code == 404
        assert set(client.get("/openapi.json").json()["paths"]) == {
            "/health",
            "/ready",
            "/api/service-search",
            "/api/service-search/demo",
            "/api/service-search/chat",
        }
    factory.assert_not_called()
    dashboard_run.assert_not_called()


def test_preview_serves_protected_diagnostics_when_enabled(monkeypatch):
    password_hash = bcrypt.hashpw(b"secret", bcrypt.gensalt(12)).decode("ascii")
    for name, value in {
        "DIAGNOSTICS_ENABLED": "true",
        "DIAGNOSTICS_WORKSPACE_ID": "11111111-1111-1111-1111-111111111111",
        "DIAGNOSTICS_BACKEND_NAME": "backend-app",
        "DIAGNOSTICS_BASIC_AUTH_SECRET": f"admin:{password_hash}",
        "AZURE_STORAGE_ACCOUNT_NAME": "diagstorage",
        "AZURE_AI_PROJECT_ENDPOINT": "https://example.services.ai.azure.com/api/projects/demo",
        "CHAT_MODEL_DEPLOYMENT_NAME": "model",
    }.items():
        monkeypatch.setenv(name, value)
    factory = AsyncMock(side_effect=AssertionError("RAG clients must not be created"))
    dashboard_run = AsyncMock()
    monkeypatch.setattr("src.dashboard.DashboardService.run", dashboard_run)
    monkeypatch.setattr(
        "src.dashboard.DashboardService.snapshot",
        Mock(side_effect=DashboardUnavailable("test")),
    )
    with TestClient(create_app(service_search_only=True, client_factory=factory)) as client:
        assert client.get("/api/diagnostics").status_code == 401
        assert client.get("/api/diagnostics", auth=("admin", "wrong")).status_code == 401
        authorized = client.get("/api/diagnostics", auth=("admin", "secret"))
        assert authorized.status_code == 503
        assert authorized.json()["error"]["code"] == "diagnostics_unavailable"
        assert client.post("/api/chat", json={"question": "test"}).status_code == 404
    dashboard_run.assert_awaited_once()
    factory.assert_not_called()


def test_enabled_diagnostics_track_service_search_requests_for_the_activity_timeline(
    monkeypatch, capsys
):
    for name, value in {
        "DIAGNOSTICS_ENABLED": "true",
        "DIAGNOSTICS_WORKSPACE_ID": "11111111-1111-1111-1111-111111111111",
        "DIAGNOSTICS_BACKEND_NAME": "backend-app",
        "DIAGNOSTICS_BASIC_AUTH_SECRET": "admin:$2b$12$" + "a" * 53,
        "AZURE_STORAGE_ACCOUNT_NAME": "diagstorage",
        "AZURE_AI_PROJECT_ENDPOINT": "https://example.services.ai.azure.com/api/projects/demo",
        "CHAT_MODEL_DEPLOYMENT_NAME": "model",
    }.items():
        monkeypatch.setenv(name, value)
    monkeypatch.setattr("src.dashboard.DashboardService.run", AsyncMock())
    with TestClient(create_app(service_search_only=True)) as client:
        assert client.post("/api/service-search", json={"query": "デモ"}).status_code == 200
        assert client.get("/api/service-search/demo").status_code == 200
    events = [
        json.loads(line) for line in capsys.readouterr().out.splitlines() if line.startswith("{")
    ]
    received = [event for event in events if event["event"] == "request_received"]
    assert [event["operation"] for event in received] == ["service_search"]
    assert received[0]["account_id"] == "shared-app"
    demo_completed = [
        event
        for event in events
        if event["event"] == "request_completed" and event["route"] == "/api/service-search/demo"
    ]
    assert demo_completed and "account_id" not in demo_completed[0]


def test_service_data_path_overrides_local_default(monkeypatch, tmp_path):
    path = tmp_path / "packaged-services.csv"
    write_demo_csv(path, [demo_row(serviceId="PACKAGED")])
    monkeypatch.setenv("SERVICE_SEARCH_DATA_PATH", str(path))
    assert [item.id for item in get_demo_candidates()] == ["PACKAGED"]


@pytest.mark.parametrize("contents", [None, "invalid,header\nPRIVATE_DEMO_CONTENT,broken\n"])
def test_preview_refuses_startup_when_configured_data_is_missing_or_invalid(
    monkeypatch, tmp_path, contents
):
    path = tmp_path / "deployment-data.csv"
    if contents is not None:
        path.write_text(contents, encoding="utf-8")
    monkeypatch.setenv("SERVICE_SEARCH_DATA_PATH", str(path))
    with (
        pytest.raises(BackendError) as raised,
        TestClient(create_app(service_search_only=True)),
    ):
        pytest.fail("The preview must not start with unavailable data")
    assert raised.value.status_code == 503
    assert str(raised.value) == "Service data is unavailable."
    assert raised.value.__suppress_context__


def test_preview_loads_csv_once_and_searches_snapshot_until_restart(monkeypatch, tmp_path):
    monkeypatch.chdir(tmp_path)
    path = tmp_path / "deployment-data.csv"
    write_demo_csv(path, [demo_row()])
    monkeypatch.setenv("SERVICE_SEARCH_DATA_PATH", str(path))
    provider = Mock(wraps=get_demo_candidates)
    monkeypatch.setattr("src.service_catalog.get_demo_candidates", provider)
    app = create_app(service_search_only=True)
    with TestClient(app) as client:
        catalog = app.state.service_catalog
        assert client.get("/ready").status_code == 200
        write_demo_csv(path, [demo_row(serviceId="CHANGED")])
        assert client.get("/api/service-search/demo").json()["items"][0]["id"] == "S001"
        path.unlink()
        assert client.get("/health").status_code == 200
        assert client.get("/ready").status_code == 200
        assert client.post("/api/service-search", json={"query": "デモ"}).json()["total"] == 1
        assert client.get("/api/service-search/demo").json()["total"] == 1
        provider.assert_called_once()
    with pytest.raises(BackendError):
        catalog.search_services(ServiceSearchFilters())
    assert {path.name for path in tmp_path.iterdir()} <= {"logs", "services.db"}
    assert catalog.database_path.is_file()
    with pytest.raises(BackendError), TestClient(create_app(service_search_only=True)):
        pytest.fail("A new process must reload the missing CSV, not reuse the previous database")


def test_demo_reads_bom_csv_arrays_quotes_and_nullable_numbers(demo_csv):
    write_demo_csv(
        demo_csv,
        [demo_row(), demo_row(serviceId="S002", benefitPrice="", requiredPoints="0")],
    )
    with TestClient(create_app()) as client:
        response = client.get("/api/service-search/demo")
    assert response.status_code == 200
    body = response.json()
    assert body["total"] == len(body["items"]) == 2
    assert body["items"][0] == {
        "id": "S001",
        "name": "デモ施設",
        "description": '説明, "全文"\n改行あり',
        "categories": ["レジャー", "学習・体験"],
        "regions": ["東京都", "神奈川県"],
        "benefit_price": 0,
        "required_points": None,
        "tags": ["屋内", "家族向け"],
        "detail_url": "/demo/services/S001",
        "usage_count": 100,
        "review_rating": 4.2,
    }
    assert body["items"][1]["benefit_price"] is None
    assert body["items"][1]["required_points"] == 0


def test_demo_csv_with_only_headers_is_a_genuine_empty_success(demo_csv):
    write_demo_csv(demo_csv, [])
    with TestClient(create_app()) as client:
        response = client.get("/api/service-search/demo")
    assert response.status_code == 200
    assert response.json()["items"] == []
    assert response.json()["total"] == 0


@pytest.mark.parametrize(
    "changes",
    [
        {"categories": "PRIVATE_INVALID_JSON"},
        {"regions": "[1]"},
        {"tags": "{}"},
        {"benefitPrice": "-1"},
        {"requiredPoints": "1.5"},
        {"requiredPoints": "-1"},
        {"benefitPrice": "9007199254740992"},
        {"usageCount": "-1"},
        {"usageCount": "1.5"},
        {"usageCount": ""},
        {"reviewRating": "5.1"},
        {"reviewRating": "NaN"},
    ],
)
def test_invalid_csv_rows_fail_explicitly_without_returning_partial_items(demo_csv, changes):
    write_demo_csv(demo_csv, [demo_row(), demo_row(**changes)])
    with TestClient(create_app()) as client:
        response = client.get("/api/service-search/demo")
    assert response.status_code == 503
    assert response.json()["error"]["code"] == "service_data_unavailable"
    assert "items" not in response.json()
    assert "PRIVATE_INVALID_JSON" not in response.text


@pytest.mark.parametrize("content", [None, "", "wrong,columns\n1,2\n"])
def test_missing_or_invalid_csv_is_not_misrepresented_as_zero_results(demo_csv, content):
    if content is not None:
        demo_csv.write_text(content, encoding="utf-8")
    with TestClient(create_app()) as client:
        response = client.get("/api/service-search/demo")
    assert response.status_code == 503
    assert response.json()["error"]["code"] == "service_data_unavailable"
    assert "items" not in response.json()


@pytest.mark.parametrize("keyword_search", [False, True])
def test_demo_failure_uses_existing_error_and_logging_envelope(monkeypatch, capsys, keyword_search):
    monkeypatch.setattr(
        "src.service_catalog.ServiceCatalog.search_services",
        Mock(side_effect=RuntimeError("PRIVATE_PROVIDER_DETAILS")),
    )
    with TestClient(create_app()) as client:
        response = (
            client.post("/api/service-search", json={"query": "PRIVATE_QUERY"})
            if keyword_search
            else client.get("/api/service-search/demo")
        )

    assert response.status_code == 500
    body = response.json()
    assert body["error"]["code"] == "internal_error"
    assert body["request_id"] == response.headers["x-request-id"]
    assert "items" not in body
    captured = capsys.readouterr()
    assert "PRIVATE_PROVIDER_DETAILS" not in response.text + captured.out + captured.err
    assert "PRIVATE_QUERY" not in captured.out + captured.err
    logs = [json.loads(line) for line in captured.out.splitlines() if line.strip()]
    assert any(
        row["event"] == "operation_failed"
        and row["request_id"] == body["request_id"]
        and row["route"]
        == ("/api/service-search" if keyword_search else "/api/service-search/demo")
        and row["operation"] == "service_search"
        for row in logs
    )


@pytest.mark.parametrize(
    ("query", "expected_ids", "expected_keywords"),
    [
        ("東京都で子ども向けの屋内施設を探したい", ["S001"], ["東京都", "子ども向け", "屋内"]),
        ("東京都 カフェ", ["S002"], ["東京都", "カフェ"]),
        ("ｄｅｍｏ　ｂｂｑ", ["S003"], ["demo", "bbq"]),
        ("東京都 神奈川県", [], ["東京都", "神奈川県"]),
        ("存在しないサービス", [], ["存在しないサービス"]),
        ("屋内ではない", ["S001", "S002"], ["屋内"]),
    ],
)
def test_keyword_search_uses_label_substrings_and_all_terms_without_semantic_interpretation(
    demo_csv, query, expected_ids, expected_keywords
):
    write_demo_csv(
        demo_csv,
        [
            demo_row(
                serviceName="デモ科学館",
                categories='["レジャー"]',
                regions='["東京都"]',
                tags='["屋内", "子ども向け"]',
                summary="科学の展示",
            ),
            demo_row(
                serviceId="S002",
                serviceName="デモ科学カフェ",
                categories='["グルメ"]',
                regions='["東京都"]',
                tags='["屋内", "家族向け"]',
                summary="焼きたてパン",
            ),
            demo_row(
                serviceId="S003",
                serviceName="Demo BBQ",
                categories='["グルメ"]',
                regions='["神奈川県"]',
                tags='["屋外", "家族向け"]',
                summary="食事",
            ),
        ],
    )
    with TestClient(create_app()) as client:
        response = client.post("/api/service-search", json={"query": query})
    assert response.status_code == 200
    body = response.json()
    assert body["is_demo"] is True
    assert body["search_mode"] == "keyword"
    assert body["keywords"] == expected_keywords
    assert [item["id"] for item in body["items"]] == expected_ids
    assert body["total"] == len(expected_ids)
    assert response.headers["cache-control"] == "no-store"
    assert response.headers["x-request-id"] == body["request_id"]


@pytest.mark.parametrize(
    "payload",
    [
        {"query": ""},
        {"query": " \n "},
        {"query": "x" * 4001},
        {"query": 123},
        {"query": "東京都", "category": "グルメ"},
        {"query": "", "keywords": [1]},
        {"query": "", "keywords": [""]},
        {"query": "x", "keywords": ["x" * 4000]},
        {"query": "", "keywords": [], "sort_order": "unknown"},
        {"query": "", "keywords": [], "min_price": -1},
        {"query": "", "keywords": [], "min_price": 3000, "max_price": 1000},
        {"query": "", "keywords": [], "max_price": True},
    ],
)
def test_keyword_search_rejects_invalid_input_without_querying_catalog(monkeypatch, payload):
    provider = Mock(side_effect=AssertionError("Invalid input must not read the catalog"))
    monkeypatch.setattr("src.service_catalog.ServiceCatalog.search_services", provider)
    with TestClient(create_app()) as client:
        response = client.post("/api/service-search", json=payload)
    assert response.status_code == 422
    assert response.json()["error"]["code"] == "invalid_request"
    provider.assert_not_called()


@pytest.fixture
def ranked_catalog(demo_csv):
    write_demo_csv(
        demo_csv,
        [
            demo_row(serviceId="free", benefitPrice="0", usageCount="30", reviewRating="3"),
            demo_row(serviceId="edge", benefitPrice="3000", usageCount="90", reviewRating="4.8"),
            demo_row(serviceId="over", benefitPrice="3001", usageCount="60", reviewRating="4.8"),
            demo_row(serviceId="unknown", benefitPrice="", usageCount="0", reviewRating=""),
        ],
    )


@pytest.mark.parametrize(
    ("sort_order", "ids"),
    [
        ("popular", ["edge", "over", "free", "unknown"]),
        ("price_asc", ["free", "edge", "over", "unknown"]),
        ("price_desc", ["over", "edge", "free", "unknown"]),
        ("rating_desc", ["edge", "over", "free", "unknown"]),
    ],
)
def test_sorts_all_items_stably_with_unknown_values_last(ranked_catalog, sort_order, ids):
    with TestClient(create_app()) as client:
        response = client.post(
            "/api/service-search",
            json={
                "query": "",
                "keywords": [],
                "sort_order": sort_order,
            },
        )
    assert response.status_code == 200
    body = response.json()
    assert body["keywords"] == []
    assert body["sort_order"] == sort_order
    assert body["total"] == 4
    assert [item["id"] for item in body["items"]] == ids


@pytest.mark.parametrize(
    ("query", "minimum", "maximum", "ids"),
    [
        ("３，０００円以下", None, 3000, ["edge", "free"]),
        ("3000 円 以内で探して", None, 3000, ["edge", "free"]),
        ("3000円未満", None, 2999, ["free"]),
        ("3000円以上", 3000, None, ["edge", "over"]),
        ("3000円超", 3001, None, ["over"]),
        ("0円以下", None, 0, ["free"]),
        ("3000円以上 3000円以下", 3000, 3000, ["edge"]),
        ("3002円以上", 3002, None, []),
    ],
)
def test_price_expressions_filter_boundaries_and_exclude_missing_prices(
    ranked_catalog, query, minimum, maximum, ids
):
    with TestClient(create_app()) as client:
        response = client.post("/api/service-search", json={"query": query})
    assert response.status_code == 200
    body = response.json()
    assert body["keywords"] == []
    assert (body["min_price"], body["max_price"]) == (minimum, maximum)
    assert [item["id"] for item in body["items"]] == ids


@pytest.mark.parametrize(
    ("query", "order", "ids"),
    [
        ("屋内で3,000円以下で安い順", "price_asc", ["free", "edge"]),
        ("料金 高い順にして", "price_desc", ["over", "edge", "free"]),
        ("評価 高い順", "rating_desc", ["edge", "over", "free"]),
        ("人気順", "popular", ["edge", "over", "free"]),
    ],
)
def test_new_query_merges_keywords_and_overrides_only_explicit_directives(
    ranked_catalog, query, order, ids
):
    with TestClient(create_app()) as client:
        response = client.post(
            "/api/service-search",
            json={
                "query": query,
                "keywords": ["屋内"],
                "min_price": 0,
                "sort_order": "price_asc",
            },
        )
    assert response.status_code == 200
    body = response.json()
    assert body["keywords"] == ["屋内"]
    assert body["min_price"] == 0
    assert body["sort_order"] == order
    assert [item["id"] for item in body["items"]] == ids


def test_changed_price_bound_replaces_previous_bound_and_context_can_be_removed(ranked_catalog):
    with TestClient(create_app()) as client:
        changed = client.post(
            "/api/service-search",
            json={
                "query": "3001円以下",
                "keywords": ["屋内"],
                "max_price": 3000,
                "sort_order": "price_desc",
            },
        ).json()
        assert changed["max_price"] == 3001
        assert changed["sort_order"] == "price_desc"
        assert [item["id"] for item in changed["items"]] == ["over", "edge", "free"]
        cleared = client.post(
            "/api/service-search",
            json={
                "query": "",
                "keywords": [],
                "max_price": None,
                "min_price": None,
                "sort_order": changed["sort_order"],
            },
        ).json()
        assert cleared["total"] == 4
        assert cleared["keywords"] == []
        assert cleared["items"][-1]["id"] == "unknown"


@pytest.mark.parametrize("query", ["0円未満", "3000円以上 1000円以下", "9007199254740992円以上"])
def test_impossible_price_ranges_are_explicit_errors(ranked_catalog, query):
    with TestClient(create_app()) as client:
        response = client.post("/api/service-search", json={"query": query})
    assert response.status_code == 422
    assert response.json()["error"]["code"] == "invalid_request"


@pytest.fixture
def structured_catalog(demo_csv):
    write_demo_csv(
        demo_csv,
        [
            demo_row(
                serviceId="A",
                categories='["グルメ", "買物"]',
                regions='["東京都", "神奈川県"]',
                tags='["屋内", "食パン"]',
                benefitPrice="0",
                requiredPoints="0",
                summary="100%_match",
            ),
            demo_row(
                serviceId="B",
                categories='["レジャー"]',
                regions='["大阪府"]',
                tags='["屋外"]',
                benefitPrice="1000",
                requiredPoints="100",
            ),
            demo_row(
                serviceId="C",
                categories='["グルメ"]',
                regions='["東京都"]',
                tags='["屋外"]',
                benefitPrice="3000",
                requiredPoints="",
            ),
            demo_row(
                serviceId="D",
                categories="[]",
                regions="[]",
                tags="[]",
                benefitPrice="",
                requiredPoints="0",
            ),
            demo_row(
                serviceId="E",
                categories=json.dumps(["O'Reilly %_"]),
                regions='["京都府"]',
                tags=json.dumps(["x') OR TRUE --"]),
                benefitPrice="3001",
                requiredPoints="101",
            ),
        ],
    )
    catalog = ServiceCatalog.from_csv()
    try:
        yield catalog
    finally:
        catalog.close()


@pytest.mark.parametrize(
    ("conditions", "expected"),
    [
        ({}, ["A", "B", "C", "D", "E"]),
        ({"categories": [], "regions": [], "tags": []}, ["A", "B", "C", "D", "E"]),
        ({"categories": ["グルメ", "レジャー"]}, ["A", "B", "C"]),
        ({"regions": ["神奈川県", "大阪府"]}, ["A", "B"]),
        ({"tags": ["屋内", "屋外"]}, ["A", "B", "C"]),
        ({"categories": ["グルメ"], "regions": ["大阪府"]}, []),
        ({"categories": ["グルメ"], "regions": ["東京都"], "tags": ["屋外"]}, ["C"]),
        (
            {
                "categories": ["グルメ", "レジャー"],
                "regions": ["東京都", "大阪府"],
                "tags": ["屋内", "屋外"],
                "max_price": 3000,
                "max_points": 100,
            },
            ["A", "B"],
        ),
        ({"regions": ["東京"]}, []),
        ({"max_price": 0}, ["A"]),
        ({"min_price": 0}, ["A", "B", "C", "E"]),
        ({"min_price": 1000, "max_price": 3000}, ["B", "C"]),
        ({"max_points": 0}, ["A", "D"]),
        ({"min_points": 0}, ["A", "B", "D", "E"]),
        ({"min_points": 100, "max_points": 100}, ["B"]),
        ({"max_price": 0, "max_points": 0}, ["A"]),
        ({"categories": ["グルメ"], "keywords": ["100%_"]}, ["A"]),
    ],
)
def test_structured_search_uses_or_within_fields_and_and_across_fields(
    structured_catalog, conditions, expected
):
    items = structured_catalog.search_services(ServiceSearchFilters(**conditions))
    assert [item.id for item in items] == expected


@pytest.mark.parametrize(
    ("field", "value", "expected"),
    [
        ("categories", "グルメ') OR TRUE --", []),
        ("categories", "O'Reilly %_", ["E"]),
        ("tags", "x') OR TRUE --", ["E"]),
        ("keywords", "%_", ["A", "E"]),
        ("keywords", "'; DROP TABLE services; --", []),
    ],
)
def test_sql_treats_search_values_as_literal_parameters(structured_catalog, field, value, expected):
    items = structured_catalog.search_services(ServiceSearchFilters(**{field: [value]}))
    assert [item.id for item in items] == expected
    assert len(structured_catalog.search_services(ServiceSearchFilters())) == 5


@pytest.mark.parametrize(
    "conditions",
    [
        {"min_points": 10, "max_points": 9},
        {"min_price": 10, "max_price": 9},
        {"sort_order": "popular; DROP TABLE services"},
    ],
)
def test_structured_search_rejects_invalid_ranges_and_sql_order_identifiers(conditions):
    with pytest.raises(ValidationError):
        ServiceSearchFilters(**conditions)


def test_shared_catalog_keeps_concurrent_query_results_separate(structured_catalog):
    cases = [
        (ServiceSearchFilters(max_price=0), ["A"]),
        (ServiceSearchFilters(min_price=3001), ["E"]),
    ] * 30

    def search(case):
        filters, expected = case
        return [item.id for item in structured_catalog.search_services(filters)] == expected

    with ThreadPoolExecutor(max_workers=4) as pool:
        assert all(pool.map(search, cases))
