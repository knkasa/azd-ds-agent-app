"""Offline prebuilt-detector contracts; no real identifiers, secrets, or Azure calls."""

import asyncio
import json
from contextlib import contextmanager, suppress
from time import time
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import anyio
import httpx2
import pytest
from azure.core.credentials import AccessToken
from azure.core.credentials_async import AsyncTokenCredential
from fastapi.testclient import TestClient

from src.errors import BackendError
from src.input_guardrail import (
    BLOCKED_PII_CATEGORIES,
    MAX_PII_RESPONSE_BYTES,
    PII_API_VERSION,
    PII_TIMEOUT_SECONDS,
    AsyncPiiClient,
)
from src.main import create_app
from src.service import ChatService
from src.settings import Settings


def language_result(language="en", *, confidence=1.0, warnings=None):
    return {
        "kind": "LanguageDetectionResults",
        "results": {
            "documents": [
                {
                    "id": "input",
                    "detectedLanguage": {
                        "iso6391Name": language,
                        "name": "Japanese" if language == "ja" else "English",
                        "confidenceScore": confidence,
                    },
                    "warnings": warnings or [],
                }
            ],
            "errors": [],
            "modelVersion": "offline-model",
        },
    }


def pii_result(entities=None, *, warnings=None, text="Synthetic input only"):
    return {
        "kind": "PiiEntityRecognitionResults",
        "results": {
            "documents": [
                {
                    "id": "input",
                    "entities": entities or [],
                    "warnings": warnings or [],
                    "redactedText": text,
                }
            ],
            "errors": [],
            "modelVersion": "offline-model",
        },
    }


def unsupported_language_result(kind):
    # Azure can return HTTP 200 with no documents and an explicit analysis error.
    return {
        "kind": kind,
        "results": {
            "documents": [],
            "errors": [
                {
                    "id": "input",
                    "error": {
                        "code": "InvalidArgument",
                        "message": "SYNTHETIC_DETECTION",
                        "innererror": {
                            "code": "UnsupportedLanguageCode",
                            "message": "SYNTHETIC_DETECTION",
                        },
                    },
                }
            ],
            "modelVersion": "offline-model",
        },
    }


def detection(category, *, confidence=0.8):
    return {
        "category": category,
        "type": category,
        "confidenceScore": confidence,
        "offset": 0,
        "length": 18,
        "text": "SYNTHETIC_DETECTION",
    }


@pytest.fixture
async def make_pii_client(monkeypatch):
    clients = []

    async def create(handler, *, language_response=None):
        credential = AsyncMock(spec=AsyncTokenCredential)
        credential.get_token.return_value = AccessToken("offline-pii-token", int(time()) + 3600)
        client = AsyncPiiClient(
            Settings(AZURE_LANGUAGE_ENDPOINT="https://test-foundry.cognitiveservices.azure.com/"),
            credential,
        )
        clients.append(client)
        old_session = client._session
        await old_session.aclose()
        requests = []
        if language_response is None:
            language_response = httpx2.Response(200, json=language_result())

        def respond(request):
            requests.append(request)
            kind = json.loads(request.content)["kind"]
            if kind == "LanguageDetection":
                return language_response
            assert kind == "PiiEntityRecognition", "Unexpected analysis operation"
            return handler(request)

        session = httpx2.AsyncClient(
            transport=httpx2.MockTransport(respond),
            trust_env=old_session.trust_env,
            follow_redirects=old_session.follow_redirects,
        )
        monkeypatch.setattr(client, "_session", session)
        return SimpleNamespace(
            client=client,
            credential=credential,
            requests=requests,
            session=session,
            language_response=language_response,
        )

    try:
        yield create
    finally:
        for client in clients:
            await client.close()


@pytest.mark.anyio
@pytest.mark.parametrize(
    "question,language",
    [
        ("制度の条件を教えてください。", "ja"),
        ("Explain the policy.", "en"),
        pytest.param(
            "AI事業者ガイドラインの目的と主な留意点を教えてください。",
            "ja",
            id="original-japanese-query-live-shaped-results",
        ),
        ("制度の条件を教えてください。", "en"),
        ("Explain the policy.", "ja"),
    ],
)
async def test_only_user_input_is_sent_to_prebuilt_detector(make_pii_client, question, language):
    assert PII_API_VERSION == "2026-05-15-preview"
    response = httpx2.Response(200, json=pii_result(text=question))
    rig = await make_pii_client(
        lambda request: response,
        language_response=httpx2.Response(200, json=language_result(language)),
    )
    assert await rig.client.check(question, timeout=9) is None
    assert len(rig.requests) == 2
    for request in rig.requests:
        assert request.method == "POST"
        assert str(request.url) == (
            "https://test-foundry.cognitiveservices.azure.com/language/:analyze-text"
            f"?api-version={PII_API_VERSION}"
        )
        assert request.headers["authorization"] == "Bearer offline-pii-token"
        assert "ocp-apim-subscription-key" not in request.headers
    language_payload, payload = [json.loads(request.content) for request in rig.requests]
    assert language_payload == {
        "kind": "LanguageDetection",
        "parameters": {"modelVersion": "latest", "loggingOptOut": True},
        "analysisInput": {"documents": [{"id": "input", "text": question}]},
    }
    assert payload["kind"] == "PiiEntityRecognition"
    assert payload["analysisInput"] == {
        "documents": [{"id": "input", "language": language, "text": question}]
    }
    assert payload["parameters"] == {
        "modelVersion": "latest",
        "loggingOptOut": True,
        "piiCategories": list(BLOCKED_PII_CATEGORIES),
        "confidenceScoreThreshold": {"default": 0.0},
        "stringIndexType": "UnicodeCodePoint",
    }
    rig.credential.get_token.assert_awaited_once_with(
        "https://cognitiveservices.azure.com/.default"
    )
    assert rig.session.follow_redirects is False
    assert rig.session.trust_env is False
    assert "detectedLanguage" not in response.json()["results"]["documents"][0]
    assert rig.language_response.is_closed
    assert response.is_closed


@pytest.mark.anyio
async def test_cached_token_is_reused_for_both_analyses_and_later_checks(make_pii_client):
    rig = await make_pii_client(lambda request: httpx2.Response(200, json=pii_result()))
    for _ in range(2):
        assert await rig.client.check("Synthetic input only", timeout=15) is None
    assert [json.loads(request.content)["kind"] for request in rig.requests] == [
        "LanguageDetection",
        "PiiEntityRecognition",
        "LanguageDetection",
        "PiiEntityRecognition",
    ]
    assert all(
        request.headers["authorization"] == "Bearer offline-pii-token" for request in rig.requests
    )
    rig.credential.get_token.assert_awaited_once_with(
        "https://cognitiveservices.azure.com/.default"
    )


def test_policy_is_explicit_and_does_not_block_unselected_categories():
    assert len(BLOCKED_PII_CATEGORIES) == len(set(BLOCKED_PII_CATEGORIES))
    assert {
        "JPMyNumberPersonal",
        "JPPassportNumber",
        "JPResidenceCardNumber",
        "CreditCardNumber",
        "JPBankAccountNumber",
        "Password",
        "AzureSAS",
        "SQLServerConnectionString",
    } <= set(BLOCKED_PII_CATEGORIES)
    assert not {
        "Person",
        "PhoneNumber",
        "Email",
        "Address",
        "Organization",
        "Date",
        "ExpirationDate",
        "JPMyNumberCorporate",
        "All",
        "Default",
    }.intersection(BLOCKED_PII_CATEGORIES)


@pytest.mark.anyio
@pytest.mark.parametrize("category", BLOCKED_PII_CATEGORIES)
async def test_each_selected_detection_blocks_without_exposing_values(make_pii_client, category):
    rig = await make_pii_client(
        lambda request: httpx2.Response(200, json=pii_result([detection(category)]))
    )
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=1)
    assert caught.value.status_code == 400
    assert caught.value.code == "input_pii_detected"
    assert "SYNTHETIC_DETECTION" not in str(caught.value)
    assert category not in str(caught.value)
    assert caught.value.__cause__ is None
    assert len(rig.requests) == 2


@pytest.mark.anyio
@pytest.mark.parametrize("confidence", [0.0, 0.01, 0.5, 1.0])
async def test_no_detected_entity_is_silently_allowed_by_confidence(make_pii_client, confidence):
    rig = await make_pii_client(
        lambda request: httpx2.Response(
            200,
            json=pii_result(
                [detection("Password", confidence=confidence)],
                text="*" * len("Synthetic input only"),
            ),
        )
    )
    with pytest.raises(BackendError, match="Please remove") as caught:
        await rig.client.check("Synthetic input only", timeout=1)
    assert caught.value.status_code == 400
    assert caught.value.code == "input_pii_detected"
    assert len(rig.requests) == 2


@pytest.mark.anyio
@pytest.mark.parametrize("timeout", [0.01, 1.0, 5.0, 10.0, 15.0, 120.0])
async def test_transport_timeout_is_bounded(make_pii_client, monkeypatch, timeout):
    # Use a deterministic transport-budget clock. A real 10ms deadline can expire
    # from Windows scheduling alone; separate expiry tests exercise real scopes.
    guardrail_timeout = min(PII_TIMEOUT_SECONDS, timeout)

    @contextmanager
    def budget(seconds):
        assert seconds == guardrail_timeout
        yield SimpleNamespace(deadline=100.0 + seconds)

    monkeypatch.setattr(anyio, "fail_after", budget)
    monkeypatch.setattr(
        anyio, "current_time", Mock(side_effect=[100.0, 100.0 + guardrail_timeout / 10])
    )
    rig = await make_pii_client(lambda request: httpx2.Response(200, json=pii_result()))
    await rig.client.check("Synthetic input only", timeout=timeout)
    assert len(rig.requests) == 2
    remaining = min(PII_TIMEOUT_SECONDS, timeout)
    for request in rig.requests:
        limits = request.extensions["timeout"]
        assert 0 < limits["connect"] <= min(5.0, remaining)
        assert 0 < limits["read"] <= remaining
        assert limits["write"] == limits["read"] == limits["pool"]
        remaining = limits["read"]


@pytest.mark.anyio
@pytest.mark.parametrize("timeout", [0.0, -0.01])
async def test_expired_transport_budget_never_sends_analysis(make_pii_client, timeout):
    rig = await make_pii_client(lambda request: httpx2.Response(200, json=pii_result()))
    with pytest.raises(TimeoutError):
        await rig.client._analyze({}, "offline-pii-token", timeout=timeout)
    assert rig.requests == []


@pytest.mark.anyio
@pytest.mark.parametrize(
    "payload",
    [
        None,
        {},
        [],
        {"kind": "EntityRecognitionResults"},
        {"kind": "PiiEntityRecognitionResults", "results": {"documents": [], "errors": []}},
        {
            "kind": "PiiEntityRecognitionResults",
            "results": {
                "documents": [{"id": "other", "entities": [], "warnings": []}],
                "errors": [],
            },
        },
        {
            "kind": "PiiEntityRecognitionResults",
            "results": {
                "documents": [{"id": "input", "warnings": []}],
                "errors": [],
            },
        },
        {
            "kind": "PiiEntityRecognitionResults",
            "results": {
                "documents": [{"id": "input", "entities": [], "warnings": []}],
                "errors": [{"message": "SYNTHETIC_DETECTION"}],
            },
        },
        pii_result(warnings=[{"code": "DocumentTruncated", "message": "SYNTHETIC_DETECTION"}]),
        pii_result([{}]),
        pii_result([None]),
        pii_result([detection("UnknownCategory")]),
        pii_result([detection("Password", confidence=True)]),
        pii_result([detection("Password", confidence="0.9")]),
        pii_result([detection("Password", confidence=-0.1)]),
        pii_result([detection("Password", confidence=1.1)]),
        unsupported_language_result("PiiEntityRecognitionResults"),
    ],
)
async def test_bad_or_incomplete_analysis_fails_closed(make_pii_client, payload):
    rig = await make_pii_client(lambda request: httpx2.Response(200, json=payload))
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=1)
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert "SYNTHETIC_DETECTION" not in str(caught.value)
    assert len(rig.requests) == 2


@pytest.mark.anyio
@pytest.mark.parametrize(
    "payload",
    [
        None,
        {},
        [],
        pii_result(),
        {
            "kind": "LanguageDetectionResults",
            "results": {"documents": [], "errors": [], "modelVersion": "offline-model"},
        },
        language_result(warnings=[{"code": "DocumentTruncated", "message": "SYNTHETIC"}]),
        unsupported_language_result("LanguageDetectionResults"),
    ],
)
async def test_bad_language_analysis_stops_without_pii_or_fallback(make_pii_client, payload):
    pii_handler = Mock()
    rig = await make_pii_client(pii_handler, language_response=httpx2.Response(200, json=payload))
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=15)
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert len(rig.requests) == 1
    assert json.loads(rig.requests[0].content)["kind"] == "LanguageDetection"
    pii_handler.assert_not_called()
    assert rig.language_response.is_closed


@pytest.mark.anyio
@pytest.mark.parametrize(
    "language",
    [None, {}, [], "ja", {"iso6391Name": "ja"}, {"confidenceScore": 1.0}],
)
async def test_incomplete_detected_language_never_defaults_to_english(make_pii_client, language):
    payload = language_result()
    payload["results"]["documents"][0]["detectedLanguage"] = language
    pii_handler = Mock()
    rig = await make_pii_client(pii_handler, language_response=httpx2.Response(200, json=payload))
    with pytest.raises(BackendError) as caught:
        await rig.client.check("制度の条件を教えてください。", timeout=15)
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert len(rig.requests) == 1
    pii_handler.assert_not_called()


@pytest.mark.anyio
@pytest.mark.parametrize(
    "language", [None, 42, "", "und", "mul", "auto", "(Unknown)", "JA", "english", "ja\n"]
)
async def test_invalid_or_unsupported_language_never_reaches_pii(make_pii_client, language):
    pii_handler = Mock()
    rig = await make_pii_client(
        pii_handler, language_response=httpx2.Response(200, json=language_result(language))
    )
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=15)
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert len(rig.requests) == 1
    pii_handler.assert_not_called()


@pytest.mark.anyio
@pytest.mark.parametrize("confidence", [None, True, "0.9", -0.1, 1.1])
async def test_invalid_language_confidence_stops_before_pii(make_pii_client, confidence):
    pii_handler = Mock()
    rig = await make_pii_client(
        pii_handler,
        language_response=httpx2.Response(200, json=language_result(confidence=confidence)),
    )
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=15)
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert len(rig.requests) == 1
    pii_handler.assert_not_called()


@pytest.mark.anyio
@pytest.mark.parametrize("phase", ["language", "pii"])
@pytest.mark.parametrize(
    "path",
    [
        ("kind",),
        ("results",),
        ("results", "documents"),
        ("results", "errors"),
        ("results", "modelVersion"),
        ("results", "documents", 0, "id"),
        ("results", "documents", 0, "warnings"),
    ],
)
async def test_missing_analysis_envelope_fields_fail_closed(make_pii_client, phase, path):
    payload = language_result() if phase == "language" else pii_result()
    parent = payload
    for key in path[:-1]:
        parent = parent[key]
    del parent[path[-1]]
    response = httpx2.Response(200, json=payload)
    rig = await make_pii_client(
        lambda request: response,
        language_response=response if phase == "language" else None,
    )
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=15)
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert len(rig.requests) == (1 if phase == "language" else 2)
    assert response.is_closed


@pytest.mark.anyio
@pytest.mark.parametrize("phase", ["language", "pii"])
@pytest.mark.parametrize(
    "path,value",
    [
        (("kind",), "EntityRecognitionResults"),
        (("results",), []),
        (("results", "errors"), None),
        (("results", "errors"), {}),
        (("results", "errors"), [{"message": "SYNTHETIC_DETECTION"}]),
        (("results", "modelVersion"), None),
        (("results", "modelVersion"), 42),
        (("results", "modelVersion"), ""),
        (("results", "modelVersion"), " "),
        (("results", "documents"), None),
        (("results", "documents"), {}),
        (("results", "documents"), []),
        (("results", "documents"), [None]),
        (("results", "documents"), [{"id": "input"}, {"id": "input"}]),
        (("results", "documents", 0, "id"), "other"),
        (("results", "documents", 0, "id"), None),
        (("results", "documents", 0, "warnings"), None),
        (("results", "documents", 0, "warnings"), {}),
        (("results", "documents", 0, "warnings"), [{"code": "DocumentTruncated"}]),
    ],
)
async def test_invalid_analysis_envelope_fields_fail_closed(make_pii_client, phase, path, value):
    payload = language_result() if phase == "language" else pii_result()
    parent = payload
    for key in path[:-1]:
        parent = parent[key]
    parent[path[-1]] = value
    response = httpx2.Response(200, json=payload)
    rig = await make_pii_client(
        lambda request: response,
        language_response=response if phase == "language" else None,
    )
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=15)
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert "SYNTHETIC_DETECTION" not in str(caught.value)
    assert len(rig.requests) == (1 if phase == "language" else 2)
    assert response.is_closed


@pytest.mark.anyio
@pytest.mark.parametrize("phase", ["language", "pii"])
@pytest.mark.parametrize(
    "problem",
    [
        "not-json",
        "empty",
        "truncated-json",
        "duplicate-kind",
        "duplicate-errors",
        "duplicate-document-id",
        "nonstandard-error-constant",
    ],
)
async def test_invalid_json_is_never_treated_as_no_detection(make_pii_client, phase, problem):
    payload = language_result() if phase == "language" else pii_result()
    body = json.dumps(payload)
    if problem == "not-json":
        body = "not-json"
    elif problem == "empty":
        body = ""
    elif problem == "truncated-json":
        body = body[:-1]
    elif problem == "duplicate-kind":
        body = body[:-1] + ', "kind": ' + json.dumps(payload["kind"]) + "}"
    elif problem == "duplicate-errors":
        body = body.replace('"errors": []', '"errors": [], "errors": []')
    elif problem == "duplicate-document-id":
        body = body.replace('"id": "input"', '"id": "input", "id": "input"')
    else:
        assert problem == "nonstandard-error-constant"
        body = body.replace('"errors": []', '"errors": NaN')
    response = httpx2.Response(200, content=body.encode())
    rig = await make_pii_client(
        lambda request: response,
        language_response=response if phase == "language" else None,
    )
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=1)
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert len(rig.requests) == (1 if phase == "language" else 2)
    assert response.is_closed


@pytest.mark.anyio
@pytest.mark.parametrize(
    "field,value",
    [
        ("redactedText", None),
        ("redactedText", 42),
        ("redactedText", ""),
        ("redactedText", "Truncated input"),
        ("entities", None),
        ("entities", {}),
    ],
)
async def test_incomplete_success_fields_fail_closed(make_pii_client, field, value):
    payload = pii_result()
    payload["results"]["documents"][0][field] = value
    rig = await make_pii_client(lambda request: httpx2.Response(200, json=payload))
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=1)
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert len(rig.requests) == 2


@pytest.mark.anyio
@pytest.mark.parametrize(
    "phase,field", [("language", "detectedLanguage"), ("pii", "redactedText"), ("pii", "entities")]
)
async def test_missing_phase_specific_success_fields_fail_closed(make_pii_client, phase, field):
    payload = language_result() if phase == "language" else pii_result()
    del payload["results"]["documents"][0][field]
    response = httpx2.Response(200, json=payload)
    rig = await make_pii_client(
        lambda request: response,
        language_response=response if phase == "language" else None,
    )
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=15)
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert len(rig.requests) == (1 if phase == "language" else 2)


@pytest.mark.anyio
@pytest.mark.parametrize("metadata_language", [None, "ja", "en"])
async def test_pii_language_metadata_is_optional(make_pii_client, metadata_language):
    payload = pii_result()
    if metadata_language is not None:
        payload["results"]["documents"][0]["detectedLanguage"] = language_result(metadata_language)[
            "results"
        ]["documents"][0]["detectedLanguage"]
    rig = await make_pii_client(
        lambda request: httpx2.Response(200, json=payload),
        language_response=httpx2.Response(200, json=language_result("ja")),
    )
    assert await rig.client.check("Synthetic input only", timeout=15) is None
    assert len(rig.requests) == 2
    assert json.loads(rig.requests[1].content)["analysisInput"]["documents"][0]["language"] == "ja"


@pytest.mark.anyio
@pytest.mark.parametrize("phase", ["language", "pii"])
@pytest.mark.parametrize("constant", ["NaN", "Infinity", "-Infinity"])
async def test_nonstandard_constants_in_ignored_fields_fail_closed(
    make_pii_client, phase, constant
):
    result = language_result() if phase == "language" else pii_result()
    payload = json.dumps(result)[:-1] + f', "unexpected": {constant}' + "}"
    response = httpx2.Response(200, content=payload.encode())
    rig = await make_pii_client(
        lambda request: response,
        language_response=response if phase == "language" else None,
    )
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=1)
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert len(rig.requests) == (1 if phase == "language" else 2)


class ObservedStream(httpx2.AsyncByteStream):
    def __init__(self, content):
        self.content = content
        self.reads = 0
        self.closed = False

    async def __aiter__(self):
        self.reads += 1
        yield self.content

    async def aclose(self):
        self.closed = True


@pytest.mark.anyio
@pytest.mark.parametrize("phase", ["language", "pii"])
@pytest.mark.parametrize("status", [301, 302, 307, 308, 400, 401, 403, 429, 500, 503])
async def test_service_failures_never_read_error_bodies_or_follow_redirects(
    make_pii_client, capsys, phase, status
):
    stream = ObservedStream(b"SYNTHETIC_DETECTION")
    response = httpx2.Response(
        status,
        stream=stream,
        headers={"Location": "https://untrusted.test/collect"},
    )
    rig = await make_pii_client(
        lambda request: response,
        language_response=response if phase == "language" else None,
    )
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=1)
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert caught.value.__cause__ is None
    assert len(rig.requests) == (1 if phase == "language" else 2)
    assert stream.reads == 0
    assert stream.closed
    assert rig.session.follow_redirects is False
    captured = capsys.readouterr()
    for value in ("SYNTHETIC_DETECTION", "Synthetic input only", "offline-pii-token"):
        assert value not in str(caught.value)
        assert value not in captured.out + captured.err


@pytest.mark.anyio
@pytest.mark.parametrize("phase", ["language", "pii"])
async def test_oversized_detection_response_fails_closed_and_closes(make_pii_client, phase):
    stream = ObservedStream(b" " * (MAX_PII_RESPONSE_BYTES + 1))
    response = httpx2.Response(200, stream=stream)
    rig = await make_pii_client(
        lambda request: response,
        language_response=response if phase == "language" else None,
    )
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=1)
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert len(rig.requests) == (1 if phase == "language" else 2)
    assert stream.closed


class BlockingStream(httpx2.AsyncByteStream):
    def __init__(self, payload=None):
        self.content = json.dumps(pii_result() if payload is None else payload).encode()
        self.started = anyio.Event()
        self.release = anyio.Event()
        self.closed = False

    async def __aiter__(self):
        self.started.set()
        await self.release.wait()
        yield self.content

    async def aclose(self):
        self.closed = True


@pytest.mark.anyio
@pytest.mark.parametrize("phase", ["language", "pii"])
async def test_cancellation_propagates_and_closes_inflight_analysis(make_pii_client, capsys, phase):
    stream = BlockingStream(language_result() if phase == "language" else pii_result())
    response = httpx2.Response(200, stream=stream)
    rig = await make_pii_client(
        lambda request: response,
        language_response=response if phase == "language" else None,
    )
    task = asyncio.create_task(rig.client.check("Synthetic input only", timeout=15))
    try:
        with anyio.fail_after(5):
            await stream.started.wait()
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task
    finally:
        if not task.done():
            task.cancel()
            with suppress(asyncio.CancelledError):
                await task
    assert task.cancelled()
    assert len(rig.requests) == (1 if phase == "language" else 2)
    assert stream.closed
    assert response.is_closed
    rig.credential.get_token.assert_awaited_once()
    captured = capsys.readouterr()
    for value in ("Synthetic input only", "offline-pii-token"):
        assert value not in captured.out + captured.err


@pytest.mark.anyio
@pytest.mark.parametrize("expire_at", ["token", "language", "pii"])
async def test_shared_deadline_covers_token_and_both_response_reads(
    make_pii_client, monkeypatch, capsys, expire_at
):
    budgets = []
    original_fail_after = anyio.fail_after

    @contextmanager
    def observed_budget(seconds):
        with original_fail_after(seconds) as scope:
            budgets.append((seconds, scope))
            yield scope

    monkeypatch.setattr(anyio, "fail_after", observed_budget)
    language_stream = BlockingStream(language_result())
    pii_stream = BlockingStream()
    rig = await make_pii_client(
        lambda request: httpx2.Response(200, stream=pii_stream),
        language_response=httpx2.Response(200, stream=language_stream),
    )
    token_started, token_release = anyio.Event(), anyio.Event()

    async def get_token(*args, **kwargs):
        token_started.set()
        await token_release.wait()
        return AccessToken("offline-pii-token", int(time()) + 3600)

    rig.credential.get_token.side_effect = get_token
    task = asyncio.create_task(rig.client.check("Synthetic input only", timeout=120))
    try:
        # This fence only detects a hung test; expiry itself is event-driven, not a sleep.
        async with asyncio.timeout(5):
            await token_started.wait()
            assert len(budgets) == 1
            seconds, scope = budgets[0]
            assert seconds == PII_TIMEOUT_SECONDS == 15.0
            deadline = scope.deadline
            assert rig.requests == []
            if expire_at != "token":
                token_release.set()
                await language_stream.started.wait()
                assert len(rig.requests) == 1
                assert len(budgets) == 1
                assert scope.deadline == deadline
                if expire_at == "pii":
                    language_stream.release.set()
                    await pii_stream.started.wait()
                    assert len(rig.requests) == 2
                    assert language_stream.closed
                    assert len(budgets) == 1
                    assert scope.deadline == deadline
                    language_limit, pii_limit = [
                        request.extensions["timeout"]["read"] for request in rig.requests
                    ]
                    assert 0 < pii_limit <= language_limit <= seconds
            # Expire the real scope while the selected phase is blocked at a checkpoint.
            scope.deadline = asyncio.get_running_loop().time() - 1
            with pytest.raises(BackendError) as caught:
                await task
    finally:
        if not task.done():
            task.cancel()
            with suppress(asyncio.CancelledError):
                await task
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert caught.value.__cause__ is None
    assert len(budgets) == 1
    assert len(rig.requests) == {"token": 0, "language": 1, "pii": 2}[expire_at]
    if expire_at != "token":
        assert language_stream.closed
    if expire_at == "pii":
        assert pii_stream.closed
    rig.credential.get_token.assert_awaited_once_with(
        "https://cognitiveservices.azure.com/.default"
    )
    captured = capsys.readouterr()
    for value in ("Synthetic input only", "offline-pii-token"):
        assert value not in str(caught.value)
        assert value not in captured.out + captured.err


@pytest.mark.anyio
@pytest.mark.parametrize("phase", ["language", "pii"])
@pytest.mark.parametrize("exception", [httpx2.ConnectError, httpx2.ReadTimeout])
async def test_network_failures_in_either_analysis_never_fallback_or_leak(
    make_pii_client, capsys, phase, exception
):
    class FailedStream(ObservedStream):
        async def __aiter__(self):
            self.reads += 1
            raise exception("SYNTHETIC_DETECTION")
            yield self.content

    stream = FailedStream(b"")
    response = httpx2.Response(200, stream=stream)
    rig = await make_pii_client(
        lambda request: response,
        language_response=response if phase == "language" else None,
    )
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=15)
    assert caught.value.code == "input_guardrail_unavailable"
    assert caught.value.status_code == 503
    assert caught.value.__cause__ is None
    assert len(rig.requests) == (1 if phase == "language" else 2)
    assert stream.reads == 1
    assert stream.closed
    captured = capsys.readouterr()
    for value in ("SYNTHETIC_DETECTION", "Synthetic input only", "offline-pii-token"):
        assert value not in str(caught.value)
        assert value not in captured.out + captured.err


@pytest.mark.anyio
@pytest.mark.parametrize("exception", [RuntimeError, httpx2.ConnectError])
async def test_auth_or_network_errors_do_not_leak_diagnostics(make_pii_client, exception):
    rig = await make_pii_client(lambda request: httpx2.Response(200, json=pii_result()))
    rig.credential.get_token.side_effect = exception("SYNTHETIC_DETECTION")
    with pytest.raises(BackendError) as caught:
        await rig.client.check("Synthetic input only", timeout=1)
    assert str(caught.value) == "The input safety check is unavailable. Please try again later."
    assert rig.requests == []


@pytest.mark.parametrize(
    "endpoint",
    [
        "",
        "http://test.cognitiveservices.azure.com",
        "https://untrusted.test",
        "https://test.cognitiveservices.azure.com.untrusted.test",
        "https://test.cognitiveservices.azure.com:443",
        "https://user:secret@test.cognitiveservices.azure.com",
        "https://test.cognitiveservices.azure.com/path",
        "https://test.cognitiveservices.azure.com?key=secret",
        "https://test.cognitiveservices.azure.com#fragment",
    ],
)
def test_invalid_detector_config_is_not_ready_and_never_constructs_clients(configured, endpoint):
    factory = AsyncMock()
    with TestClient(
        create_app(settings=Settings(AZURE_LANGUAGE_ENDPOINT=endpoint), client_factory=factory)
    ) as client:
        assert client.get("/health").status_code == 200
        assert client.get("/ready").status_code == 503
        assert client.post("/api/chat", json={"question": "Policy?"}).status_code == 503
    factory.assert_not_called()


@pytest.mark.parametrize(
    "code,status",
    [
        ("input_pii_detected", 400),
        ("input_guardrail_unavailable", 503),
    ],
)
def test_input_block_and_outage_stop_before_search_and_model(
    configured, bundle, capsys, code, status
):
    bundle.pii.check.side_effect = BackendError(status, code, "Safe public message.")
    with TestClient(create_app(client_factory=AsyncMock(return_value=bundle))) as client:
        response = client.post("/api/chat", json={"question": "SYNTHETIC_INPUT"})
        assert response.status_code == status
        assert response.json()["error"]["code"] == code
        assert "SYNTHETIC" not in response.text
    bundle.pii.check.assert_awaited_once()
    bundle.search.search.assert_not_awaited()
    bundle.openai.responses.create.assert_not_awaited()
    logs = capsys.readouterr().out
    assert "SYNTHETIC_INPUT" not in logs
    assert "input_pii_guardrail" in logs


@pytest.mark.anyio
async def test_success_checks_question_once_and_never_scans_output(
    configured, bundle, response_factory
):
    observed = []

    async def check(question, *, timeout):
        observed.append("input")
        assert question == "Policy?"
        assert 0 < timeout <= 15

    original_search = bundle.search.search.return_value
    original_response = bundle.openai.responses.create.return_value

    async def search(*args, **kwargs):
        assert observed == ["input", "planner"]
        assert args[0]["search"] == "Focused policy query"
        observed.append("search")
        return original_search

    async def generate(*args, **kwargs):
        assert json.loads(kwargs["input"])["question"] == "Policy?"
        if kwargs["text"]["format"]["name"] == "search_plan":
            assert observed == ["input"]
            observed.append("planner")
            return response_factory(text=json.dumps({"search_query": "Focused policy query"}))
        assert kwargs["text"]["format"]["name"] == "grounded_answer"
        assert observed == ["input", "planner", "search"]
        observed.append("writer")
        return original_response

    bundle.pii.check.side_effect = check
    bundle.search.search.side_effect = search
    bundle.openai.responses.create.side_effect = generate
    service = ChatService(Settings(), AsyncMock(return_value=bundle))
    try:
        assert (await service.chat("Policy?"))[0] == "An answer[0:0†source]"
        assert observed == ["input", "planner", "search", "writer"]
        bundle.pii.check.assert_awaited_once()
        assert bundle.openai.responses.create.await_count == 2
    finally:
        await service.close()


@pytest.mark.anyio
async def test_capacity_is_released_after_input_block(configured, bundle):
    bundle.pii.check.side_effect = [BackendError(400, "input_pii_detected", "Remove it."), None]
    service = ChatService(Settings(RAG_MAX_REQUESTS=1), AsyncMock(return_value=bundle))
    try:
        with pytest.raises(BackendError) as caught:
            await service.chat("Synthetic input")
        assert caught.value.code == "input_pii_detected"
        assert (await service.chat("Policy?"))[0] == "An answer[0:0†source]"
        assert bundle.pii.check.await_count == 2
        bundle.search.search.assert_awaited_once()
    finally:
        await service.close()
