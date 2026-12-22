"""Offline retry contracts using real SDK exceptions and a service-local clock.

Only the service's AnyIO reference is replaced: the scheduler, checkpoints and
real cancellation scopes stay intact. Backoff advances virtual time, never sleeps.
The installed SDK's zero-retry configuration is covered by test_settings_clients.
"""

import json
from contextlib import contextmanager
from datetime import UTC, datetime, timedelta
from email.utils import format_datetime
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock, call

import anyio
import httpx2
import pytest
from azure.core.exceptions import (
    ClientAuthenticationError,
    ServiceRequestError,
    ServiceResponseError,
)
from openai import APIConnectionError, APIResponseValidationError, APIStatusError, APITimeoutError

from src import service as service_module
from src.errors import BackendError
from src.service import ChatService, _Progress
from src.settings import UPSTREAM_TIMEOUT_SECONDS, Settings

pytestmark = pytest.mark.anyio

_STAGES = ("planner", "search", "model")
_STAGE_NAMES = {
    "planner": "query_planning",
    "search": "search",
    "model": "grounded_generation",
}
_MODEL_SCHEMAS = {"planner": "search_plan", "model": "grounded_answer"}
_HEADER_NAMES = (
    "retry-after",
    "Retry-After",
    "ReTrY-AfTeR",
    "retry-after-ms",
    "Retry-After-Ms",
    "RETRY-AFTER-MS",
    "x-ms-retry-after-ms",
    "X-Ms-Retry-After-Ms",
    "X-MS-RETRY-AFTER-MS",
)
_NOW = datetime(2026, 11, 4, 12, 0, tzinfo=UTC)
_PUBLIC_HTTP_ERRORS = {
    400: (502, "upstream_failure"),
    401: (503, "service_unavailable"),
    403: (503, "service_unavailable"),
    404: (502, "upstream_failure"),
    408: (504, "upstream_timeout"),
    429: (503, "upstream_throttled"),
    500: (502, "upstream_failure"),
    502: (502, "upstream_failure"),
    503: (503, "service_unavailable"),
    504: (504, "upstream_timeout"),
}


def _request():
    return httpx2.Request("POST", "https://offline.test/upstream")


def _http_error(stage, status=429, headers=None):
    request = _request()
    response = httpx2.Response(status, request=request, headers=headers)
    if stage != "search":
        return APIStatusError("PRIVATE_UPSTREAM_BODY", response=response, body={})
    return httpx2.HTTPStatusError("PRIVATE_UPSTREAM_BODY", request=request, response=response)


def _operation(bundle, stage):
    """Inject faults into one schema only; leave the fixture's other response intact."""
    if stage == "search":
        return bundle.search.search
    create = bundle.openai.responses.create
    respond = AsyncMock(side_effect=create.side_effect, return_value=create.return_value)
    operation = AsyncMock(side_effect=respond)

    async def routed_response(**request):
        name = request["text"]["format"]["name"]
        assert name in _MODEL_SCHEMAS.values()
        if name == _MODEL_SCHEMAS[stage]:
            return await operation(**request)
        return await respond(**request)

    create.side_effect = routed_response
    return operation


def _stage_calls(bundle, stage):
    if stage == "search":
        return bundle.search.search.await_args_list
    return [
        args
        for args in bundle.openai.responses.create.await_args_list
        if args.kwargs["text"]["format"]["name"] == _MODEL_SCHEMAS[stage]
    ]


def _assert_failed_attempts(bundle, stage, attempts):
    planner, search, model = {
        "planner": (attempts, 0, 0),
        "search": (1, attempts, 0),
        "model": (1, 1, attempts),
    }[stage]
    assert bundle.search.search.await_count == search
    assert bundle.openai.responses.create.await_count == planner + model
    assert [
        args.kwargs["text"]["format"]["name"]
        for args in bundle.openai.responses.create.await_args_list
    ] == ["search_plan"] * planner + ["grounded_answer"] * model
    bundle.close.assert_not_awaited()


def _slots(service, stage):
    return service._search_capacity if stage == "search" else service._llm_capacity


def _assert_idle(service):
    assert service._capacity.value == service._settings.rag_max_requests
    assert service._search_capacity.value == service._settings.rag_search_concurrency
    assert service._llm_capacity.value == service._settings.rag_llm_concurrency
    for slots in (service._capacity, service._search_capacity, service._llm_capacity):
        assert slots.statistics().tasks_waiting == 0


class _AnyioProxy:
    """Delegate lazy AnyIO exports without ever mutating the shared module."""

    def __init__(self, original, **overrides):
        self._original = original
        self.__dict__.update(overrides)

    def __getattr__(self, name):
        return getattr(self._original, name)


class _RetryClock:
    def __init__(self):
        self.now = 1000.0
        self.scopes = []
        self.on_sleep = None
        self.sleep = AsyncMock(side_effect=self._sleep)
        self.uniform = Mock(side_effect=lambda low, high: low)

    async def _sleep(self, seconds):
        assert seconds >= 0
        self.now += seconds
        if self.on_sleep is not None:
            await self.on_sleep(seconds)
        await anyio.lowlevel.checkpoint()

    @contextmanager
    def fail_after(self, seconds):
        # Retain real cancellation as a watchdog; only the service's time moves.
        with anyio.fail_after(seconds) as scope:
            self.scopes.append(scope)
            self.now = scope.deadline - seconds
            yield scope


@pytest.fixture
def retry_clock(monkeypatch):
    clock = _RetryClock()
    monkeypatch.setattr(
        service_module,
        "anyio",
        _AnyioProxy(
            anyio,
            sleep=clock.sleep,
            current_time=lambda: clock.now,
            fail_after=clock.fail_after,
        ),
    )
    monkeypatch.setattr(service_module.random, "uniform", clock.uniform)
    return clock


@pytest.fixture
async def make_service(configured, bundle):
    services = []

    def make(**overrides):
        settings = Settings(
            **{
                "RAG_MAX_REQUESTS": 1,
                "RAG_SEARCH_CONCURRENCY": 1,
                "RAG_LLM_CONCURRENCY": 1,
                "RAG_MAX_RETRIES": 3,
                **overrides,
            }
        )
        service = ChatService(settings, AsyncMock(return_value=bundle))
        services.append(service)
        return service

    yield make
    with anyio.fail_after(5):
        for service in services:
            await service.close()


@pytest.mark.parametrize("stage", _STAGES)
@pytest.mark.parametrize("header", _HEADER_NAMES)
@pytest.mark.parametrize("seconds", [0, 1.25, 30])
async def test_retry_delay_seconds_and_milliseconds_are_case_insensitive(
    monkeypatch, stage, header, seconds
):
    value = seconds * (1000 if header.lower().endswith("-ms") else 1)
    error = _http_error(stage, headers={header: str(value)})
    uniform = Mock(return_value=0.075)
    monkeypatch.setattr(service_module.random, "uniform", uniform)

    assert service_module._retry_delay(error, 3) == pytest.approx(seconds + 0.075)
    uniform.assert_called_once_with(0, 0.1)


@pytest.mark.parametrize("stage", _STAGES)
@pytest.mark.parametrize("header", ["retry-after", "Retry-After", "RETRY-AFTER"])
async def test_retry_delay_http_date_uses_current_utc_time(monkeypatch, stage, header):
    monkeypatch.setattr(service_module, "datetime", SimpleNamespace(now=lambda tz: _NOW))
    uniform = Mock(return_value=0.05)
    monkeypatch.setattr(service_module.random, "uniform", uniform)
    value = format_datetime(_NOW + timedelta(seconds=12), usegmt=True)

    assert service_module._retry_delay(_http_error(stage, headers={header: value}), 0) == 12.05
    uniform.assert_called_once_with(0, 0.1)


@pytest.mark.parametrize("stage", _STAGES)
@pytest.mark.parametrize("header", ["Retry-After", "retry-after-ms", "X-MS-RETRY-AFTER-MS"])
@pytest.mark.parametrize(
    "value",
    [
        "",
        "invalid",
        "NaN",
        "inf",
        "-inf",
        "1e309",
        "-1",
        format_datetime(_NOW - timedelta(seconds=1), usegmt=True),
        "Wed, 04 Nov 2026 12:00:12",  # No timezone: cannot compare with aware UTC.
    ],
)
async def test_retry_delay_invalid_nonfinite_negative_or_past_header_uses_jitter(
    monkeypatch, stage, header, value
):
    monkeypatch.setattr(service_module, "datetime", SimpleNamespace(now=lambda tz: _NOW))
    uniform = Mock(return_value=0.375)
    monkeypatch.setattr(service_module.random, "uniform", uniform)

    assert service_module._retry_delay(_http_error(stage, headers={header: value}), 2) == 0.375
    uniform.assert_called_once_with(0.25, 2.0)


@pytest.mark.parametrize("attempt,upper", [(0, 0.5), (1, 1), (2, 2), (3, 4), (4, 4), (10, 4)])
@pytest.mark.parametrize("edge", ["lower", "upper"])
@pytest.mark.parametrize("error_kind", ["no-response", "empty-headers"])
async def test_retry_delay_exponential_jitter_is_capped(
    monkeypatch, attempt, upper, edge, error_kind
):
    expected = 0.25 if edge == "lower" else upper
    uniform = Mock(return_value=expected)
    monkeypatch.setattr(service_module.random, "uniform", uniform)
    error = ValueError("offline") if error_kind == "no-response" else _http_error("search")

    assert service_module._retry_delay(error, attempt) == expected
    uniform.assert_called_once_with(0.25, upper)


@pytest.mark.parametrize("stage", _STAGES)
@pytest.mark.parametrize(
    "headers,expected",
    [
        ({"Retry-After-Ms": "1250", "X-MS-RETRY-AFTER-MS": "2500", "Retry-After": "3"}, 1.25),
        ({"retry-after-ms": "invalid", "X-MS-RETRY-AFTER-MS": "2500", "Retry-After": "3"}, 2.5),
        ({"retry-after-ms": "NaN", "x-ms-retry-after-ms": "-1", "Retry-After": "3"}, 3),
        ({"retry-after-ms": "0", "x-ms-retry-after-ms": "2500", "Retry-After": "3"}, 0),
    ],
)
async def test_retry_delay_prefers_first_valid_header(monkeypatch, stage, headers, expected):
    uniform = Mock(return_value=0.05)
    monkeypatch.setattr(service_module.random, "uniform", uniform)

    assert service_module._retry_delay(_http_error(stage, headers=headers), 0) == expected + 0.05
    uniform.assert_called_once_with(0, 0.1)


@pytest.mark.parametrize("stage", _STAGES)
@pytest.mark.parametrize("status", [408, 429, 500, 502, 503, 504])
@pytest.mark.parametrize("max_retries", [0, 1, 2, 3])
async def test_transient_http_errors_make_exactly_max_retries_plus_one_attempts(
    make_service, bundle, retry_clock, stage, status, max_retries
):
    service = make_service(RAG_MAX_RETRIES=max_retries)
    error = _http_error(stage, status)
    operation = _operation(bundle, stage)
    operation.side_effect = error
    assert service_module._transient(error)

    with pytest.raises(BackendError) as raised:
        await service.chat("offline question", request_id="retry-contract")

    assert (raised.value.status_code, raised.value.code) == _PUBLIC_HTTP_ERRORS[status]
    assert "PRIVATE_UPSTREAM_BODY" not in str(raised.value)
    assert operation.await_count == max_retries + 1
    assert retry_clock.sleep.await_args_list == [call(0.25)] * max_retries
    assert retry_clock.uniform.call_args_list == [
        call(0.25, min(4.0, 0.5 * 2**attempt)) for attempt in range(max_retries)
    ]
    _assert_failed_attempts(bundle, stage, max_retries + 1)
    _assert_idle(service)


@pytest.mark.parametrize(
    "stage,error_type,expected",
    [
        ("planner", APIConnectionError, (503, "service_unavailable")),
        ("planner", APITimeoutError, (504, "upstream_timeout")),
        ("model", APIConnectionError, (503, "service_unavailable")),
        ("model", APITimeoutError, (504, "upstream_timeout")),
        ("search", httpx2.RequestError, (503, "service_unavailable")),
        ("search", httpx2.ConnectError, (503, "service_unavailable")),
        ("search", httpx2.RemoteProtocolError, (503, "service_unavailable")),
        ("search", httpx2.ConnectTimeout, (504, "upstream_timeout")),
        ("search", httpx2.ReadTimeout, (504, "upstream_timeout")),
        ("search", httpx2.WriteTimeout, (504, "upstream_timeout")),
        ("search", httpx2.PoolTimeout, (504, "upstream_timeout")),
        ("search", ServiceRequestError, (503, "service_unavailable")),
        ("search", ServiceResponseError, (503, "service_unavailable")),
    ],
)
async def test_connection_and_sdk_timeout_errors_are_retried(
    make_service, bundle, retry_clock, stage, error_type, expected
):
    if issubclass(error_type, APIConnectionError):
        error = error_type(request=_request())
    elif issubclass(error_type, httpx2.RequestError):
        error = error_type("offline", request=_request())
    else:
        error = error_type("offline")
    assert service_module._transient(error)
    service = make_service(RAG_MAX_RETRIES=2)
    operation = _operation(bundle, stage)
    operation.side_effect = error

    with pytest.raises(BackendError) as raised:
        await service.chat("offline question")

    assert (raised.value.status_code, raised.value.code) == expected
    assert operation.await_count == 3
    assert retry_clock.sleep.await_args_list == [call(0.25), call(0.25)]
    _assert_failed_attempts(bundle, stage, 3)
    _assert_idle(service)


@pytest.mark.parametrize("stage", _STAGES)
@pytest.mark.parametrize("status", [400, 401, 403, 404])
async def test_permanent_http_errors_never_retry(make_service, bundle, retry_clock, stage, status):
    service = make_service()
    error = _http_error(stage, status)
    operation = _operation(bundle, stage)
    operation.side_effect = error
    assert not service_module._transient(error)

    with pytest.raises(BackendError) as raised:
        await service.chat("offline question")

    assert (raised.value.status_code, raised.value.code) == _PUBLIC_HTTP_ERRORS[status]
    operation.assert_awaited_once()
    retry_clock.uniform.assert_not_called()
    retry_clock.sleep.assert_not_awaited()
    _assert_failed_attempts(bundle, stage, 1)
    _assert_idle(service)


@pytest.mark.parametrize("stage", _STAGES)
@pytest.mark.parametrize(
    "kind,expected",
    [
        ("value", (502, "upstream_failure")),
        ("type", (502, "upstream_failure")),
        ("json", (502, "upstream_failure")),
        ("sdk-validation", (502, "upstream_failure")),
        ("authentication", (503, "service_unavailable")),
        ("builtin-timeout", (504, "upstream_timeout")),
        ("admission", (429, "server_busy")),
        ("translated-upstream", (503, "upstream_throttled")),
        ("deadline", (504, "request_timeout")),
    ],
)
async def test_payload_errors_and_public_errors_are_not_transient(
    make_service, bundle, retry_clock, stage, kind, expected
):
    errors = {
        "value": ValueError("invalid payload"),
        "type": TypeError("invalid payload"),
        "json": json.JSONDecodeError("invalid payload", "{", 0),
        "sdk-validation": APIResponseValidationError(
            response=httpx2.Response(200, request=_request()), body={}
        ),
        "authentication": ClientAuthenticationError("offline authentication failure"),
        # A local/deadline TimeoutError is not a retryable SDK transport timeout.
        "builtin-timeout": TimeoutError("offline"),
        "admission": BackendError(429, "server_busy", "busy"),
        "translated-upstream": BackendError(503, "upstream_throttled", "busy"),
        "deadline": BackendError(504, "request_timeout", "expired"),
    }
    error = errors[kind]
    assert not service_module._transient(error)
    service = make_service()
    operation = _operation(bundle, stage)
    operation.side_effect = error

    with pytest.raises(BackendError) as raised:
        await service.chat("offline question")

    assert (raised.value.status_code, raised.value.code) == expected
    if isinstance(error, BackendError):
        assert raised.value is error
    operation.assert_awaited_once()
    retry_clock.uniform.assert_not_called()
    retry_clock.sleep.assert_not_awaited()
    _assert_failed_attempts(bundle, stage, 1)
    _assert_idle(service)


@pytest.mark.parametrize(
    "payload",
    ["not-json", "{}", '{"sections":{}}', '{"sections":[{"text":"answer","source_ids":[999]}]}'],
)
async def test_malformed_model_payload_is_not_replayed(
    make_service, bundle, response_factory, retry_clock, payload
):
    service = make_service()
    bundle.openai.responses.create.return_value = response_factory(text=payload)

    with pytest.raises(BackendError) as raised:
        await service.chat("offline question")

    assert (raised.value.status_code, raised.value.code) == (502, "upstream_failure")
    bundle.search.search.assert_awaited_once()
    _assert_failed_attempts(bundle, "model", 1)
    retry_clock.uniform.assert_not_called()
    retry_clock.sleep.assert_not_awaited()
    _assert_idle(service)


@pytest.mark.parametrize("stage", _STAGES)
@pytest.mark.parametrize("max_retries", [0, 1, 2, 3])
async def test_run_stage_passes_smaller_remaining_timeout_on_every_retry(
    make_service, retry_clock, monkeypatch, stage, max_retries
):
    service = make_service(RAG_MAX_RETRIES=max_retries)
    error = _http_error(stage, 503)
    result = object()
    timeouts = []
    progress = _Progress()
    capacity = _slots(service, stage)
    stage_name = _STAGE_NAMES[stage]
    deadline = retry_clock.now + 10
    delay = Mock(wraps=service_module._retry_delay)
    monkeypatch.setattr(service_module, "_retry_delay", delay)

    async def perform(timeout):
        assert capacity.value == 0
        assert progress.stage == stage_name
        timeouts.append(timeout)
        retry_clock.now += 0.5  # Account for work as well as retry backoff.
        if len(timeouts) <= max_retries:
            raise error
        return result

    operation = AsyncMock(side_effect=perform)
    assert (
        await service._run_stage(
            operation, capacity, stage_name, progress, deadline, "remaining-budget"
        )
        is result
    )

    assert timeouts == pytest.approx([10 - 0.75 * index for index in range(max_retries + 1)])
    assert all(later < earlier for earlier, later in zip(timeouts, timeouts[1:], strict=False))
    assert operation.await_count == max_retries + 1
    assert delay.call_args_list == [call(error, attempt) for attempt in range(max_retries)]
    assert retry_clock.sleep.await_args_list == [call(0.25)] * max_retries
    assert progress.stage == stage_name
    _assert_idle(service)


@pytest.mark.parametrize("stage", _STAGES)
async def test_run_stage_caps_each_upstream_timeout(make_service, retry_clock, stage):
    service = make_service()
    operation = AsyncMock(return_value="done")

    assert (
        await service._run_stage(
            operation,
            _slots(service, stage),
            _STAGE_NAMES[stage],
            _Progress(),
            retry_clock.now + 135,
            "cap",
        )
        == "done"
    )

    operation.assert_awaited_once_with(UPSTREAM_TIMEOUT_SECONDS)
    retry_clock.sleep.assert_not_awaited()
    _assert_idle(service)


@pytest.mark.parametrize("stage", _STAGES)
async def test_backoff_releases_stage_slot_but_keeps_admission(
    make_service, bundle, retry_clock, stage
):
    service = make_service(RAG_MAX_RETRIES=1)
    operation = _operation(bundle, stage)
    reply = AsyncMock(side_effect=operation.side_effect, return_value=operation.return_value)

    async def perform(*args, **kwargs):
        if operation.await_count == 1:
            raise _http_error(stage)
        return await reply(*args, **kwargs)

    operation.side_effect = perform
    capacity = _slots(service, stage)
    stage_name = _STAGE_NAMES[stage]
    competitor = AsyncMock(return_value="other request completed")

    async def during_backoff(seconds):
        assert seconds == 0.25
        assert operation.await_count == 1
        _assert_failed_attempts(bundle, stage, 1)
        assert capacity.value == 1
        assert service._search_capacity.value == service._llm_capacity.value == 1
        assert service._capacity.value == 0
        # Actually acquire/use the same stage, rather than only inspecting value.
        assert (
            await service._run_stage(
                competitor, capacity, stage_name, _Progress(), retry_clock.now + 5, "competitor"
            )
            == "other request completed"
        )
        assert service._capacity.value == 0
        assert capacity.value == 1

    retry_clock.on_sleep = during_backoff
    with anyio.fail_after(5):
        answer, sources = await service.chat("offline question")

    assert answer == "An answer[0:0†source]"
    assert len(sources) == 1
    assert operation.await_count == 2
    assert tuple(len(_stage_calls(bundle, current)) for current in _STAGES) == tuple(
        2 if current == stage else 1 for current in _STAGES
    )
    assert bundle.openai.responses.create.await_count == (2 if stage == "search" else 3)
    bundle.close.assert_not_awaited()
    competitor.assert_awaited_once()
    retry_clock.sleep.assert_awaited_once_with(0.25)
    _assert_idle(service)


async def test_planner_search_and_model_retries_share_one_decreasing_deadline(
    make_service, bundle, retry_clock
):
    service = make_service(RAG_REQUEST_TIMEOUT_SECONDS=10, RAG_MAX_RETRIES=1)
    timeouts = []
    for stage in _STAGES:
        operation = _operation(bundle, stage)

        def make_attempt(operation, stage):
            reply = AsyncMock(
                side_effect=operation.side_effect, return_value=operation.return_value
            )
            error = _http_error(stage)

            async def perform(*args, **kwargs):
                timeouts.append((stage, kwargs["timeout"]))
                retry_clock.now += 0.5
                if operation.await_count == 1:
                    raise error
                return await reply(*args, **kwargs)

            return perform

        operation.side_effect = make_attempt(operation, stage)

    answer, sources = await service.chat("offline question")

    assert answer == "An answer[0:0†source]"
    assert len(sources) == 1
    assert len(retry_clock.scopes) == 1
    assert [args.kwargs["timeout"] for args in _stage_calls(bundle, "planner")] == (
        pytest.approx([10, 9.25])
    )
    assert [args.kwargs["timeout"] for args in bundle.search.search.await_args_list] == (
        pytest.approx([8.75, 8])
    )
    assert [args.kwargs["timeout"] for args in _stage_calls(bundle, "model")] == (
        pytest.approx([7.5, 6.75])
    )
    assert [stage for stage, _ in timeouts] == [
        "planner",
        "planner",
        "search",
        "search",
        "model",
        "model",
    ]
    remaining = [timeout for _, timeout in timeouts]
    assert remaining == pytest.approx([10, 9.25, 8.75, 8, 7.5, 6.75])
    assert all(later < earlier for earlier, later in zip(remaining, remaining[1:], strict=False))
    assert bundle.openai.responses.create.await_count == 4
    bundle.close.assert_not_awaited()
    assert retry_clock.sleep.await_args_list == [call(0.25), call(0.25), call(0.25)]
    _assert_idle(service)


@pytest.mark.parametrize("stage", _STAGES)
@pytest.mark.parametrize("header", ["Retry-After", "retry-after-ms", "X-MS-RETRY-AFTER-MS"])
@pytest.mark.parametrize("seconds", [1, 2], ids=["equal-budget", "over-budget"])
async def test_retry_after_at_or_beyond_deadline_does_not_sleep_or_retry(
    make_service, bundle, retry_clock, stage, header, seconds
):
    service = make_service(RAG_REQUEST_TIMEOUT_SECONDS=1)
    value = seconds * (1000 if header.lower().endswith("-ms") else 1)
    operation = _operation(bundle, stage)
    operation.side_effect = _http_error(stage, headers={header: str(value)})

    with pytest.raises(BackendError) as raised:
        await service.chat("offline question")

    assert (raised.value.status_code, raised.value.code) == (503, "upstream_throttled")
    operation.assert_awaited_once()
    retry_clock.uniform.assert_called_once_with(0, 0.1)
    retry_clock.sleep.assert_not_awaited()
    _assert_failed_attempts(bundle, stage, 1)
    _assert_idle(service)


async def test_admission_429_is_local_server_busy_not_upstream_throttling(
    make_service, bundle, retry_clock
):
    service = make_service()
    async with service._capacity:
        with pytest.raises(BackendError) as raised:
            await service.chat("offline question")
        assert (raised.value.status_code, raised.value.code) == (429, "server_busy")
        assert service._capacity.value == 0  # Rejection cannot release another caller's slot.

    service._factory.assert_not_awaited()
    bundle.search.search.assert_not_awaited()
    bundle.openai.responses.create.assert_not_awaited()
    assert retry_clock.scopes == []
    retry_clock.uniform.assert_not_called()
    retry_clock.sleep.assert_not_awaited()
    _assert_idle(service)


async def test_expired_request_is_504_without_retry_or_upstream_call(
    make_service, bundle, retry_clock, monkeypatch
):
    service = make_service()
    # Expire only the service's clock after entering its real request scope.
    monkeypatch.setattr(
        service_module.anyio, "current_time", lambda: retry_clock.scopes[-1].deadline
    )

    with pytest.raises(BackendError) as raised:
        await service.chat("offline question")

    assert (raised.value.status_code, raised.value.code) == (504, "request_timeout")
    bundle.search.search.assert_not_awaited()
    bundle.openai.responses.create.assert_not_awaited()
    retry_clock.uniform.assert_not_called()
    retry_clock.sleep.assert_not_awaited()
    _assert_idle(service)
