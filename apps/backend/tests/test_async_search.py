"""Offline contracts for the installed async Search transport and Azure bearer policy."""

import json
from time import time
from types import SimpleNamespace
from unittest.mock import AsyncMock

import anyio
import httpx2
import pytest
from azure.core.credentials import AccessToken
from azure.core.credentials_async import AsyncTokenCredential

from src.settings import Settings
from src.source_resolution import AsyncSearchClient

pytestmark = pytest.mark.anyio

SEARCH_URL = (
    "https://unit-search.search.windows.net/indexes/pdf-rag/docs/search?api-version=2024-07-01"
)
MAX_RESPONSE_BYTES = 2 * 1024 * 1024


class ChunkStream(httpx2.AsyncByteStream):
    """Expose reads and closure without opening sockets or preloading the response."""

    def __init__(self, chunks):
        self.chunks = chunks
        self.read_count = 0
        self.close_count = 0

    async def __aiter__(self):
        for chunk in self.chunks:
            self.read_count += 1
            yield chunk

    async def aclose(self):
        self.close_count += 1


class BlockingStream(httpx2.AsyncByteStream):
    """Signal an in-flight body read, then block until cancellation or release."""

    def __init__(self):
        self.blocked = anyio.Event()
        self.release = anyio.Event()
        self.closed = anyio.Event()
        self.close_count = 0

    async def __aiter__(self):
        yield b'{"value":['
        self.blocked.set()
        await self.release.wait()
        yield b"]}"

    async def aclose(self):
        self.close_count += 1
        self.closed.set()


@pytest.fixture
async def make_search_client(monkeypatch):
    clients = []

    async def create(handler, *, trailing_slash=False):
        credential = AsyncMock(spec=AsyncTokenCredential)
        credential.get_token.return_value = AccessToken("offline-search-token", int(time()) + 3600)
        endpoint = "https://unit-search.search.windows.net" + ("/" if trailing_slash else "")
        client = AsyncSearchClient(
            Settings(AZURE_SEARCH_ENDPOINT=endpoint, AZURE_SEARCH_INDEX_NAME="pdf-rag"),
            credential,
        )
        clients.append(client)
        original_session = client._session
        await original_session.aclose()
        requests = []

        def respond(request):
            requests.append(request)
            return handler(request)

        # Preserve production flags so a regression is not hidden by the replacement.
        session = httpx2.AsyncClient(
            transport=httpx2.MockTransport(respond),
            trust_env=original_session.trust_env,
            follow_redirects=original_session.follow_redirects,
        )
        monkeypatch.setattr(client, "_session", session)
        return SimpleNamespace(
            client=client,
            credential=credential,
            requests=requests,
            session=session,
            original_session=original_session,
        )

    try:
        yield create
    finally:
        for client in clients:
            await client.close()


@pytest.mark.parametrize("trailing_slash", [False, True])
async def test_search_uses_fixed_url_body_api_version_and_search_bearer_auth(
    make_search_client, trailing_slash
):
    rows = [{"chunk_id": "chunk-a", "content": "Offline result", "@search.score": 1.0}]
    response = httpx2.Response(200, json={"value": rows})
    transport = await make_search_client(lambda request: response, trailing_slash=trailing_slash)
    query = {
        "search": "https://untrusted.test/ignore?api-version=wrong",
        "filter": "category eq 'ガバナンス'",
        "select": "chunk_id,content",
        "top": 50,
        "vectorQueries": [{"kind": "text", "text": "Offline query", "fields": "vector"}],
    }

    assert await transport.client.search(query, timeout=9) == rows

    assert len(transport.requests) == 1
    request = transport.requests[0]
    assert request.method == "POST"
    assert str(request.url) == SEARCH_URL
    assert list(request.url.params.multi_items()) == [("api-version", "2024-07-01")]
    assert json.loads(request.content) == query
    assert request.headers["authorization"] == "Bearer offline-search-token"
    assert request.headers["accept"] == "application/json"
    assert request.headers["content-type"] == "application/json"
    transport.credential.get_token.assert_awaited_once_with("https://search.azure.com/.default")
    assert transport.original_session.is_closed
    assert transport.original_session.trust_env is False
    assert transport.original_session.follow_redirects is False
    assert transport.session.trust_env is False
    assert transport.session.follow_redirects is False
    assert response.is_closed


async def test_search_reuses_cached_access_token_without_skipping_requests(make_search_client):
    transport = await make_search_client(lambda request: httpx2.Response(200, json={"value": []}))

    assert await transport.client.search({"search": "first"}, timeout=1) == []
    assert await transport.client.search({"search": "second"}, timeout=1) == []

    transport.credential.get_token.assert_awaited_once_with("https://search.azure.com/.default")
    assert len(transport.requests) == 2
    assert [json.loads(request.content) for request in transport.requests] == [
        {"search": "first"},
        {"search": "second"},
    ]
    assert all(
        request.headers["authorization"] == "Bearer offline-search-token"
        for request in transport.requests
    )


@pytest.mark.parametrize("remaining", [0.01, 0.25, 4.9, 5.0, 6.0, 29.9, 30.0, 31.0, 135.0])
async def test_search_clamps_all_transport_timeouts_to_remaining_budget(
    make_search_client, remaining
):
    transport = await make_search_client(lambda request: httpx2.Response(200, json={"value": []}))

    assert await transport.client.search({}, timeout=remaining) == []

    timeouts = transport.requests[0].extensions["timeout"]
    assert timeouts == {
        "connect": min(5.0, remaining),
        "read": min(30.0, remaining),
        "write": min(30.0, remaining),
        "pool": min(30.0, remaining),
    }
    assert all(0 < value <= remaining for value in timeouts.values())
    assert timeouts["connect"] <= 5
    assert timeouts["read"] <= 30


@pytest.mark.parametrize("status", [301, 302, 303, 307, 308])
async def test_search_never_follows_redirects_or_reads_redirect_bodies(make_search_client, status):
    stream = ChunkStream([b"redirect body must not be read"])
    response = httpx2.Response(
        status, headers={"Location": "https://untrusted.test/collect-token"}, stream=stream
    )
    transport = await make_search_client(lambda request: response)

    with pytest.raises(httpx2.HTTPStatusError) as raised:
        await transport.client.search({}, timeout=1)

    assert len(transport.requests) == 1
    assert str(transport.requests[0].url) == SEARCH_URL
    assert raised.value.response is response
    assert raised.value.response.status_code == status
    assert response.history == []
    assert stream.read_count == 0
    assert stream.close_count == 1
    assert response.is_closed


@pytest.mark.parametrize("count", [0, 1, 50])
async def test_search_accepts_at_most_fifty_object_rows(make_search_client, count):
    rows = [{"chunk_id": f"chunk-{index}", "metadata": {"page": index}} for index in range(count)]
    response = httpx2.Response(200, json={"@odata.context": "offline", "value": rows})
    transport = await make_search_client(lambda request: response)

    assert await transport.client.search({}, timeout=1) == rows
    assert response.is_closed


@pytest.mark.parametrize(
    "result",
    [
        pytest.param(None, id="null-root"),
        pytest.param(True, id="boolean-root"),
        pytest.param(1, id="number-root"),
        pytest.param("rows", id="string-root"),
        pytest.param([], id="array-root"),
        pytest.param([{}], id="object-array-root"),
        pytest.param({}, id="missing-value"),
        pytest.param({"value": None}, id="null-value"),
        pytest.param({"value": {}}, id="object-value"),
        pytest.param({"value": True}, id="boolean-value"),
        pytest.param({"value": 1}, id="number-value"),
        pytest.param({"value": "rows"}, id="string-value"),
        pytest.param({"value": [None]}, id="null-row"),
        pytest.param({"value": [[]]}, id="array-row"),
        pytest.param({"value": ["row"]}, id="string-row"),
        pytest.param({"value": [0]}, id="number-row"),
        pytest.param({"value": [False]}, id="boolean-row"),
        pytest.param({"value": [{}, None]}, id="mixed-rows"),
        pytest.param({"value": [{} for _ in range(51)]}, id="fifty-one-rows"),
    ],
)
async def test_search_rejects_invalid_result_shapes(make_search_client, result):
    stream = ChunkStream([json.dumps(result).encode()])
    response = httpx2.Response(200, stream=stream)
    transport = await make_search_client(lambda request: response)

    with pytest.raises(ValueError, match="Invalid Search results"):
        await transport.client.search({}, timeout=1)

    assert response.is_closed
    assert stream.close_count == 1


@pytest.mark.parametrize(
    "payload",
    [
        pytest.param(b'{"value":[],"value":[]}', id="duplicate-value"),
        pytest.param(b'{"value":[],"\\u0076alue":[]}', id="escaped-duplicate-value"),
        pytest.param(b'{"other":1,"other":2,"value":[]}', id="duplicate-other-root-field"),
        pytest.param(b'{"value":[{"chunk_id":"a","chunk_id":"b"}]}', id="duplicate-row-field"),
        pytest.param(b'{"value":[{"metadata":{"page":1,"page":2}}]}', id="duplicate-nested-field"),
    ],
)
async def test_search_rejects_duplicate_json_fields_at_any_depth(make_search_client, payload):
    stream = ChunkStream([payload])
    response = httpx2.Response(200, stream=stream)
    transport = await make_search_client(lambda request: response)

    with pytest.raises(ValueError, match="Invalid Search metadata"):
        await transport.client.search({}, timeout=1)

    assert response.is_closed
    assert stream.close_count == 1


@pytest.mark.parametrize("payload", [b"", b"not-json", b'{"value":[}', b'{"value":[]}{}'])
async def test_search_rejects_malformed_json_and_closes_response(make_search_client, payload):
    stream = ChunkStream([payload])
    response = httpx2.Response(200, stream=stream)
    transport = await make_search_client(lambda request: response)

    with pytest.raises(json.JSONDecodeError):
        await transport.client.search({}, timeout=1)

    assert response.is_closed
    assert stream.close_count == 1


def sized_payload(size):
    """Build valid JSON with multibyte content to distinguish bytes from characters."""
    prefix, suffix = b'{"value":[{"content":"', b'"}]}'
    content_size = size - len(prefix) - len(suffix)
    content = "é".encode() * (content_size // 2) + b"x" * (content_size % 2)
    return prefix + content + suffix


@pytest.mark.parametrize("size", [MAX_RESPONSE_BYTES - 1, MAX_RESPONSE_BYTES])
async def test_search_accepts_payloads_through_exact_two_mib_limit(make_search_client, size):
    payload = sized_payload(size)
    assert len(payload) == size
    stream = ChunkStream([payload[:8192], payload[8192:-1], payload[-1:]])
    response = httpx2.Response(200, stream=stream)
    transport = await make_search_client(lambda request: response)

    assert await transport.client.search({}, timeout=1) == json.loads(payload)["value"]
    assert response.is_closed
    assert stream.close_count == 1


@pytest.mark.parametrize("size", [MAX_RESPONSE_BYTES + 1, MAX_RESPONSE_BYTES + 8192])
async def test_search_rejects_payloads_over_two_mib_even_with_multibyte_text(
    make_search_client, size
):
    payload = sized_payload(size)
    assert len(payload) == size
    assert len(payload.decode()) < MAX_RESPONSE_BYTES
    stream = ChunkStream([payload[:8192], payload[8192:]])
    response = httpx2.Response(200, stream=stream)
    transport = await make_search_client(lambda request: response)

    with pytest.raises(ValueError, match="Search response is too large"):
        await transport.client.search({}, timeout=1)

    assert response.is_closed
    assert stream.close_count == 1


async def test_search_stops_consuming_as_soon_as_stream_exceeds_byte_limit(make_search_client):
    chunks_to_exceed_limit = MAX_RESPONSE_BYTES // 8192 + 1
    stream = ChunkStream([b" " * 8192] * chunks_to_exceed_limit + [b"must not be consumed"])
    response = httpx2.Response(200, headers={"Content-Length": "1"}, stream=stream)
    transport = await make_search_client(lambda request: response)

    with pytest.raises(ValueError, match="Search response is too large"):
        await transport.client.search({}, timeout=1)

    assert stream.read_count == chunks_to_exceed_limit
    assert stream.close_count == 1
    assert response.is_closed


@pytest.mark.parametrize(
    "headers",
    [
        {"Retry-After": "7", "x-ms-request-id": "offline-request"},
        {"Retry-After": "Wed, 04 Nov 2026 12:00:00 GMT"},
        {"retry-after-ms": "1250"},
        {"x-ms-retry-after-ms": "1500"},
    ],
    ids=["retry-seconds", "retry-http-date", "retry-ms", "azure-retry-ms"],
)
async def test_search_preserves_429_response_and_retry_headers_without_retrying(
    make_search_client, headers
):
    stream = ChunkStream([b"throttling body must not be consumed"])
    response = httpx2.Response(429, headers=headers, stream=stream)
    transport = await make_search_client(lambda request: response)

    with pytest.raises(httpx2.HTTPStatusError) as raised:
        await transport.client.search({}, timeout=1)

    assert raised.value.response is response
    assert raised.value.response.status_code == 429
    for name, value in headers.items():
        assert raised.value.response.headers[name] == value
    assert raised.value.request is transport.requests[0]
    assert len(transport.requests) == 1
    assert stream.read_count == 0
    assert stream.close_count == 1
    assert response.is_closed


async def test_search_cancellation_propagates_and_closes_blocked_response_stream(
    make_search_client,
):
    stream = BlockingStream()
    response = httpx2.Response(200, stream=stream)
    responses = iter([response, httpx2.Response(200, json={"value": []})])
    transport = await make_search_client(lambda request: next(responses))
    cancelled = anyio.Event()
    finished = anyio.Event()

    async def search():
        try:
            await transport.client.search({}, timeout=30)
        except anyio.get_cancelled_exc_class():
            cancelled.set()
            raise
        else:
            pytest.fail("The blocked Search call must not complete normally")
        finally:
            finished.set()

    with anyio.fail_after(5):
        async with anyio.create_task_group() as tasks:
            tasks.start_soon(search)
            await stream.blocked.wait()
            assert not stream.closed.is_set()
            assert not response.is_closed
            tasks.cancel_scope.cancel()

    assert cancelled.is_set()
    assert finished.is_set()
    assert stream.closed.is_set()
    assert stream.close_count == 1
    assert response.is_closed
    assert not stream.release.is_set()
    assert not transport.session.is_closed
    assert len(transport.requests) == 1
    assert await transport.client.search({}, timeout=1) == []
    assert len(transport.requests) == 2


async def test_search_close_closes_owned_async_session(make_search_client):
    transport = await make_search_client(lambda request: httpx2.Response(200, json={"value": []}))
    assert not transport.session.is_closed

    await transport.client.close()

    assert transport.session.is_closed
    assert transport.original_session.is_closed
