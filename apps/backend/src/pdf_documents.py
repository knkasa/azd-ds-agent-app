"""Fixed-corpus PDF delivery with exact Search lookup and bounded temporary storage."""

import re
from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from dataclasses import dataclass
from tempfile import TemporaryFile
from threading import BoundedSemaphore, Lock
from time import monotonic
from typing import BinaryIO

from azure.core import MatchConditions
from azure.core.exceptions import (
    ClientAuthenticationError,
    HttpResponseError,
    ResourceNotFoundError,
    ServiceRequestError,
    ServiceResponseError,
)
from azure.core.pipeline.policies import RedirectPolicy
from azure.core.pipeline.transport import RequestsTransport
from azure.storage.blob import BlobServiceClient

from .clients import create_credential
from .errors import BackendError
from .logging_config import log_event
from .settings import Settings
from .source_matching import valid_chunk_id
from .source_resolution import SearchDocumentClient, validate_blob_url

CHUNK_BYTES = 65536
BLOB_CHUNK_BYTES = 1024 * 1024


@dataclass(frozen=True)
class BlobMetadata:
    size: int
    etag: str
    content_type: str


class RangeNotSatisfiable(BackendError):
    def __init__(self, size: int):
        super().__init__(416, "invalid_range", "The requested PDF range is not available.")
        self.size = size


def byte_range(value: str | None, size: int) -> tuple[int, int, int]:
    if value is None:
        return 0, size - 1, 200
    if len(value) > 128 or not re.fullmatch(r"bytes=[0-9]{0,20}-[0-9]{0,20}", value):
        raise RangeNotSatisfiable(size)
    first, last = value[6:].split("-")
    if not first and not last:
        raise RangeNotSatisfiable(size)
    if not first:
        suffix = int(last)
        if suffix == 0:
            raise RangeNotSatisfiable(size)
        start, end = max(0, size - suffix), size - 1
    else:
        start = int(first)
        end = min(int(last), size - 1) if last else size - 1
    if start >= size or start > end:
        raise RangeNotSatisfiable(size)
    return start, end, 206


class AzureBlobStore:
    def __init__(self, settings: Settings):
        settings.require_preview()
        self._settings = settings
        with ExitStack() as stack:
            credential = create_credential(settings)
            stack.callback(credential.close)
            transport = RequestsTransport(
                connection_timeout=3, read_timeout=5, use_env_settings=False
            )
            stack.callback(transport.close)
            self._service = BlobServiceClient(
                account_url=f"https://{settings.storage_account_name}.blob.core.windows.net",
                credential=credential,
                transport=transport,
                redirect_policy=RedirectPolicy(permit_redirects=False),
                retry_total=0,
                retry_connect=0,
                retry_read=0,
                retry_status=0,
                max_single_get_size=BLOB_CHUNK_BYTES,
                max_chunk_get_size=BLOB_CHUNK_BYTES,
                logging_enable=False,
            )
            stack.callback(self._service.close)
            self._stack = stack.pop_all()

    def _blob(self, name: str):
        return self._service.get_blob_client(self._settings.storage_container_name, name)

    def metadata(self, name: str, *, timeout: float) -> BlobMetadata:
        properties = self._blob(name).get_blob_properties(
            timeout=max(1, int(timeout)),
            logging_enable=False,
        )
        return BlobMetadata(
            properties.size, properties.etag, properties.content_settings.content_type
        )

    def read(
        self, name: str, offset: int, length: int, etag: str, *, timeout: float
    ) -> Iterator[bytes]:
        chunks = (
            self._blob(name)
            .download_blob(
                offset=offset,
                length=length,
                etag=etag,
                match_condition=MatchConditions.IfNotModified,
                max_concurrency=1,
                timeout=max(1, int(timeout)),
                logging_enable=False,
            )
            .chunks()
        )
        return (
            chunk[position : position + CHUNK_BYTES]
            for chunk in chunks
            for position in range(0, len(chunk), CHUNK_BYTES)
        )

    def close(self) -> None:
        self._stack.close()


@dataclass
class _DocumentClients:
    lookup: SearchDocumentClient | None = None
    store: AzureBlobStore | None = None
    reusable: bool = False

    def close(self) -> None:
        lookup, self.lookup = self.lookup, None
        store, self.store = self.store, None
        with ExitStack() as stack:
            if lookup is not None:
                stack.callback(lookup.close)
            if store is not None:
                stack.callback(store.close)


class PreparedPdf:
    def __init__(
        self,
        status_code: int,
        headers: dict[str, str],
        stack: ExitStack,
        body: BinaryIO | None = None,
    ):
        self.status_code = status_code
        self.headers = headers
        self._body = body
        self._stack = stack
        self._lock = Lock()

    def chunks(self) -> Iterator[bytes]:
        try:
            if self._body is not None:
                while data := self._body.read(CHUNK_BYTES):
                    yield data
        finally:
            self.close()

    def close(self) -> None:
        with self._lock:
            self._stack.close()


class DocumentService:
    def __init__(
        self,
        settings: Settings,
        search_factory: Callable[[Settings], SearchDocumentClient] = SearchDocumentClient,
        blob_factory: Callable[[Settings], AzureBlobStore] = AzureBlobStore,
        clock: Callable[[], float] = monotonic,
    ):
        self._settings = settings
        self._search_factory = search_factory
        self._blob_factory = blob_factory
        self._clock = clock
        self._capacity = BoundedSemaphore(settings.pdf_max_concurrency)
        self._clients_lock = Lock()
        self._idle_clients: list[_DocumentClients] = []
        self._closed = False

    def _borrow_clients(self) -> _DocumentClients:
        with self._clients_lock:
            if self._closed:
                raise BackendError(503, "pdf_unavailable", "PDF preview is unavailable.")
            clients = self._idle_clients.pop() if self._idle_clients else _DocumentClients()
            clients.reusable = False
            return clients

    def _release_clients(self, clients: _DocumentClients) -> None:
        with self._clients_lock:
            if clients.reusable and not self._closed:
                self._idle_clients.append(clients)
                return
        try:
            clients.close()
        except Exception:
            log_event("pdf_client_cleanup_failed")

    def close(self) -> None:
        with self._clients_lock:
            self._closed = True
            idle, self._idle_clients = self._idle_clients, []
        for clients in idle:
            clients.reusable = False
            self._release_clients(clients)

    def prepare(
        self,
        document_id: str,
        *,
        range_header: str | None = None,
        if_range: str | None = None,
        if_none_match: str | None = None,
        if_match: str | None = None,
        head: bool = False,
        cancelled: Callable[[], bool] = lambda: False,
    ) -> PreparedPdf:
        if not self._settings.pdf_preview_enabled:
            raise BackendError(404, "preview_disabled", "PDF preview is not available.")
        if not valid_chunk_id(document_id):
            raise BackendError(400, "invalid_document_id", "The document identifier is invalid.")
        try:
            self._settings.require_preview()
        except ValueError:
            raise BackendError(
                503, "preview_configuration", "PDF preview is not configured."
            ) from None
        if not self._capacity.acquire(blocking=False):
            raise BackendError(503, "pdf_busy", "PDF preview is busy. Try again later.")
        deadline = self._clock() + self._settings.pdf_transfer_timeout_seconds

        def remaining():
            if cancelled():
                raise BackendError(499, "pdf_cancelled", "PDF retrieval was cancelled.")
            seconds = deadline - self._clock()
            if seconds <= 0:
                raise TimeoutError()
            return seconds

        try:
            with ExitStack() as stack:
                stack.callback(self._capacity.release)
                clients = self._borrow_clients()
                stack.callback(self._release_clients, clients)
                if clients.lookup is None:
                    clients.lookup = self._search_factory(self._settings)
                row = clients.lookup.get_document(
                    document_id,
                    timeout=min(remaining(), self._settings.pdf_preview_timeout_seconds),
                )
                if row is None:
                    raise BackendError(
                        404, "document_missing", "The source document is no longer available."
                    )
                if not isinstance(row, Mapping) or row.get("chunk_id") != document_id:
                    raise ValueError()
                name = validate_blob_url(row.get("url"), self._settings)
                remaining()
                if clients.store is None:
                    clients.store = self._blob_factory(self._settings)
                store = clients.store
                metadata = store.metadata(name, timeout=remaining())
                if (
                    type(metadata.size) is not int
                    or metadata.size < 5
                    or not isinstance(metadata.etag, str)
                    or not re.fullmatch(r'"[A-Za-z0-9_-]{1,128}"', metadata.etag)
                ):
                    raise ValueError()
                if metadata.size > self._settings.pdf_max_bytes:
                    raise BackendError(
                        413, "pdf_too_large", "The PDF exceeds the preview size limit."
                    )
                if metadata.content_type not in {"application/pdf", "application/octet-stream"}:
                    raise BackendError(415, "not_pdf", "The source is not a supported PDF.")
                if if_match is not None and (
                    len(if_match) > 1024
                    or not any(
                        value.strip() in {"*", metadata.etag} for value in if_match.split(",")
                    )
                ):
                    raise BackendError(
                        409, "document_changed", "The document changed. Reload the preview."
                    )
                signature = bytearray()
                for chunk in store.read(name, 0, 5, metadata.etag, timeout=remaining()):
                    remaining()
                    if len(signature) + len(chunk) > 5:
                        raise ValueError()
                    signature.extend(chunk)
                if signature != b"%PDF-":
                    raise BackendError(415, "not_pdf", "The source is not a supported PDF.")
                headers = {
                    "ETag": metadata.etag,
                    "Accept-Ranges": "bytes",
                    "Content-Type": "application/pdf",
                    "Content-Disposition": 'inline; filename="document.pdf"',
                    "X-Content-Type-Options": "nosniff",
                    "Cache-Control": "private, no-store",
                    "Referrer-Policy": "no-referrer",
                }
                if (
                    if_none_match
                    and len(if_none_match) <= 1024
                    and any(
                        value.strip().removeprefix("W/") in {"*", metadata.etag}
                        for value in if_none_match.split(",")
                    )
                ):
                    clients.reusable = True
                    return PreparedPdf(304, headers, stack.pop_all())
                selected_range = (
                    None
                    if head or (if_range is not None and if_range != metadata.etag)
                    else range_header
                )
                start, end, status = byte_range(selected_range, metadata.size)
                length = end - start + 1
                headers["Content-Length"] = str(length)
                if status == 206:
                    headers["Content-Range"] = f"bytes {start}-{end}/{metadata.size}"
                if head:
                    clients.reusable = True
                    return PreparedPdf(status, headers, stack.pop_all())
                body = stack.enter_context(TemporaryFile(mode="w+b"))
                count = 0
                for chunk in store.read(name, start, length, metadata.etag, timeout=remaining()):
                    remaining()
                    count += len(chunk)
                    if count > length or len(chunk) > CHUNK_BYTES:
                        raise ValueError()
                    body.write(chunk)
                if count != length:
                    raise ValueError()
                body.seek(0)
                clients.reusable = True
                return PreparedPdf(status, headers, stack.pop_all(), body)
        except BackendError:
            raise
        except ResourceNotFoundError:
            raise BackendError(
                404, "document_missing", "The source document is no longer available."
            ) from None
        except ClientAuthenticationError:
            raise BackendError(
                403, "pdf_access_denied", "Document access is unavailable."
            ) from None
        except HttpResponseError as error:
            if error.status_code in {401, 403}:
                raise BackendError(
                    403, "pdf_access_denied", "Document access is unavailable."
                ) from None
            if error.status_code == 412:
                raise BackendError(
                    409, "document_changed", "The document changed. Reload the preview."
                ) from None
            raise BackendError(
                503, "pdf_upstream", "PDF storage is unavailable. Try again later."
            ) from None
        except (TimeoutError, ServiceRequestError, ServiceResponseError):
            raise BackendError(
                504, "pdf_timeout", "PDF retrieval timed out. Try again later."
            ) from None
        except Exception:
            raise BackendError(502, "pdf_unavailable", "The PDF could not be retrieved.") from None
