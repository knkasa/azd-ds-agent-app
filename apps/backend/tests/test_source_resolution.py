import json
from time import time
from unittest.mock import AsyncMock, MagicMock, Mock

import pytest
from azure.core.credentials import AccessToken, AccessTokenInfo
from fastapi.testclient import TestClient
from pydantic import ValidationError

from src.main import create_app
from src.schemas import PreviewResolution
from src.settings import Settings
from src.source_resolution import MAX_METADATA_BYTES, SearchDocumentClient, validate_blob_url


def preview_settings():
    return Settings(
        PDF_PREVIEW_ENABLED=True,
        AZURE_SEARCH_ENDPOINT="https://unit-search.search.windows.net",
        AZURE_SEARCH_INDEX_NAME="pdf-rag",
        AZURE_STORAGE_ACCOUNT_NAME="examplestorage",
        AZURE_STORAGE_CONTAINER_NAME="documents",
    )


def record(key="chunk-a", page=3):
    return {
        "chunk_id": key,
        "url": "https://examplestorage.blob.core.windows.net/documents/example.pdf",
        "page_number": page,
    }


@pytest.mark.parametrize(
    "url",
    [
        "http://examplestorage.blob.core.windows.net/documents/example.pdf",
        "https://other.blob.core.windows.net/documents/example.pdf",
        "https://examplestorage.blob.core.windows.net.evil.test/documents/example.pdf",
        "https://examplestorage.blob.core.windows.net/other/example.pdf",
        "https://examplestorage.blob.core.windows.net/documents2/example.pdf",
        "https://examplestorage.blob.core.windows.net:443/documents/example.pdf",
        "https://user:pass@examplestorage.blob.core.windows.net/documents/example.pdf",
        "https://examplestorage.blob.core.windows.net/documents/example.pdf?sig=SECRET",
        "https://examplestorage.blob.core.windows.net/documents/example.pdf#page=3",
        "https://examplestorage.blob.core.windows.net/documents/../example.pdf",
        "https://examplestorage.blob.core.windows.net/documents/%2e%2e/example.pdf",
        "https://examplestorage.blob.core.windows.net/documents/%252e%252e/example.pdf",
        "https://examplestorage.blob.core.windows.net/documents/folder%5cexample.pdf",
        "https://examplestorage.blob.core.windows.net/documents/example.txt",
        "https://examplestorage.blob.core.windows.net/documents/%00example.pdf",
        "https://examplestorage.blob.core.windows.net/documents/%ZZ.pdf",
        "https://examplestorage.blob.core.windows.net/documents/%FF.pdf",
        "https://examplestorage.blob.core.windows.net/documents/\ud800.pdf",
        "https://examplestorage.blob.core.windows.net/documents/example.pdf\n",
        None,
    ],
)
def test_untrusted_blob_locations_are_rejected(url):
    with pytest.raises((ValueError, UnicodeError)):
        validate_blob_url(url, preview_settings())


@pytest.mark.parametrize("name", ["\u65e5\u672c\u8a9e.pdf", "%E6%97%A5%E6%9C%AC%E8%AA%9E.pdf"])
def test_japanese_blob_names_are_decoded_strictly(name):
    assert (
        validate_blob_url(
            f"https://examplestorage.blob.core.windows.net/documents/{name}", preview_settings()
        )
        == "\u65e5\u672c\u8a9e.pdf"
    )


@pytest.mark.parametrize(
    "descriptor",
    [
        {
            "status": "confirmed",
            "document_id": "chunk-a",
            "page_number": True,
            "reason": "verified_reference",
        },
        {"status": "confirmed", "document_id": "chunk-a", "reason": "verified_reference"},
        {
            "status": "ambiguous",
            "document_id": "chunk-a",
            "page_number": 3,
            "reason": "explicit_reference_required",
        },
        {"status": "unavailable", "document_id": "chunk-a", "reason": "lookup_failed"},
        {
            "status": "confirmed",
            "document_id": "../secret",
            "page_number": 3,
            "reason": "verified_reference",
        },
    ],
)
def test_preview_model_rejects_inconsistent_states(descriptor):
    with pytest.raises(ValidationError):
        PreviewResolution(**descriptor)


@pytest.mark.parametrize("mode", ["confirmed", "invalid_config"])
def test_hybrid_chat_preserves_answer_with_preview_metadata(configured, bundle, capsys, mode):
    bundle.search.search.return_value = [{**bundle.search.search.return_value[0], **record()}]
    settings = preview_settings().model_copy(
        update={
            "project_endpoint": configured["AZURE_AI_PROJECT_ENDPOINT"],
            "model_deployment_name": configured["CHAT_MODEL_DEPLOYMENT_NAME"],
        }
    )
    if mode == "invalid_config":
        settings = settings.model_copy(update={"storage_account_name": "invalid/name"})
    with TestClient(
        create_app(
            settings=settings,
            client_factory=AsyncMock(return_value=bundle),
        )
    ) as http:
        result = http.post("/api/chat", json={"question": "Question"})
    assert result.status_code == 200
    assert result.json()["answer"] == "An answer[0:0†source]"
    preview = result.json()["sources"][0]["preview"]
    assert preview["status"] == ("confirmed" if mode == "confirmed" else "unavailable")
    logs = capsys.readouterr().out
    assert "SECRET" not in result.text + logs
    assert "chunk-a" not in logs
    assert "blob.core.windows.net" not in result.text
    bundle.close.assert_called_once()


@pytest.fixture
def search_transport(monkeypatch):
    credential = Mock(spec=["get_token", "close"])
    credential.get_token.return_value = AccessToken("SECRET_TOKEN", int(time()) + 3600)
    session = MagicMock()
    session.__enter__.return_value = session
    response = MagicMock()
    response.status_code = 200
    response.iter_content.return_value = [json.dumps(record()).encode()]
    session.get.return_value.__enter__.return_value = response
    monkeypatch.setattr("src.source_resolution.create_credential", Mock(return_value=credential))
    monkeypatch.setattr("src.source_resolution.requests.Session", Mock(return_value=session))
    return credential, session, response


def test_search_transport_is_exact_key_fixed_endpoint_bounded_and_owned(search_transport):
    credential, session, response = search_transport
    client = SearchDocumentClient(preview_settings())
    assert client.get_document("chunk-a", timeout=3) == record()
    credential.get_token.assert_called_once_with("https://search.azure.com/.default")
    args, kwargs = session.get.call_args
    assert args == ("https://unit-search.search.windows.net/indexes/pdf-rag/docs/chunk-a",)
    assert kwargs["params"] == {"api-version": "2024-07-01", "$select": "chunk_id,url,page_number"}
    assert kwargs["headers"]["Authorization"] == "Bearer SECRET_TOKEN"
    assert kwargs["allow_redirects"] is False
    assert kwargs["stream"] is True
    assert session.trust_env is False
    assert 0 < sum(kwargs["timeout"]) <= 3
    response.__exit__.assert_not_called()
    client.close()
    credential.close.assert_called_once()
    session.__exit__.assert_called_once()


def test_search_reuses_valid_sdk_token_but_still_fetches_each_exact_key(search_transport):
    credential, session, _ = search_transport
    client = SearchDocumentClient(preview_settings())
    try:
        assert client.get_document("chunk-a", timeout=3) == record()
        assert client.get_document("chunk-a", timeout=3) == record()
        credential.get_token.assert_called_once()
        assert session.get.call_count == 2
    finally:
        client.close()


def test_search_sdk_refreshes_token_before_expiry(search_transport):
    credential, session, _ = search_transport
    credential.get_token.side_effect = [
        AccessToken("FIRST_TOKEN", int(time()) + 10),
        AccessToken("NEXT_TOKEN", int(time()) + 3600),
    ]
    client = SearchDocumentClient(preview_settings())
    try:
        client.get_document("chunk-a", timeout=3)
        client.get_document("chunk-a", timeout=3)
        assert credential.get_token.call_count == 2
        assert session.get.call_args.kwargs["headers"]["Authorization"] == "Bearer NEXT_TOKEN"
    finally:
        client.close()


def test_search_sdk_reuses_get_token_info_credentials(search_transport, monkeypatch):
    _, session, _ = search_transport
    credential = Mock(spec=["get_token", "get_token_info", "close"])
    credential.get_token_info.return_value = AccessTokenInfo("SECRET_TOKEN", int(time()) + 3600)
    monkeypatch.setattr("src.source_resolution.create_credential", Mock(return_value=credential))
    client = SearchDocumentClient(preview_settings())
    try:
        assert client.get_document("chunk-a", timeout=3) == record()
        assert client.get_document("chunk-a", timeout=3) == record()
        credential.get_token_info.assert_called_once()
        credential.get_token.assert_not_called()
        assert session.get.call_count == 2
    finally:
        client.close()
    credential.close.assert_called_once()


def test_search_unauthorized_response_discards_cached_token_without_retry(search_transport):
    credential, session, response = search_transport
    client = SearchDocumentClient(preview_settings())
    try:
        response.status_code = 401
        with pytest.raises(RuntimeError):
            client.get_document("chunk-a", timeout=3)
        assert session.get.call_count == 1
        response.status_code = 200
        assert client.get_document("chunk-a", timeout=3) == record()
        assert credential.get_token.call_count == 2
    finally:
        client.close()


@pytest.mark.parametrize("key", ["../secret", "bad'key", "bad/key", "chunk-a\n", "x" * 1025])
def test_search_transport_rejects_invalid_keys_before_token_or_network(search_transport, key):
    credential, session, _ = search_transport
    client = SearchDocumentClient(preview_settings())
    with pytest.raises(ValueError):
        client.get_document(key, timeout=3)
    credential.get_token.assert_not_called()
    session.get.assert_not_called()
    client.close()


@pytest.mark.parametrize("status", [301, 302, 401, 403, 429, 500])
def test_search_transport_rejects_redirects_and_status_without_body(search_transport, status):
    _, session, response = search_transport
    response.status_code = status
    client = SearchDocumentClient(preview_settings())
    with pytest.raises(RuntimeError, match="Document lookup failed"):
        client.get_document("chunk-a", timeout=3)
    response.iter_content.assert_not_called()
    assert session.get.call_count == 1
    client.close()


def test_search_transport_missing_key_is_not_error_body(search_transport):
    _, _, response = search_transport
    response.status_code = 404
    client = SearchDocumentClient(preview_settings())
    assert client.get_document("chunk-a", timeout=3) is None
    response.iter_content.assert_not_called()
    client.close()


@pytest.mark.parametrize(
    "payload",
    [
        b"[]",
        b"not-json",
        b'{"chunk_id":"other"}',
        b'{"chunk_id":"other","chunk_id":"chunk-a"}',
        b"x" * (MAX_METADATA_BYTES + 1),
    ],
    ids=["array", "malformed", "wrong-key", "duplicate-key", "oversize"],
)
def test_search_transport_rejects_invalid_or_oversized_metadata(search_transport, payload):
    _, _, response = search_transport
    response.iter_content.return_value = [payload]
    client = SearchDocumentClient(preview_settings())
    with pytest.raises(ValueError):
        client.get_document("chunk-a", timeout=3)
    client.close()


def test_search_transport_cleans_up_credential_if_session_init_fails(monkeypatch):
    credential = Mock()
    monkeypatch.setattr("src.source_resolution.create_credential", Mock(return_value=credential))
    monkeypatch.setattr("src.source_resolution.requests.Session", Mock(side_effect=RuntimeError))
    with pytest.raises(RuntimeError):
        SearchDocumentClient(preview_settings())
    credential.close.assert_called_once()
