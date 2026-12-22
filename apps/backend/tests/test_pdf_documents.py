from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from types import SimpleNamespace
from unittest.mock import MagicMock, Mock

import pytest
from azure.core.exceptions import HttpResponseError, ResourceNotFoundError
from fastapi.testclient import TestClient

from src.errors import BackendError
from src.main import create_app
from src.pdf_documents import (
    AzureBlobStore,
    BlobMetadata,
    DocumentService,
    RangeNotSatisfiable,
    byte_range,
)
from src.settings import Settings

PDF_BYTES = b"%PDF-1.7\nsynthetic PDF bytes\n%%EOF"


def settings(**overrides):
    values = {
        "PDF_PREVIEW_ENABLED": True,
        "AZURE_SEARCH_ENDPOINT": "https://unit-search.search.windows.net",
        "AZURE_SEARCH_INDEX_NAME": "pdf-rag",
        "AZURE_STORAGE_ACCOUNT_NAME": "examplestorage",
        "AZURE_STORAGE_CONTAINER_NAME": "documents",
    }
    return Settings(**(values | overrides))


def service_for(data=PDF_BYTES):
    lookup = Mock()
    lookup.get_document.return_value = {
        "chunk_id": "chunk-a",
        "url": "https://examplestorage.blob.core.windows.net/documents/example.pdf",
    }
    store = Mock()
    store.metadata.return_value = BlobMetadata(len(data), '"version-1"', "application/pdf")
    store.read.side_effect = lambda name, offset, length, etag, **kwargs: iter(
        [data[offset : offset + length]]
    )
    service = DocumentService(
        settings(), search_factory=Mock(return_value=lookup), blob_factory=Mock(return_value=store)
    )
    return service, lookup, store


def test_disabled_document_delivery_never_initializes_clients():
    factory = Mock()
    service = DocumentService(Settings(), search_factory=factory, blob_factory=factory)
    with pytest.raises(BackendError) as error:
        service.prepare("chunk-a")
    assert error.value.status_code == 404
    factory.assert_not_called()


def test_get_pdf_is_verified_and_closed():
    service, lookup, store = service_for()
    prepared = service.prepare("chunk-a")
    assert prepared.status_code == 200
    assert b"".join(prepared.chunks()) == PDF_BYTES
    assert prepared.headers["ETag"] == '"version-1"'
    lookup.get_document.assert_called_once()
    store.close.assert_not_called()
    service.close()
    store.close.assert_called_once()


def test_successful_requests_reuse_clients_but_revalidate_every_document():
    service, lookup, store = service_for()
    try:
        for _ in range(3):
            assert b"".join(service.prepare("chunk-a").chunks()) == PDF_BYTES
        service._search_factory.assert_called_once()
        service._blob_factory.assert_called_once()
        assert lookup.get_document.call_count == 3
        assert store.metadata.call_count == 3
        assert store.read.call_count == 6
        lookup.close.assert_not_called()
        store.close.assert_not_called()
    finally:
        service.close()
    lookup.close.assert_called_once()
    store.close.assert_called_once()


def test_parallel_requests_borrow_distinct_clients_with_bounded_capacity():
    service, first_lookup, first_store = service_for()
    _, second_lookup, second_store = service_for()
    service._search_factory.side_effect = [first_lookup, second_lookup]
    service._blob_factory.side_effect = [first_store, second_store]
    barrier = Barrier(2)

    def lookup(key, **kwargs):
        barrier.wait(timeout=5)
        return {
            "chunk_id": key,
            "url": "https://examplestorage.blob.core.windows.net/documents/example.pdf",
        }

    first_lookup.get_document.side_effect = lookup
    second_lookup.get_document.side_effect = lookup
    with ThreadPoolExecutor(max_workers=2) as executor:
        pending = [executor.submit(service.prepare, "chunk-a") for _ in range(2)]
        prepared = [result.result(timeout=10) for result in pending]
    try:
        assert service._search_factory.call_count == 2
        assert service._blob_factory.call_count == 2
        first_lookup.get_document.assert_called_once()
        second_lookup.get_document.assert_called_once()
        with pytest.raises(BackendError) as failure:
            service.prepare("chunk-a")
        assert failure.value.code == "pdf_busy"
        for response in prepared:
            assert b"".join(response.chunks()) == PDF_BYTES
    finally:
        for response in prepared:
            response.close()
        service.close()
    first_store.close.assert_called_once()
    second_store.close.assert_called_once()
    first_lookup.close.assert_called_once()
    second_lookup.close.assert_called_once()


def test_authentication_failure_discards_clients_and_next_request_recreates_them():
    service, first_lookup, first_store = service_for()
    _, next_lookup, next_store = service_for()
    service._search_factory.side_effect = [first_lookup, next_lookup]
    service._blob_factory.side_effect = [first_store, next_store]
    assert b"".join(service.prepare("chunk-a").chunks()) == PDF_BYTES
    denied = HttpResponseError("SECRET_TOKEN")
    denied.status_code = 403
    first_store.metadata.side_effect = denied
    with pytest.raises(BackendError) as failure:
        service.prepare("chunk-a")
    assert failure.value.status_code == 403
    first_lookup.close.assert_called_once()
    first_store.close.assert_called_once()
    try:
        assert b"".join(service.prepare("chunk-a").chunks()) == PDF_BYTES
        assert service._search_factory.call_count == 2
        assert service._blob_factory.call_count == 2
    finally:
        service.close()
    next_lookup.close.assert_called_once()
    next_store.close.assert_called_once()


def test_shutdown_defers_active_client_cleanup_until_response_closes():
    service, lookup, store = service_for()
    prepared = service.prepare("chunk-a")
    service.close()
    service.close()
    lookup.close.assert_not_called()
    store.close.assert_not_called()
    with pytest.raises(BackendError) as failure:
        service.prepare("chunk-a")
    assert failure.value.status_code == 503
    assert b"".join(prepared.chunks()) == PDF_BYTES
    prepared.close()
    lookup.close.assert_called_once()
    store.close.assert_called_once()
    assert prepared._body.closed
    assert service._capacity.acquire(blocking=False)
    service._capacity.release()


def test_shutdown_closes_all_clients_even_when_one_cleanup_fails(capsys):
    service, lookup, store = service_for()
    assert b"".join(service.prepare("chunk-a").chunks()) == PDF_BYTES
    store.close.side_effect = RuntimeError("SECRET_TOKEN")
    service.close()
    service.close()
    lookup.close.assert_called_once()
    store.close.assert_called_once()
    assert "SECRET" not in capsys.readouterr().out


def test_single_range_uses_selected_bytes_and_etag():
    service, _, _ = service_for()
    prepared = service.prepare("chunk-a", range_header="bytes=5-9")
    assert prepared.status_code == 206
    assert prepared.headers["Content-Range"] == f"bytes 5-9/{len(PDF_BYTES)}"
    assert b"".join(prepared.chunks()) == PDF_BYTES[5:10]


def test_non_pdf_is_rejected_before_returning_bytes():
    service, _, store = service_for(b"<html>not a PDF</html>")
    with pytest.raises(BackendError) as error:
        service.prepare("chunk-a")
    assert error.value.status_code == 415
    store.close.assert_called_once()


@pytest.mark.parametrize(
    "value,start,end",
    [
        (None, 0, 99),
        ("bytes=0-0", 0, 0),
        ("bytes=10-", 10, 99),
        ("bytes=-20", 80, 99),
        ("bytes=-200", 0, 99),
        ("bytes=90-200", 90, 99),
    ],
)
def test_supported_ranges(value, start, end):
    assert byte_range(value, 100) == (start, end, 200 if value is None else 206)


@pytest.mark.parametrize(
    "value",
    [
        "bytes=",
        "bytes=-",
        "bytes=-0",
        "bytes=100-",
        "bytes=10-2",
        "bytes=0-1,5-6",
        "items=0-1",
        "bytes=+1-3",
        "bytes=1-2\n",
        "x" * 129,
    ],
)
def test_invalid_ranges(value):
    with pytest.raises(RangeNotSatisfiable) as error:
        byte_range(value, 100)
    assert error.value.size == 100


@pytest.mark.parametrize(
    "header,status", [('"version-1"', 206), ('"older"', 200), ('W/"version-1"', 200)]
)
def test_if_range_requires_current_strong_etag(header, status):
    service, _, _ = service_for()
    prepared = service.prepare("chunk-a", range_header="bytes=5-9", if_range=header)
    assert prepared.status_code == status
    assert b"".join(prepared.chunks()) == (PDF_BYTES[5:10] if status == 206 else PDF_BYTES)


@pytest.mark.parametrize("etag", ['"version-1"', 'W/"version-1"', "*", '"old", "version-1"'])
def test_conditional_not_modified_still_resolves_and_validates_pdf(etag):
    service, lookup, store = service_for()
    prepared = service.prepare("chunk-a", if_none_match=etag)
    assert prepared.status_code == 304
    assert b"".join(prepared.chunks()) == b""
    lookup.get_document.assert_called_once()
    store.read.assert_called_once()


def test_head_checks_signature_without_full_download():
    service, _, store = service_for()
    prepared = service.prepare("chunk-a", head=True, range_header="bytes=5-9")
    assert prepared.status_code == 200
    assert prepared.headers["Content-Length"] == str(len(PDF_BYTES))
    assert b"".join(prepared.chunks()) == b""
    store.read.assert_called_once()


@pytest.mark.parametrize("etag", ['"old"', 'W/"version-1"', '"other", "old"'])
def test_pinned_document_version_cannot_mix_range_bytes(etag):
    service, _, store = service_for()
    with pytest.raises(BackendError) as failure:
        service.prepare("chunk-a", if_match=etag, range_header="bytes=5-9")
    assert failure.value.status_code == 409
    store.read.assert_not_called()
    store.close.assert_called_once()


def test_current_pinned_version_can_read_range():
    service, _, _ = service_for()
    prepared = service.prepare("chunk-a", if_match='"version-1"', range_header="bytes=5-9")
    assert b"".join(prepared.chunks()) == PDF_BYTES[5:10]


@pytest.mark.parametrize(
    "status,expected", [(401, 403), (403, 403), (412, 409), (429, 503), (500, 503)]
)
def test_blob_errors_are_sanitized_and_resources_released(status, expected):
    service, lookup, store = service_for()
    error = HttpResponseError("SECRET_URL_TOKEN")
    error.status_code = status
    store.metadata.side_effect = error
    with pytest.raises(BackendError) as failure:
        service.prepare("chunk-a")
    assert failure.value.status_code == expected
    assert "SECRET" not in str(failure.value)
    lookup.close.assert_called_once()
    store.close.assert_called_once()


def test_blob_missing_returns_404():
    service, _, store = service_for()
    store.metadata.side_effect = ResourceNotFoundError("SECRET_BLOB")
    with pytest.raises(BackendError) as failure:
        service.prepare("chunk-a")
    assert failure.value.status_code == 404


def test_size_limit_prevents_download():
    service, _, store = service_for()
    store.metadata.return_value = BlobMetadata(100 * 1024 * 1024, '"version-1"', "application/pdf")
    with pytest.raises(BackendError) as failure:
        service.prepare("chunk-a")
    assert failure.value.status_code == 413
    store.read.assert_not_called()


@pytest.mark.parametrize("content_type", ["text/html", "text/plain", None])
def test_mime_type_rejects_non_pdf(content_type):
    service, _, store = service_for()
    store.metadata.return_value = BlobMetadata(len(PDF_BYTES), '"version-1"', content_type)
    with pytest.raises(BackendError) as failure:
        service.prepare("chunk-a")
    assert failure.value.status_code == 415
    store.read.assert_not_called()


def test_unsafe_search_location_does_not_construct_blob_client():
    service, lookup, _ = service_for()
    lookup.get_document.return_value["url"] = "https://evil.test/document.pdf"
    factory = service._blob_factory
    with pytest.raises(BackendError):
        service.prepare("chunk-a")
    factory.assert_not_called()


@pytest.mark.parametrize("row,expected", [(None, 404), ({"chunk_id": "other"}, 502)])
def test_missing_and_mismatched_search_keys_never_reach_blob(row, expected):
    service, lookup, _ = service_for()
    lookup.get_document.return_value = row
    with pytest.raises(BackendError) as failure:
        service.prepare("chunk-a")
    assert failure.value.status_code == expected
    service._blob_factory.assert_not_called()


def test_bad_id_rejected_before_any_client():
    service, _, _ = service_for()
    with pytest.raises(BackendError) as failure:
        service.prepare("../secret")
    assert failure.value.status_code == 400
    service._search_factory.assert_not_called()


def test_concurrency_slot_is_held_until_close_and_released_after_failure():
    service, _, store = service_for()
    first = service.prepare("chunk-a")
    second = service.prepare("chunk-a")
    with pytest.raises(BackendError) as failure:
        service.prepare("chunk-a")
    assert failure.value.code == "pdf_busy"
    first.close()
    second.close()
    store.read.side_effect = RuntimeError("SECRET")
    with pytest.raises(BackendError):
        service.prepare("chunk-a")
    assert service._capacity.acquire(blocking=False)
    service._capacity.release()


def test_truncated_body_is_rejected_before_response():
    service, _, store = service_for()
    store.read.side_effect = [iter([b"%PDF-"]), iter([b"too short"])]
    with pytest.raises(BackendError) as failure:
        service.prepare("chunk-a")
    assert failure.value.status_code == 502


def test_download_budget_expires_and_closes_clients():
    service, lookup, store = service_for()
    service._clock = Mock(side_effect=[0, 31])
    with pytest.raises(BackendError) as failure:
        service.prepare("chunk-a")
    assert failure.value.status_code == 504
    lookup.close.assert_called_once()
    store.read.assert_not_called()


def test_http_get_head_range_and_private_logging(capsys):
    service, lookup, store = service_for()
    app = create_app(settings=settings(), document_factory=Mock(return_value=service))
    with TestClient(app) as client:
        result = client.get("/api/sources/chunk-a/pdf", headers={"Range": "bytes=5-9"})
        assert result.status_code == 206
        assert result.content == PDF_BYTES[5:10]
        assert result.headers["content-type"] == "application/pdf"
        assert result.headers["x-content-type-options"] == "nosniff"
        assert "no-store" in result.headers["cache-control"]
        assert client.head("/api/sources/chunk-a/pdf").content == b""
        invalid = client.get("/api/sources/chunk-a/pdf", headers={"Range": "bytes=999-"})
        assert invalid.status_code == 416
        assert invalid.headers["content-range"] == f"bytes */{len(PDF_BYTES)}"
        assert (
            client.get(
                "/api/sources/chunk-a/pdf", headers={"If-None-Match": '"version-1"'}
            ).status_code
            == 304
        )
    assert lookup.get_document.call_count == 4
    assert store.close.call_count == 2
    logs = capsys.readouterr().out
    assert "chunk-a" not in logs
    assert "example.pdf" not in logs
    assert "request_completed" in logs


def test_cancelled_request_stops_before_lookup_and_releases_slot():
    service, lookup, _ = service_for()
    with pytest.raises(BackendError) as failure:
        service.prepare("chunk-a", cancelled=lambda: True)
    assert failure.value.status_code == 499
    lookup.get_document.assert_not_called()
    lookup.close.assert_called_once()
    assert service._capacity.acquire(blocking=False)
    service._capacity.release()


def test_cancelled_blob_read_closes_clients_before_response():
    service, lookup, store = service_for()
    stopped = False

    def read(*args, **kwargs):
        nonlocal stopped
        stopped = True
        yield b"%PDF-"

    store.read.side_effect = read
    with pytest.raises(BackendError) as failure:
        service.prepare("chunk-a", cancelled=lambda: stopped)
    assert failure.value.status_code == 499
    lookup.close.assert_called_once()
    store.close.assert_called_once()


def test_synthetic_harness_runs_real_matching_and_pdf_delivery():
    import runpy
    from pathlib import Path

    harness = runpy.run_path(str(Path(__file__).with_name("preview_demo.py")))
    with TestClient(harness["create_demo_app"]()) as client:
        answer = client.post("/api/chat", json={"question": "Synthetic preview check"})
        assert answer.status_code == 200
        sources = answer.json()["sources"]
        assert sources[0]["preview"]["page_number"] == 2
        assert sources[1]["preview"]["status"] == "confirmed"
        assert sources[1]["preview"]["page_number"] == 1
        assert sources[2]["preview"]["page_number"] == 99
        document = client.get("/api/sources/demo-page-2/pdf")
        assert document.status_code == 200
        assert document.content.startswith(b"%PDF-")
        assert b"/Count 3" in document.content


def test_blob_sdk_uses_fixed_account_no_redirects_and_conditional_reads(monkeypatch):
    from azure.core import MatchConditions

    credential = Mock()
    sdk = MagicMock()
    factory = Mock(return_value=sdk)
    monkeypatch.setattr("src.pdf_documents.create_credential", Mock(return_value=credential))
    monkeypatch.setattr("src.pdf_documents.BlobServiceClient", factory)
    blob = sdk.get_blob_client.return_value
    blob.get_blob_properties.return_value = SimpleNamespace(
        size=100,
        etag='"version-1"',
        content_settings=SimpleNamespace(content_type="application/pdf"),
    )
    store = AzureBlobStore(settings())
    assert store.metadata("example.pdf", timeout=3) == BlobMetadata(
        100, '"version-1"', "application/pdf"
    )
    store.read("example.pdf", 5, 10, '"version-1"', timeout=3)
    sdk.get_blob_client.assert_called_with("documents", "example.pdf")
    options = factory.call_args.kwargs
    assert options["account_url"] == "https://examplestorage.blob.core.windows.net"
    assert options["redirect_policy"].allow is False
    assert options["retry_total"] == 0
    assert options["logging_enable"] is False
    assert options["max_single_get_size"] == 1024 * 1024
    assert options["max_chunk_get_size"] == 1024 * 1024
    read = blob.download_blob.call_args.kwargs
    assert read["etag"] == '"version-1"'
    assert read["match_condition"] == MatchConditions.IfNotModified
    assert read["offset"] == 5 and read["length"] == 10
    assert read["max_concurrency"] == 1
    store.close()
    sdk.close.assert_called_once()
    credential.close.assert_called_once()


def test_blob_sdk_large_upstream_chunks_remain_bounded_for_staging(monkeypatch):
    sdk = MagicMock()
    monkeypatch.setattr("src.pdf_documents.create_credential", Mock())
    monkeypatch.setattr("src.pdf_documents.BlobServiceClient", Mock(return_value=sdk))
    data = b"%PDF-" + b"x" * (1024 * 1024)
    sdk.get_blob_client.return_value.download_blob.return_value.chunks.return_value = iter(
        [data[: 1024 * 1024], data[1024 * 1024 :]]
    )
    store = AzureBlobStore(settings())
    try:
        chunks = list(store.read("example.pdf", 0, len(data), '"version-1"', timeout=3))
        assert b"".join(chunks) == data
        assert all(0 < len(chunk) <= 65536 for chunk in chunks)
    finally:
        store.close()


def test_blob_sdk_initialization_failure_releases_credential(monkeypatch):
    credential = Mock()
    monkeypatch.setattr("src.pdf_documents.create_credential", Mock(return_value=credential))
    monkeypatch.setattr(
        "src.pdf_documents.BlobServiceClient", Mock(side_effect=RuntimeError("SECRET"))
    )
    with pytest.raises(RuntimeError):
        AzureBlobStore(settings())
    credential.close.assert_called_once()


def test_disconnect_before_first_byte_releases_temp_file_clients_and_capacity():
    import anyio
    from starlette.requests import ClientDisconnect

    from src.main import _PdfStreamingResponse

    service, lookup, store = service_for()
    prepared = service.prepare("chunk-a")
    response = _PdfStreamingResponse(prepared, "test-request")

    async def receive():
        return {"type": "http.disconnect"}

    async def send(message):
        raise OSError("Disconnected")

    with pytest.raises(ClientDisconnect):
        anyio.run(response, {"type": "http", "asgi": {"spec_version": "2.4"}}, receive, send)
    assert prepared._body.closed
    lookup.close.assert_not_called()
    store.close.assert_not_called()
    service.close()
    lookup.close.assert_called_once()
    store.close.assert_called_once()
    assert service._capacity.acquire(blocking=False)
    service._capacity.release()
