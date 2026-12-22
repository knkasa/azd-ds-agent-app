import json
import logging
import threading
from concurrent.futures import ThreadPoolExecutor
from unittest.mock import AsyncMock as Mock
from unittest.mock import Mock as SyncMock
from uuid import UUID

import httpx2
import pytest
from fastapi.testclient import TestClient
from openai import APIConnectionError, APIStatusError, APITimeoutError
from pydantic import ValidationError

from src.errors import BackendError
from src.main import create_app
from src.schemas import Category
from src.settings import Settings


def assert_error(response, status, code):
    assert response.status_code == status
    body = response.json()
    assert body["error"]["code"] == code
    assert str(UUID(body["request_id"])) == response.headers["x-request-id"]
    return body


def test_unexpected_internal_exception_uses_generic_500(monkeypatch, capsys):
    monkeypatch.setattr(
        "src.main.get_categories", SyncMock(side_effect=RuntimeError("PRIVATE_INTERNAL_DETAILS"))
    )

    with TestClient(create_app()) as client:
        result = client.get("/api/categories")

    body = assert_error(result, 500, "internal_error")
    assert body["error"]["message"] == "The request could not be completed."
    assert "PRIVATE_INTERNAL_DETAILS" not in result.text
    captured = capsys.readouterr()
    logs = [json.loads(line) for line in captured.out.splitlines() if line.strip()]
    failures = [row for row in logs if row["event"] == "operation_failed"]
    assert len(failures) == 1
    failure = failures[0]
    assert failure["request_id"] == body["request_id"]
    assert failure["route"] == "/api/categories"
    assert failure["status_code"] == 500
    assert failure["error_code"] == "internal_error"
    assert failure["exception_type"] == "RuntimeError"
    assert set(failure) == {
        "timestamp",
        "level",
        "event",
        "request_id",
        "route",
        "status_code",
        "error_code",
        "exception_type",
        "operation",
        "stage",
        "code_location",
    }
    assert "PRIVATE_INTERNAL_DETAILS" not in captured.out + captured.err


def test_liveness_and_missing_readiness_are_lazy():
    factory = Mock(side_effect=AssertionError("Must remain lazy"))
    with TestClient(create_app(client_factory=factory)) as client:
        assert client.get("/health").json() == {"status": "ok"}
        assert_error(client.get("/ready"), 503, "configuration_unavailable")
        assert_error(
            client.post("/api/chat", json={"question": "Question"}),
            503,
            "configuration_unavailable",
        )
    factory.assert_not_called()


def test_category_model_is_immutable_and_dictionary_results_are_independent():
    from src.category_service import get_categories

    category = Category(id="ガバナンス", name=" ガバナンス ")
    assert category.id == category.name == "ガバナンス"
    with pytest.raises(ValidationError):
        category.name = "Changed"
    categories = get_categories()
    categories.clear()
    assert len(get_categories()) == 3


@pytest.mark.parametrize(
    "category_id,name", [("", "Name"), ("BAD", "Name"), ("a'", "Name"), ("common", " ")]
)
def test_category_model_rejects_invalid_catalog_entries(category_id, name):
    with pytest.raises(ValidationError):
        Category(id=category_id, name=name)


def test_categories_are_available_without_azure_configuration():
    factory = Mock(side_effect=AssertionError("Must remain lazy"))
    with TestClient(create_app(client_factory=factory)) as client:
        result = client.get("/api/categories")
        assert result.status_code == 200
        categories = result.json()["categories"]
        assert [category["id"] for category in categories] == [
            "ガバナンス",
            "人事・労務",
            "システム",
        ]
        assert {category["id"]: category["name"] for category in categories} == {
            "ガバナンス": "ガバナンス",
            "人事・労務": "人事・労務",
            "システム": "システム",
        }
        assert all(set(category) == {"id", "name"} and category["name"] for category in categories)
        assert result.headers["cache-control"] == "no-store"
    factory.assert_not_called()


@pytest.mark.parametrize(
    "category",
    [
        "unknown",
        "GOVERNANCE",
        " ",
        "governance' or true or 'x",
        "common",
        "manuals",
        "faq",
        "governance",
        "hr_labor",
        "systems",
    ],
)
def test_unknown_category_is_rejected_before_configuration_or_clients(category):
    factory = Mock(side_effect=AssertionError("Must remain lazy"))
    with TestClient(create_app(client_factory=factory)) as client:
        result = client.post("/api/chat", json={"question": "q", "category": category})
        assert_error(result, 400, "unknown_category")
        assert result.json()["error"] == {
            "code": "unknown_category",
            "message": "Unknown category.",
        }
    factory.assert_not_called()


@pytest.mark.parametrize("category", ["", 1, True, [], {}, "x" * 129])
def test_invalid_category_shape(category):
    with TestClient(create_app()) as client:
        assert_error(
            client.post("/api/chat", json={"question": "q", "category": category}),
            422,
            "invalid_request",
        )


@pytest.mark.parametrize("category", [None, "ガバナンス", "人事・労務", "システム"])
def test_category_is_passed_to_hybrid_search_per_request(configured, bundle, category):
    with TestClient(create_app(client_factory=Mock(return_value=bundle))) as client:
        result = client.post("/api/chat", json={"question": "q", "category": category})
        assert result.status_code == 200
        query = bundle.search.search.call_args.args[0]
        assert query["search"] == "q"
        assert query["vectorQueries"][0]["text"] == "q"
        if category is None:
            assert "filter" not in query
        else:
            from src.category_service import get_category_search_ids

            ids = ",".join(get_category_search_ids(category))
            assert query["filter"] == f"search.in(category, '{ids}', ',')"
        assert result.json()["answer"] == "An answer[0:0†source]"
        assert "extra_body" not in bundle.openai.responses.create.call_args.kwargs


@pytest.mark.parametrize("allowed_hosts", [None, "", "docs.test", "https://docs.test"])
def test_readiness_only_checks_configuration(configured, monkeypatch, allowed_hosts):
    if allowed_hosts is None:
        monkeypatch.delenv("CITATION_ALLOWED_HOSTS")
    else:
        monkeypatch.setenv("CITATION_ALLOWED_HOSTS", allowed_hosts)
    factory = Mock(side_effect=AssertionError("Must not contact Azure"))
    with TestClient(create_app(client_factory=factory)) as client:
        assert client.get("/ready").json() == {"status": "ready"}
    factory.assert_not_called()


@pytest.mark.parametrize(
    "allowed_hosts", [None, "", "private.blob.core.windows.net", "https://docs.test", "*.test"]
)
@pytest.mark.parametrize("category", [None, "人事・労務"])
def test_chat_citation_allowlist_is_scoped_to_app_settings(
    configured, monkeypatch, bundle, response_factory, allowed_hosts, category
):
    monkeypatch.setenv("MAX_RETRIEVED_DOCUMENTS", "4")
    bundle.search.search.return_value = [
        {
            **bundle.search.search.return_value[0],
            "chunk_id": f"chunk-{index}",
            "title": "Private employee handbook.pdf",
            "url": f"https://{host}/docs/a.pdf?sig=SECRET#page=2",
        }
        for index, host in enumerate(
            (
                "private.blob.core.windows.net",
                "other.blob.core.windows.net",
                "private.blob.core.windows.net.evil.test",
                "127.0.0.1",
            )
        )
    ]
    bundle.openai.responses.create.return_value = response_factory(
        text=json.dumps({"sections": [{"text": "An answer", "source_ids": [0, 1, 2, 3]}]})
    )
    if allowed_hosts is None:
        monkeypatch.delenv("CITATION_ALLOWED_HOSTS")
    else:
        monkeypatch.setenv("CITATION_ALLOWED_HOSTS", allowed_hosts)
    first_app = create_app(settings=Settings(), client_factory=Mock(return_value=bundle))
    # Later environment changes and a second app must not alter the first app's policy.
    monkeypatch.setenv("CITATION_ALLOWED_HOSTS", "other.blob.core.windows.net")
    second_app = create_app(client_factory=Mock(return_value=bundle))
    with TestClient(first_app) as first, TestClient(second_app) as second:
        for client, expected_host in (
            (first, allowed_hosts),
            (second, "other.blob.core.windows.net"),
            (first, allowed_hosts),
        ):
            result = client.post("/api/chat", json={"question": "q", "category": category})
            assert result.status_code == 200
            sources = result.json()["sources"]
            assert [source["url"] for source in sources] == [
                (f"https://{host}/docs/a.pdf#page=2" if host == expected_host else None)
                for host in (
                    "private.blob.core.windows.net",
                    "other.blob.core.windows.net",
                    "private.blob.core.windows.net.evil.test",
                    "127.0.0.1",
                )
            ]
            assert all(source["title"] == "Private employee handbook.pdf" for source in sources)
            for index, source in enumerate(sources):
                answer = result.json()["answer"]
                assert answer[source["start_index"] : source["end_index"]] == (
                    f"[0:{index}†source]"
                )
            assert "SECRET" not in result.text


@pytest.mark.parametrize("question", ["", "  \n\t", "x" * 4001, None, 1, [], {}])
def test_invalid_question_is_sanitized(question):
    with TestClient(create_app()) as client:
        result = client.post("/api/chat", json={"question": question})
        assert_error(result, 422, "invalid_request")
        assert "input" not in result.json()


@pytest.mark.parametrize("payload", [{}, {"question": "ok", "extra": "secret"}, []])
def test_invalid_payload(payload):
    with TestClient(create_app()) as client:
        assert_error(client.post("/api/chat", json=payload), 422, "invalid_request")


def test_invalid_json_and_validation_never_echo_input():
    secret = "PRIVATE_DOCUMENT_TOKEN"
    with TestClient(create_app()) as client:
        result = client.post(
            "/api/chat", content=secret, headers={"Content-Type": "application/json"}
        )
        assert_error(result, 422, "invalid_request")
        assert secret not in result.text


@pytest.mark.parametrize("question", ["  Question \n", "x", "x" * 4000, " " + "x" * 4000 + " "])
def test_chat_contract_trimming_and_cleanup(configured, bundle, question):
    factory = Mock(return_value=bundle)
    with TestClient(create_app(client_factory=factory)) as client:
        result = client.post("/api/chat", json={"question": question})
        assert result.status_code == 200
        assert set(result.json()) == {"answer", "sources", "request_id"}
        assert result.json()["answer"] == "An answer[0:0†source]"
        assert result.json()["sources"][0]["url"] == "https://docs.test/a.pdf#page=2"
        assert str(UUID(result.json()["request_id"])) == result.headers["x-request-id"]
        assert bundle.openai.responses.create.call_count == 2
        request = bundle.openai.responses.create.call_args.kwargs
        assert json.loads(request["input"])["question"] == question.strip()
        assert request["tools"] == []
        assert request["store"] is False
        assert "extra_body" not in request
        bundle.close.assert_not_called()
    bundle.close.assert_called_once()


@pytest.mark.parametrize("reference", [0, 99, None])
def test_chat_validates_evidence_references_without_exposing_search_payload(
    configured, bundle, response_factory, reference
):
    value = response_factory(
        text=json.dumps(
            {
                "sections": [
                    {"text": "An answer", "source_ids": [] if reference is None else [reference]}
                ]
            }
        )
    )
    bundle.openai.responses.create.return_value = value
    with TestClient(create_app(client_factory=Mock(return_value=bundle))) as client:
        result = client.post("/api/chat", json={"question": "Question"})
    if reference != 0:
        assert_error(result, 502, "upstream_failure")
        assert "SECRET" not in result.text
        return
    assert result.status_code == 200
    assert result.json()["answer"] == "An answer[0:0†source]"
    source = result.json()["sources"][0]
    assert {name: source[name] for name in ("title", "url", "start_index", "end_index")} == {
        "title": "Example PDF",
        "url": "https://docs.test/a.pdf#page=2",
        "start_index": 9,
        "end_index": 21,
    }
    assert source["document_match"]["status"] == "confirmed"
    assert "SECRET" not in result.text
    assert "page_number" not in source
    assert "preview" not in source


def test_sdk_is_async_and_client_is_reused(configured, bundle):
    threads = []
    original = bundle.openai.responses.create.return_value

    async def respond(**kwargs):
        threads.append(threading.current_thread().name)
        return original

    bundle.openai.responses.create.side_effect = respond
    factory = Mock(return_value=bundle)
    with TestClient(create_app(client_factory=factory)) as client:
        for _ in range(2):
            assert client.post("/api/chat", json={"question": "q"}).status_code == 200
    factory.assert_called_once()
    assert threads and all("worker" not in name.lower() for name in threads)


@pytest.mark.parametrize(
    "status", ["failed", "incomplete", "queued", "in_progress", "cancelled", None]
)
def test_noncompleted_response_is_not_returned(configured, bundle, response_factory, status):
    bundle.openai.responses.create.side_effect = None
    bundle.openai.responses.create.return_value = response_factory(status=status)
    with TestClient(create_app(client_factory=Mock(return_value=bundle))) as client:
        assert_error(client.post("/api/chat", json={"question": "q"}), 502, "upstream_failure")


@pytest.mark.parametrize(
    "status,expected",
    [
        (400, 502),
        (401, 503),
        (403, 503),
        (404, 502),
        (408, 504),
        (429, 503),
        (500, 502),
        (503, 503),
        (504, 504),
    ],
)
def test_upstream_statuses_are_generic(configured, bundle, status, expected):
    request = httpx2.Request("POST", "https://foundry.test/?secret=TOKEN")
    bundle.openai.responses.create.side_effect = APIStatusError(
        "PRIVATE_PROMPT_TOKEN",
        response=httpx2.Response(status, request=request),
        body={"secret": "PRIVATE_PROMPT_TOKEN"},
    )
    with TestClient(create_app(client_factory=Mock(return_value=bundle))) as client:
        result = client.post("/api/chat", json={"question": "PRIVATE_PROMPT_TOKEN"})
        assert_error(
            result,
            expected,
            (
                "upstream_throttled"
                if status == 429
                else {502: "upstream_failure", 503: "service_unavailable", 504: "upstream_timeout"}[
                    expected
                ]
            ),
        )
        assert "PRIVATE_PROMPT_TOKEN" not in result.text
        assert "foundry.test" not in result.text


@pytest.mark.parametrize(
    "error,expected,code",
    [
        (
            APITimeoutError(request=httpx2.Request("POST", "https://foundry.test")),
            504,
            "upstream_timeout",
        ),
        (
            APIConnectionError(request=httpx2.Request("POST", "https://foundry.test")),
            503,
            "service_unavailable",
        ),
        (RuntimeError("SECRET"), 502, "upstream_failure"),
    ],
)
def test_exceptions_are_generic(configured, bundle, error, expected, code):
    bundle.openai.responses.create.side_effect = error
    with TestClient(create_app(client_factory=Mock(return_value=bundle))) as client:
        result = client.post("/api/chat", json={"question": "q"})
        assert_error(result, expected, code)
        assert "SECRET" not in result.text


@pytest.mark.parametrize("blocked_stage", ["search_plan", "grounded_answer"])
def test_ten_admitted_requests_then_fast_rejection(configured, bundle, blocked_stage):
    import anyio

    entered = threading.Event()
    release = None
    original = bundle.openai.responses.create.return_value

    async def respond(**kwargs):
        nonlocal release
        if kwargs["text"]["format"]["name"] == blocked_stage:
            if release is None:
                release = anyio.Event()
            entered.set()
            await release.wait()
        return original

    bundle.openai.responses.create.side_effect = respond
    factory = Mock(return_value=bundle)
    with TestClient(create_app(client_factory=factory)) as client, ThreadPoolExecutor(11) as pool:
        pending = [pool.submit(client.post, "/api/chat", json={"question": "q"}) for _ in range(11)]
        try:
            from concurrent.futures import FIRST_COMPLETED, wait

            assert entered.wait(10)
            finished, _ = wait(pending, timeout=10, return_when=FIRST_COMPLETED)
            assert len(finished) == 1
            rejected = next(iter(finished)).result()
            assert_error(rejected, 429, "server_busy")
            assert rejected.json()["error"]["message"] == (
                "Service is busy. Please try again shortly"
            )
            assert client.get("/health").status_code == 200
        finally:
            if release is not None:
                client.portal.call(release.set)
        results = [item.result() for item in pending]
        assert sum(item.status_code == 200 for item in results) == 10
    factory.assert_called_once()


def test_json_logs_and_ids_do_not_contain_sensitive_input(configured, bundle, capsys):
    secret = "PRIVATE_PROMPT_DOCUMENT_BEARER_TOKEN"
    bundle.openai.responses.create.side_effect = RuntimeError(secret)
    with TestClient(create_app(client_factory=Mock(return_value=bundle))) as client:
        result = client.post(
            "/api/chat?token=" + secret,
            json={"question": secret},
            headers={"x-request-id": secret, "authorization": "Bearer " + secret},
        )
        bad = client.post("/api/chat", json={"question": "", "secret": secret})
        missing = client.get("/" + secret)
    captured = capsys.readouterr()
    assert secret not in captured.out + captured.err + result.text + bad.text + missing.text
    logs = [json.loads(line) for line in captured.out.splitlines() if line.strip()]
    requests = [row for row in logs if row["event"] == "request_completed"]
    assert len(requests) == 3
    assert requests[0]["request_id"] == result.json()["request_id"]
    assert requests[0]["route"] == "/api/chat"
    assert requests[2]["route"] == "unmatched"
    assert logging.getLogger("openai").disabled


@pytest.mark.parametrize(
    "no_evidence,expected_stage",
    [(True, "search"), (False, "response_parsing")],
)
def test_successful_chat_logs_completion_without_sensitive_content(
    configured, bundle, response_factory, capsys, no_evidence, expected_stage
):
    question = "PRIVATE_QUESTION"
    answer = "PRIVATE_GENERATED_ANSWER"
    evidence = "PRIVATE_EVIDENCE_CONTENT"
    token = "PRIVATE_BEARER_TOKEN"
    bundle.search.search.return_value[0]["content"] = evidence
    if no_evidence:
        bundle.search.search.return_value = []
    else:
        bundle.openai.responses.create.return_value = response_factory(
            text=json.dumps({"sections": [{"text": answer, "source_ids": [0]}]})
        )

    with TestClient(create_app(client_factory=Mock(return_value=bundle))) as client:
        result = client.post(
            "/api/chat?token=" + token,
            json={"question": question},
            headers={"authorization": "Bearer " + token},
        )
    captured = capsys.readouterr()
    logs = [json.loads(line) for line in captured.out.splitlines() if line.strip()]
    completions = [row for row in logs if row["event"] == "chat_completed"]

    assert result.status_code == 200
    assert len(completions) == 1
    completion = completions[0]
    assert completion["request_id"] == result.json()["request_id"]
    assert completion["route"] == "/api/chat"
    assert completion["status_code"] == 200
    assert completion["stage"] == expected_stage
    assert set(completion) == {
        "timestamp",
        "level",
        "event",
        "request_id",
        "route",
        "status_code",
        "stage",
    }
    assert all(
        value not in captured.out + captured.err
        for value in (question, answer, evidence, token)
    )


@pytest.mark.parametrize("status", [401, 403, 429, 503])
def test_upstream_503_logs_original_exception_and_status(configured, bundle, capsys, status):
    bundle.openai.responses.create.side_effect = APIStatusError(
        f'Error code: {status} - {{"message":"PRIVATE_RESPONSE"}}',
        response=httpx2.Response(status, request=httpx2.Request("POST", "https://foundry.test")),
        body={"message": "PRIVATE_RESPONSE"},
    )
    with TestClient(create_app(client_factory=Mock(return_value=bundle))) as client:
        result = client.post("/api/chat", json={"question": "private prompt"})
        assert_error(result, 503, "upstream_throttled" if status == 429 else "service_unavailable")
    captured = capsys.readouterr()
    logs = [json.loads(line) for line in captured.out.splitlines() if line.strip()]
    failures = [row for row in logs if row["event"] == "chat_failed"]
    assert len(failures) == 1
    assert failures[0]["request_id"] == result.json()["request_id"]
    assert failures[0]["stage"] == "query_planning"
    assert failures[0]["exception_type"] == "APIStatusError"
    assert failures[0]["upstream_status_code"] == status
    assert "exception_message" not in failures[0]
    assert "PRIVATE_RESPONSE" not in captured.out + captured.err + result.text
    assert "private prompt" not in captured.out + captured.err + result.text


def test_client_factory_503_logs_original_cause(configured, capsys):
    factory = Mock(side_effect=RuntimeError("client construction failed"))
    with TestClient(create_app(client_factory=factory)) as client:
        result = client.post("/api/chat", json={"question": "q"})
        assert_error(result, 503, "configuration_unavailable")
    logs = [json.loads(line) for line in capsys.readouterr().out.splitlines() if line.strip()]
    failure = next(row for row in logs if row["event"] == "chat_failed")
    assert failure["request_id"] == result.json()["request_id"]
    assert failure["stage"] == "client_initialization"
    assert failure["exception_type"] == "RuntimeError"
    assert "exception_message" not in failure
    assert "upstream_status_code" not in failure


def test_missing_configuration_503_logs_validation_stage(capsys):
    factory = Mock()
    with TestClient(create_app(client_factory=factory)) as client:
        result = client.post("/api/chat", json={"question": "q"})
        assert_error(result, 503, "configuration_unavailable")
    logs = [json.loads(line) for line in capsys.readouterr().out.splitlines() if line.strip()]
    failure = next(row for row in logs if row["event"] == "chat_failed")
    assert failure["request_id"] == result.json()["request_id"]
    assert failure["stage"] == "configuration_validation"
    assert "upstream_status_code" not in failure
    factory.assert_not_called()


@pytest.mark.parametrize(
    "question,message,sentinel",
    [
        ("token", "access_token=opaque-value", "opaque-value"),
        ("Internal merger roadmap [draft]", "Internal merger roadmap [draft]", "merger roadmap"),
    ],
)
def test_error_summary_does_not_leak_partial_prompt_or_credential(
    configured, bundle, capsys, question, message, sentinel
):
    bundle.openai.responses.create.side_effect = RuntimeError(message)
    with TestClient(create_app(client_factory=Mock(return_value=bundle))) as client:
        result = client.post("/api/chat", json={"question": question})
        assert_error(result, 502, "upstream_failure")
    captured = capsys.readouterr()
    assert sentinel not in captured.out + captured.err + result.text
    logs = [json.loads(line) for line in captured.out.splitlines() if line.strip()]
    failure = next(row for row in logs if row["event"] == "chat_failed")
    assert "exception_message" not in failure


@pytest.mark.anyio
async def test_local_429_logs_admission_stage_without_upstream_status(configured, capsys):
    import anyio

    from src.logging_config import configure_logging
    from src.service import ChatService

    configure_logging()
    service = ChatService(Settings(), Mock())
    service._capacity = SyncMock(acquire_nowait=SyncMock(side_effect=anyio.WouldBlock))
    with pytest.raises(BackendError):
        await service.chat("q", request_id="test-request")
    failure = json.loads(capsys.readouterr().out.strip())
    assert failure["stage"] == "admission"
    assert failure["error_code"] == "server_busy"
    assert failure["request_id"] == "test-request"
    assert "upstream_status_code" not in failure
    service._capacity.release.assert_not_called()
