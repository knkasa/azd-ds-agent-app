"""Bounded Search transport and fixed-account PDF location validation."""

import json
import re
from contextlib import ExitStack
from time import monotonic
from urllib.parse import quote, unquote, urlsplit

import httpx2
import requests
from azure.core.pipeline import PipelineContext, PipelineRequest
from azure.core.pipeline.policies import BearerTokenCredentialPolicy
from azure.core.rest import HttpRequest
from azure.identity.aio import get_bearer_token_provider

from .clients import create_credential
from .settings import Settings
from .source_matching import valid_chunk_id

MAX_METADATA_BYTES = 32768
SEARCH_API_VERSION = "2024-07-01"


def validate_blob_url(value: object, settings: Settings) -> str:
    if (
        not isinstance(value, str)
        or len(value) > 8192
        or any(
            character.isspace() or ord(character) < 32 or ord(character) == 127
            for character in value
        )
        or "\\" in value
        or re.search(r"%(?![0-9a-fA-F]{2})", value)
    ):
        raise ValueError("Invalid document location.")
    parsed = urlsplit(value)
    host = f"{settings.storage_account_name}.blob.core.windows.net"
    prefix = f"/{settings.storage_container_name}/"
    if (
        parsed.scheme != "https"
        or parsed.netloc != host
        or parsed.port is not None
        or parsed.username is not None
        or parsed.password is not None
        or parsed.query
        or parsed.fragment
        or not parsed.path.startswith(prefix)
    ):
        raise ValueError("Invalid document location.")
    blob_name = unquote(parsed.path[len(prefix) :], errors="strict")
    blob_name.encode("utf-8", errors="strict")
    if (
        not blob_name.lower().endswith(".pdf")
        or any(segment in {"", ".", ".."} for segment in blob_name.split("/"))
        or any(
            character in "\\%?#" or ord(character) < 32 or ord(character) == 127
            for character in blob_name
        )
    ):
        raise ValueError("Invalid document location.")
    return blob_name


def _unique_fields(pairs):
    result = {}
    for name, value in pairs:
        if name in result:
            raise ValueError("Invalid Search metadata.")
        result[name] = value
    return result


class AsyncSearchClient:
    """Chat-only async transport; PDF metadata keeps its existing bounded client."""

    def __init__(self, settings: Settings, credential):
        settings.require_search()
        self._settings = settings
        self._token = get_bearer_token_provider(credential, "https://search.azure.com/.default")
        self._session = httpx2.AsyncClient(trust_env=False, follow_redirects=False)

    async def search(self, query: dict, *, timeout: float) -> list[dict]:
        endpoint = self._settings.search_endpoint.removesuffix("/")
        url = f"{endpoint}/indexes/{self._settings.search_index_name}/docs/search"
        token = await self._token()
        async with self._session.stream(
            "POST",
            url,
            params={"api-version": SEARCH_API_VERSION},
            json=query,
            headers={"Authorization": f"Bearer {token}", "Accept": "application/json"},
            timeout=httpx2.Timeout(min(30.0, timeout), connect=min(5.0, timeout)),
        ) as response:
            response.raise_for_status()
            payload = bytearray()
            async for chunk in response.aiter_bytes(chunk_size=8192):
                if len(payload) + len(chunk) > 2 * 1024 * 1024:
                    raise ValueError("Search response is too large.")
                payload.extend(chunk)
            result = json.loads(payload, object_pairs_hook=_unique_fields)
            rows = result.get("value") if isinstance(result, dict) else None
            if (
                not isinstance(rows, list)
                or len(rows) > 50
                or any(not isinstance(row, dict) for row in rows)
            ):
                raise ValueError("Invalid Search results.")
            return rows

    async def close(self):
        await self._session.aclose()


class SearchDocumentClient:
    def __init__(self, settings: Settings, *, retrieval: bool = False):
        if retrieval:
            settings.require_search()
        else:
            settings.require_preview()
        self._settings = settings
        with ExitStack() as stack:
            self._credential = create_credential(settings)
            stack.callback(self._credential.close)
            self._auth = BearerTokenCredentialPolicy(
                self._credential, "https://search.azure.com/.default"
            )
            self._session = stack.enter_context(requests.Session())
            self._session.trust_env = False
            self._stack = stack.pop_all()

    def search(self, query: dict) -> list[dict]:
        endpoint = self._settings.search_endpoint.removesuffix("/")
        url = f"{endpoint}/indexes/{self._settings.search_index_name}/docs/search"
        request = PipelineRequest(HttpRequest("POST", url), PipelineContext(None))
        self._auth.on_request(request)
        started = monotonic()
        with self._session.post(
            url,
            params={"api-version": SEARCH_API_VERSION},
            json=query,
            headers={**request.http_request.headers, "Accept": "application/json"},
            timeout=(5, 30),
            allow_redirects=False,
            stream=True,
        ) as response:
            if response.status_code != 200:
                raise RuntimeError("Document search failed.")
            payload = bytearray()
            for chunk in response.iter_content(chunk_size=8192):
                if monotonic() - started > 60:
                    raise TimeoutError("Document search timed out.")
                if len(payload) + len(chunk) > 2 * 1024 * 1024:
                    raise ValueError("Search response is too large.")
                payload.extend(chunk)
            result = json.loads(payload, object_pairs_hook=_unique_fields)
            rows = result.get("value") if isinstance(result, dict) else None
            if (
                not isinstance(rows, list)
                or len(rows) > 50
                or any(not isinstance(row, dict) for row in rows)
            ):
                raise ValueError("Invalid Search results.")
            return rows

    def get_document(self, chunk_id: str, *, timeout: float) -> dict | None:
        if not valid_chunk_id(chunk_id) or timeout <= 0:
            raise ValueError("Invalid document lookup.")
        started = monotonic()
        endpoint = self._settings.search_endpoint.removesuffix("/")
        index = self._settings.search_index_name
        url = f"{endpoint}/indexes/{index}/docs/{quote(chunk_id, safe='')}"
        request = PipelineRequest(HttpRequest("GET", url), PipelineContext(None))
        self._auth.on_request(request)
        remaining = timeout - (monotonic() - started)
        if remaining <= 0:
            raise TimeoutError("Document lookup timed out.")
        with self._session.get(
            url,
            params={"api-version": SEARCH_API_VERSION, "$select": "chunk_id,url,page_number"},
            headers={**request.http_request.headers, "Accept": "application/json"},
            timeout=(min(1.0, remaining / 2), min(2.0, remaining / 2)),
            allow_redirects=False,
            stream=True,
        ) as response:
            if response.status_code == 404:
                return None
            if response.status_code == 401:
                self._auth = BearerTokenCredentialPolicy(
                    self._credential, "https://search.azure.com/.default"
                )
            if response.status_code != 200:
                raise RuntimeError("Document lookup failed.")
            payload = bytearray()
            for chunk in response.iter_content(chunk_size=2048):
                if monotonic() - started > timeout:
                    raise TimeoutError("Document lookup timed out.")
                if len(payload) + len(chunk) > MAX_METADATA_BYTES:
                    raise ValueError("Invalid Search metadata.")
                payload.extend(chunk)
            row = json.loads(payload, object_pairs_hook=_unique_fields)
            if not isinstance(row, dict) or row.get("chunk_id") != chunk_id:
                raise ValueError("Invalid Search metadata.")
            return row

    def close(self) -> None:
        self._stack.close()
