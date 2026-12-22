"""Offline, event-driven contracts for admission, stage budgets and ASGI cancellation.

Only the upstream clients are mocked. Semaphore observers delegate to the real
AnyIO semaphores, and ASGI tests execute the actual application/middleware stack.
Every task group is bounded so a cancellation regression fails instead of hanging.
"""

import asyncio
import json
import logging
from collections import defaultdict, deque
from contextlib import contextmanager
from contextvars import ContextVar
from inspect import getclosurevars
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import anyio
import httpx2
import pytest
from pydantic import ValidationError

from src import service as service_module
from src.errors import BackendError
from src.logging_config import LOGGER_NAME, JsonFormatter
from src.main import create_app
from src.retrieval import NO_EVIDENCE
from src.service import ChatService
from src.settings import Settings

pytestmark = pytest.mark.anyio
_request = ContextVar("concurrency_test_request", default="direct")
_stage = ContextVar("concurrency_test_stage", default="direct")
_STAGE_NAMES = {
    "planner": "query_planning",
    "search": "search",
    "llm": "grounded_generation",
}
_GUARD_SECONDS = 5


@pytest.fixture
def anyio_backend():
    return "asyncio"


@pytest.fixture(autouse=True)
def no_implicit_retries(offline, monkeypatch):
    # Depend explicitly on offline so its environment cleanup runs first.
    monkeypatch.setenv("RAG_MAX_RETRIES", "0")


class ObservedSemaphore:
    """Signal acquisition attempts without changing capacity or cancellation."""

    def __init__(self, semaphore):
        self.inner = semaphore
        self.requested = defaultdict(anyio.Event)
        self.active = 0
        self.peak = 0

    async def __aenter__(self):
        self.requested[_request.get(), _stage.get()].set()
        await self.inner.acquire()
        self.active += 1
        self.peak = max(self.peak, self.active)
        return self

    async def __aexit__(self, *exc):
        self.active -= 1
        self.inner.release()

    @property
    def value(self):
        return self.inner.value

    def statistics(self):
        return self.inner.statistics()


class Stage:
    """A cancellable upstream with per-request gates and in-flight counters."""

    def __init__(self, reply):
        self.reply = reply
        self.loop = asyncio.get_running_loop()
        self.entered = defaultdict(anyio.Event)
        self.release = defaultdict(anyio.Event)
        self.cancelled = defaultdict(anyio.Event)
        self.finished = defaultdict(anyio.Event)
        self.calls = []
        self.failures = deque()
        self.active = 0
        self.peak = 0
        self.open = False

    def allow_all(self):
        self.open = True
        for event in self.release.values():
            event.set()

    async def run(self, question, payload, timeout):
        assert asyncio.get_running_loop() is self.loop
        assert 0 < timeout <= 120
        self.calls.append((question, payload, timeout))
        self.active += 1
        self.peak = max(self.peak, self.active)
        self.entered[question].set()
        try:
            if not self.open:
                await self.release[question].wait()
            if self.failures:
                raise self.failures.popleft()
            return self.reply(question, payload)
        except anyio.get_cancelled_exc_class():
            self.cancelled[question].set()
            raise
        finally:
            self.active -= 1
            self.finished[question].set()


class Call:
    """Own one cancellation scope; unexpected exceptions still fail the test."""

    def __init__(self):
        self.done = anyio.Event()
        self.cancelled = anyio.Event()
        self.result = None
        self.error = None
        self.scope = None

    async def run(self, service, question, *, task_status=anyio.TASK_STATUS_IGNORED):
        token = _request.set(question)
        try:
            with anyio.CancelScope() as self.scope:
                task_status.started(self)
                try:
                    self.result = await service.chat(question, request_id="offline-request")
                except anyio.get_cancelled_exc_class():
                    self.cancelled.set()
                    raise
                except BackendError as error:
                    self.error = error
        finally:
            _request.reset(token)
            self.done.set()


async def start_call(tasks, rig, question):
    return await tasks.start(Call().run, rig.service, question)


async def start_queued_pair(tasks, rig, stage_name, question, *, asgi=False):
    """Pre-plan a writer waiter before its holder consumes the shared model slot."""

    async def start(name):
        if asgi:
            return await tasks.start(AsgiRequest(name).run, rig.app)
        return await start_call(tasks, rig, name)

    holder = await start("holder")
    if stage_name == "llm":
        await rig.search.entered["holder"].wait()
        target = await start(question)
        await rig.search_slots.requested[question, "search"].wait()
        assert rig.planner.finished[question].is_set()
        assert not rig.llm_slots.requested[question, "grounded_generation"].is_set()
        rig.search.release["holder"].set()
        await rig.llm.entered["holder"].wait()
        await rig.search.entered[question].wait()
        rig.search.release[question].set()
    else:
        await getattr(rig, stage_name).entered["holder"].wait()
        target = await start(question)
    return holder, target


def assert_success(call):
    assert call.done.is_set()
    assert not call.cancelled.is_set()
    assert call.error is None
    assert call.result is not None


def assert_error(call, status, code):
    assert call.done.is_set()
    assert not call.cancelled.is_set()
    assert call.result is None
    assert isinstance(call.error, BackendError)
    assert (call.error.status_code, call.error.code) == (status, code)


class Rig:
    def __init__(self, settings, bundle, *, asgi=False):
        self.settings = settings
        self.bundle = bundle
        self.factory = AsyncMock(return_value=bundle)
        self.app = None
        if asgi:
            self.app = create_app(settings=settings, client_factory=self.factory)
            endpoint = next(
                route.endpoint
                for route in self.app.routes
                if getattr(route, "path", None) == "/api/chat"
            )
            # Observe the real service owned by create_app, not a substitute handler.
            self.service = getclosurevars(endpoint).nonlocals["service"]
        else:
            self.service = ChatService(settings, self.factory)
        rows = bundle.search.search.return_value
        response = bundle.openai.responses.create.return_value
        self.planner = Stage(
            lambda question, payload: SimpleNamespace(
                status="completed", output_text=json.dumps({"search_query": question})
            )
        )
        self.planner.allow_all()
        self.search = Stage(lambda question, payload: rows)
        self.llm = Stage(lambda question, payload: response)
        self.pii_slots = ObservedSemaphore(self.service._pii_capacity)
        self.search_slots = ObservedSemaphore(self.service._search_capacity)
        self.llm_slots = ObservedSemaphore(self.service._llm_capacity)
        self.service._pii_capacity = self.pii_slots
        self.service._search_capacity = self.search_slots
        self.service._llm_capacity = self.llm_slots
        self.clients_requested = defaultdict(anyio.Event)
        pii_completed = set()
        get_clients = self.service._get_clients
        run_stage = self.service._run_stage

        async def observed_clients():
            pii_completed.discard(_request.get())
            self.clients_requested[_request.get()].set()
            return await get_clients()

        async def observed_stage(operation, capacity, stage, progress, deadline, request_id):
            expected_capacity = {
                "input_pii_guardrail": self.pii_slots,
                "query_planning": self.llm_slots,
                "search": self.search_slots,
                "grounded_generation": self.llm_slots,
            }[stage]
            assert capacity is expected_capacity
            if stage != "input_pii_guardrail":
                assert _request.get() in pii_completed
            token = _stage.set(stage)
            try:
                result = await run_stage(operation, capacity, stage, progress, deadline, request_id)
                if stage == "input_pii_guardrail":
                    pii_completed.add(_request.get())
                return result
            finally:
                _stage.reset(token)

        self.service._get_clients = observed_clients
        self.service._run_stage = observed_stage

        async def search(query, *, timeout):
            assert _stage.get() == "search"
            question = _request.get()
            return await self.search.run(
                query["search"] if question == "direct" else question, query, timeout
            )

        async def generate(*, timeout, **request):
            payload = json.loads(request["input"])
            name = request["text"]["format"]["name"]
            if name == "search_plan":
                assert _stage.get() == "query_planning"
                assert set(payload) == {"question", "category"}
                return await self.planner.run(payload["question"], payload, timeout)
            assert name == "grounded_answer"
            assert _stage.get() == "grounded_generation"
            assert set(payload) == {"question", "evidence"}
            return await self.llm.run(payload["question"], payload, timeout)

        bundle.search.search.side_effect = search
        bundle.openai.responses.create.side_effect = generate

    def assert_idle(self):
        for semaphore, limit in (
            (self.service._capacity, self.settings.rag_max_requests),
            (self.pii_slots, self.settings.rag_search_concurrency),
            (self.search_slots, self.settings.rag_search_concurrency),
            (self.llm_slots, self.settings.rag_llm_concurrency),
        ):
            assert semaphore.value == limit
            assert semaphore.statistics().tasks_waiting == 0
        assert self.planner.active == self.search.active == self.llm.active == 0
        assert self.pii_slots.active == 0
        assert self.search_slots.active == self.llm_slots.active == 0
        assert self.pii_slots.peak <= self.settings.rag_search_concurrency
        assert self.search_slots.peak <= self.settings.rag_search_concurrency
        assert self.llm_slots.peak <= self.settings.rag_llm_concurrency

    def assert_failed_attempts(self, stage_name, attempts, *, question=None):
        expected = {
            "planner": (attempts, 0, 0),
            "search": (1, attempts, 0),
            "llm": (1, 1, attempts),
        }[stage_name]
        counts = tuple(
            sum(question is None or call[0] == question for call in stage.calls)
            for stage in (self.planner, self.search, self.llm)
        )
        assert counts == expected


@pytest.fixture
async def make_rig(configured, bundle):
    rigs = []

    def make(*, asgi=False, **settings):
        rig = Rig(Settings(**settings), bundle, asgi=asgi)
        rigs.append(rig)
        return rig

    yield make
    with anyio.fail_after(_GUARD_SECONDS):
        for rig in rigs:
            await rig.service.close()


def transient_error(status=429, *, headers=None):
    request = httpx2.Request("POST", "https://offline.test/?sig=PRIVATE_URL_TOKEN")
    return httpx2.HTTPStatusError(
        "PRIVATE_UPSTREAM_BODY Bearer PRIVATE_BEARER_TOKEN",
        request=request,
        response=httpx2.Response(status, request=request, headers=headers),
    )


class AnyioProxy:
    """Keep AnyIO's lazy exports available and patch only the service's reference."""

    def __init__(self, original, **overrides):
        self._original = original
        self.__dict__.update(overrides)

    def __getattr__(self, name):
        return getattr(self._original, name)


def intercept_retry(monkeypatch, *, delay=0.25, spend=lambda delay: None):
    """Replace only the service's sleep, never AnyIO's scheduler or test clock."""
    state = SimpleNamespace(
        entered=anyio.Event(), release=anyio.Event(), cancelled=anyio.Event(), calls=[]
    )

    async def sleep(seconds):
        assert seconds == delay
        state.calls.append(seconds)
        spend(seconds)
        state.entered.set()
        try:
            await state.release.wait()
        except anyio.get_cancelled_exc_class():
            state.cancelled.set()
            raise

    monkeypatch.setattr(service_module, "_retry_delay", lambda error, attempt: delay)
    monkeypatch.setattr(service_module, "anyio", AnyioProxy(service_module.anyio, sleep=sleep))
    return state


async def test_default_capacities_are_ten_two_five(make_rig):
    rig = make_rig()
    assert (
        rig.settings.rag_max_requests,
        rig.settings.rag_search_concurrency,
        rig.settings.rag_llm_concurrency,
    ) == (10, 2, 5)
    assert rig.settings.rag_max_retries == 0
    assert rig.settings.rag_request_timeout_seconds == 120
    rig.assert_idle()
    rig.factory.assert_not_awaited()


async def test_default_application_retry_budget_is_two(make_rig, monkeypatch):
    monkeypatch.delenv("RAG_MAX_RETRIES")
    rig = make_rig()
    assert rig.settings.rag_max_retries == 2
    rig.assert_idle()
    rig.factory.assert_not_awaited()


@pytest.mark.parametrize(
    "name",
    ["RAG_MAX_REQUESTS", "RAG_SEARCH_CONCURRENCY", "RAG_LLM_CONCURRENCY"],
)
@pytest.mark.parametrize("value", ["0", "-1", "nan", "inf", "-inf"])
async def test_invalid_capacity_environment_is_rejected(monkeypatch, name, value):
    monkeypatch.setenv(name, value)
    with pytest.raises(ValidationError) as raised:
        Settings()
    assert name in {error["loc"][0] for error in raised.value.errors()}


@pytest.mark.parametrize("value", ["0", "-1", "0.009", "nan", "inf", "-inf", "135.001"])
async def test_invalid_deadline_environment_is_rejected(monkeypatch, value):
    monkeypatch.setenv("RAG_REQUEST_TIMEOUT_SECONDS", value)
    with pytest.raises(ValidationError) as raised:
        Settings()
    assert "RAG_REQUEST_TIMEOUT_SECONDS" in {error["loc"][0] for error in raised.value.errors()}


@pytest.mark.parametrize("value", ["0.01", "135"])
async def test_deadline_environment_accepts_both_boundaries(monkeypatch, value):
    monkeypatch.setenv("RAG_REQUEST_TIMEOUT_SECONDS", value)
    assert Settings().rag_request_timeout_seconds == float(value)


@pytest.mark.parametrize("value", ["-1", "4", "nan", "inf", "-inf"])
async def test_invalid_retry_environment_is_rejected(monkeypatch, value):
    monkeypatch.setenv("RAG_MAX_RETRIES", value)
    with pytest.raises(ValidationError):
        Settings()


async def test_ten_admitted_including_waiters_reject_eleventh_without_queueing(make_rig):
    rig = make_rig()
    with anyio.fail_after(_GUARD_SECONDS):
        async with anyio.create_task_group() as tasks:
            calls = [await start_call(tasks, rig, f"request-{index}") for index in range(10)]
            for index in range(10):
                await rig.search_slots.requested[f"request-{index}", "search"].wait()
            assert len(rig.planner.calls) == 10
            assert rig.planner.active == 0
            assert rig.search.active == rig.search.peak == 2
            assert rig.search_slots.statistics().tasks_waiting == 8
            assert rig.service._capacity.value == 0

            # Nothing is released while this is awaited: an admission queue would hang.
            rejected = await start_call(tasks, rig, "eleventh")
            await rejected.done.wait()
            assert_error(rejected, 429, "server_busy")
            assert rig.service._capacity.statistics().tasks_waiting == 0
            assert len(rig.search.calls) == 2
            assert not rig.pii_slots.requested["eleventh", "input_pii_guardrail"].is_set()
            assert not rig.llm_slots.requested["eleventh", "query_planning"].is_set()
            assert not rig.search_slots.requested["eleventh", "search"].is_set()
            rig.factory.assert_awaited_once_with(rig.settings)
            assert all(not call.done.is_set() for call in calls)

            rig.search.allow_all()
            rig.llm.allow_all()
            for call in calls:
                await call.done.wait()
                assert_success(call)
    assert len(rig.planner.calls) == len(rig.search.calls) == len(rig.llm.calls) == 10
    rig.assert_idle()


async def test_stage_caps_release_search_before_llm_wait_and_overlap_pipeline(make_rig):
    rig = make_rig()
    with anyio.fail_after(_GUARD_SECONDS):
        async with anyio.create_task_group() as tasks:
            questions = [
                *(f"generator-{index}" for index in range(5)),
                "llm-waiter",
                "search-0",
                "search-1",
                "queued-0",
                "queued-1",
            ]
            calls = {}
            # All ten finish planning before any writer can occupy the model gate.
            for question in questions:
                calls[question] = await start_call(tasks, rig, question)
                await rig.search_slots.requested[question, "search"].wait()
            assert len(rig.planner.calls) == 10
            assert rig.planner.active == 0
            assert rig.search_slots.statistics().tasks_waiting == 8
            for index in range(5):
                question = f"generator-{index}"
                await rig.search.entered[question].wait()
                rig.search.release[question].set()
                await rig.llm.entered[question].wait()
            assert rig.llm.active == rig.llm.peak == 5

            await rig.search.entered["llm-waiter"].wait()
            rig.search.release["llm-waiter"].set()
            await rig.llm_slots.requested["llm-waiter", "grounded_generation"].wait()
            assert rig.llm_slots.statistics().tasks_waiting == 1
            assert rig.search.finished["llm-waiter"].is_set()
            assert not rig.llm.entered["llm-waiter"].is_set()

            for index in range(2):
                await rig.search.entered[f"search-{index}"].wait()
            assert rig.search.active == rig.search.peak == 2
            assert rig.llm.active == 5  # Search progresses while generation is in flight.
            assert rig.search_slots.statistics().tasks_waiting == 2
            assert rig.service._capacity.value == 0  # 5 LLM + 1 LLM wait + 2 Search + 2 wait.

            rejected = await start_call(tasks, rig, "overflow")
            await rejected.done.wait()
            assert_error(rejected, 429, "server_busy")
            assert not rig.llm_slots.requested["overflow", "query_planning"].is_set()
            rig.search.allow_all()
            # All ten can reach the LLM gate even while its five slots remain occupied.
            for question in ("search-0", "search-1", "queued-0", "queued-1"):
                await rig.llm_slots.requested[question, "grounded_generation"].wait()
            assert rig.search_slots.value == 2
            assert rig.llm_slots.statistics().tasks_waiting == 5
            assert len(rig.llm.calls) == 5
            rig.llm.allow_all()
            for call in calls.values():
                await call.done.wait()
                assert_success(call)
    assert rig.search.peak == 2
    assert rig.llm.peak == 5
    assert rig.llm_slots.peak == 5
    rig.assert_idle()


async def test_preplanned_writer_waiter_releases_both_search_slots(make_rig):
    rig = make_rig()
    with anyio.fail_after(_GUARD_SECONDS):
        async with anyio.create_task_group() as tasks:
            calls = []
            for index in range(4):
                question = f"writer-{index}"
                calls.append(await start_call(tasks, rig, question))
                await rig.search.entered[question].wait()
                rig.search.release[question].set()
                await rig.llm.entered[question].wait()

            # Both remaining candidates plan using the fifth model slot, then
            # occupy the two real Search slots before the fifth writer starts.
            calls.append(await start_call(tasks, rig, "writer-4"))
            await rig.search.entered["writer-4"].wait()
            calls.append(await start_call(tasks, rig, "writer-waiter"))
            await rig.search.entered["writer-waiter"].wait()
            assert rig.planner.finished["writer-waiter"].is_set()
            assert rig.search.active == 2
            assert rig.llm.active == 4
            rig.search.release["writer-4"].set()
            await rig.llm.entered["writer-4"].wait()
            rig.search.release["writer-waiter"].set()
            await rig.llm_slots.requested["writer-waiter", "grounded_generation"].wait()
            assert rig.llm.active == rig.llm.peak == 5
            assert rig.llm_slots.statistics().tasks_waiting == 1
            assert rig.search_slots.value == 2
            assert rig.search_slots.statistics().tasks_waiting == 0
            assert rig.search.active == 0
            assert rig.search.finished["writer-waiter"].is_set()
            assert not rig.llm.entered["writer-waiter"].is_set()
            assert all(not call.done.is_set() for call in calls)
            rig.search.allow_all()
            rig.llm.allow_all()
            for call in calls:
                await call.done.wait()
                assert_success(call)
    assert len(rig.planner.calls) == len(rig.search.calls) == len(rig.llm.calls) == 6
    rig.assert_idle()


@pytest.mark.parametrize("writers", [4, 5], ids=["mixed-model-work", "writers-saturated"])
async def test_new_planners_share_occupied_writer_slots_before_search(make_rig, writers):
    rig = make_rig()
    with anyio.fail_after(_GUARD_SECONDS):
        async with anyio.create_task_group() as tasks:
            holders = []
            for index in range(writers):
                question = f"writer-{index}"
                holders.append(await start_call(tasks, rig, question))
                await rig.search.entered[question].wait()
                rig.search.release[question].set()
                await rig.llm.entered[question].wait()
            rig.planner.open = False
            planning = None
            if writers == 4:
                planning = await start_call(tasks, rig, "planning")
                await rig.planner.entered["planning"].wait()
                assert rig.planner.active == 1
            waiting = await start_call(tasks, rig, "planner-waiter")
            await rig.llm_slots.requested["planner-waiter", "query_planning"].wait()
            assert rig.llm.active + rig.planner.active == 5
            assert rig.llm_slots.value == 0
            assert rig.llm_slots.statistics().tasks_waiting == 1
            assert not rig.planner.entered["planner-waiter"].is_set()
            assert not rig.search_slots.requested["planner-waiter", "search"].is_set()
            assert not rig.llm_slots.requested["planner-waiter", "grounded_generation"].is_set()

            if planning is not None:
                rig.planner.release["planning"].set()
            else:
                rig.llm.release["writer-0"].set()
                await holders[0].done.wait()
                assert_success(holders[0])
            await rig.planner.entered["planner-waiter"].wait()
            assert rig.llm.active == 4
            assert rig.planner.active == 1
            assert rig.llm_slots.peak == 5
            rig.planner.release["planner-waiter"].set()
            await rig.search.entered["planner-waiter"].wait()
            assert rig.llm.active == 4  # Pre-existing writers overlap the new Search.
            assert not rig.llm_slots.requested["planner-waiter", "grounded_generation"].is_set()
            rig.planner.allow_all()
            rig.search.allow_all()
            rig.llm.allow_all()
            for call in [*holders, waiting, *([planning] if planning is not None else [])]:
                await call.done.wait()
                assert_success(call)
    rig.assert_idle()


@pytest.mark.parametrize(
    "location",
    [
        "planner_wait",
        "planner_active",
        "planner_retry",
        "search_wait",
        "search_active",
        "search_retry",
        "llm_wait",
        "llm_active",
        "llm_retry",
    ],
)
async def test_cancellation_restores_all_slots_and_cancels_pending_work(
    make_rig, monkeypatch, location
):
    retrying = location.endswith("_retry")
    rig = make_rig(
        RAG_MAX_REQUESTS=2,
        RAG_SEARCH_CONCURRENCY=1,
        RAG_LLM_CONCURRENCY=1,
        RAG_MAX_RETRIES=1 if retrying else 0,
    )
    stage_name = location.rsplit("_", 1)[0]
    stage = getattr(rig, stage_name)
    slots = rig.search_slots if stage_name == "search" else rig.llm_slots
    if stage_name == "planner":
        rig.planner.open = False
    if stage_name == "llm" and not location.endswith("_wait"):
        rig.search.allow_all()
    backoff = None
    if retrying:
        backoff = intercept_retry(monkeypatch)
        stage.failures.append(transient_error())
        stage.release["target"].set()

    with anyio.fail_after(_GUARD_SECONDS):
        async with anyio.create_task_group() as tasks:
            holder = None
            if location.endswith("_wait"):
                holder, target = await start_queued_pair(tasks, rig, stage_name, "target")
            else:
                target = await start_call(tasks, rig, "target")
            if backoff is not None:
                await backoff.entered.wait()
                assert rig.search_slots.value == rig.llm_slots.value == 1
                assert rig.service._capacity.value == 1  # Backoff still owns admission.
                rig.planner.allow_all()
                rig.search.allow_all()
                rig.llm.allow_all()
                other = await start_call(tasks, rig, "during-backoff")
                await other.done.wait()
                assert_success(other)
                assert not target.done.is_set()
            elif holder is not None:
                await slots.requested["target", _STAGE_NAMES[stage_name]].wait()
                assert slots.statistics().tasks_waiting == 1
                assert not stage.entered["target"].is_set()
            else:
                await stage.entered["target"].wait()

            target.scope.cancel()
            await target.done.wait()
            assert target.cancelled.is_set()
            assert target.error is target.result is None
            rig.assert_failed_attempts(
                stage_name, 0 if holder is not None else 1, question="target"
            )
            assert slots.statistics().tasks_waiting == 0
            assert rig.service._capacity.value == (1 if holder is not None else 2)
            if backoff is not None:
                assert backoff.cancelled.is_set()
                assert backoff.calls == [0.25]
                assert [call[0] for call in stage.calls].count("target") == 1
            elif holder is None:
                assert stage.cancelled["target"].is_set()
                assert stage.finished["target"].is_set()
                assert stage.active == 0
            else:
                assert not stage.cancelled["holder"].is_set()
                assert stage.active == 1
                assert [call[0] for call in stage.calls] == ["holder"]

            rig.planner.allow_all()
            rig.search.allow_all()
            rig.llm.allow_all()
            if holder is not None:
                await holder.done.wait()
                assert_success(holder)
            survivor = await start_call(tasks, rig, "after-cancellation")
            await survivor.done.wait()
            assert_success(survivor)
    rig.assert_idle()


@pytest.mark.parametrize("empty_at", ["search", "generation"])
async def test_no_evidence_success_releases_slots_and_admission(
    make_rig, response_factory, empty_at
):
    rig = make_rig(RAG_MAX_REQUESTS=1, RAG_SEARCH_CONCURRENCY=1, RAG_LLM_CONCURRENCY=1)
    if empty_at == "search":
        rig.search.reply = lambda question, payload: []
    else:
        rig.llm.reply = lambda question, payload: response_factory(text='{"sections":[]}')
    rig.search.allow_all()
    rig.llm.allow_all()
    with anyio.fail_after(_GUARD_SECONDS):
        for question in ("first", "second"):
            assert await rig.service.chat(question) == (NO_EVIDENCE, [])
            rig.assert_idle()
    assert len(rig.search.calls) == 2
    assert len(rig.planner.calls) == 2
    assert len(rig.llm.calls) == (0 if empty_at == "search" else 2)


@pytest.mark.parametrize("stage_name", ["planner", "search", "llm"])
@pytest.mark.parametrize("queued", [False, True], ids=["active", "queued"])
async def test_real_deadline_distinguishes_queue_from_active_timeout(make_rig, stage_name, queued):
    rig = make_rig(
        RAG_MAX_REQUESTS=1,
        RAG_SEARCH_CONCURRENCY=1,
        RAG_LLM_CONCURRENCY=1,
        RAG_REQUEST_TIMEOUT_SECONDS=0.05,
    )
    stage = getattr(rig, stage_name)
    slots = rig.search_slots if stage_name == "search" else rig.llm_slots
    if stage_name == "planner":
        rig.planner.open = False
    if stage_name == "llm" and not queued:
        rig.search.allow_all()
    with anyio.fail_after(_GUARD_SECONDS):
        if queued and stage_name != "llm":
            await slots.inner.acquire()
        try:
            async with anyio.create_task_group() as tasks:
                call = await start_call(tasks, rig, "expires")
                if queued and stage_name == "llm":
                    await rig.search.entered["expires"].wait()
                    assert rig.planner.finished["expires"].is_set()
                    await slots.inner.acquire()
                    rig.search.release["expires"].set()
                await call.done.wait()
                assert_error(call, 504, "queue_timeout" if queued else "request_timeout")
                rig.assert_failed_attempts(stage_name, 0 if queued else 1)
                assert stage.active == 0
                assert slots.statistics().tasks_waiting == 0
                if queued:
                    assert not stage.calls
                    assert not stage.cancelled["expires"].is_set()
                else:
                    assert stage.cancelled["expires"].is_set()
                    assert stage.finished["expires"].is_set()
        finally:
            if queued:
                slots.inner.release()
        rig.assert_idle()
        rig.planner.allow_all()
        rig.search.allow_all()
        rig.llm.allow_all()
        assert (await rig.service.chat("reuse"))[0] == "An answer[0:0†source]"
    rig.assert_idle()


class BudgetClock:
    """Spend a real request scope's budget deterministically, without wall-clock sleeps.

    The real fail_after scope remains installed as a safety net. Only the time
    consulted by the pipeline is advanced; absolute deadline and timeout kwargs
    must therefore shrink across waits, successive stages and retries.
    """

    def __init__(self, monkeypatch):
        self.remaining = 0
        self.deadline = None
        self.scopes = []
        monkeypatch.setattr(
            service_module,
            "anyio",
            AnyioProxy(
                service_module.anyio,
                fail_after=self.fail_after,
                current_time=self.current_time,
            ),
        )

    @contextmanager
    def fail_after(self, seconds):
        with anyio.fail_after(seconds) as scope:
            self.scopes.append(scope)
            self.deadline = scope.deadline
            self.remaining = seconds
            yield scope

    def current_time(self):
        return self.deadline - self.remaining

    def spend(self, seconds):
        self.remaining -= seconds


async def test_one_deadline_covers_all_three_queues_stages_and_retry(make_rig, monkeypatch):
    rig = make_rig(
        RAG_REQUEST_TIMEOUT_SECONDS=1,
        RAG_SEARCH_CONCURRENCY=1,
        RAG_LLM_CONCURRENCY=1,
        RAG_MAX_RETRIES=1,
    )
    clock = BudgetClock(monkeypatch)
    backoff = intercept_retry(monkeypatch, delay=0.1, spend=clock.spend)
    rig.search.allow_all()
    rig.llm.allow_all()
    rig.llm.failures.append(transient_error())
    planner_reply = rig.planner.reply
    search_reply = rig.search.reply

    def planner_result(question, payload):
        clock.spend(0.1)
        return planner_reply(question, payload)

    def search_result(question, payload):
        clock.spend(0.2)
        return search_reply(question, payload)

    rig.planner.reply = planner_result
    rig.search.reply = search_result
    with anyio.fail_after(_GUARD_SECONDS):
        async with (
            rig.search_slots.inner,
            rig.llm_slots.inner,
            anyio.create_task_group() as tasks,
        ):
            call = await start_call(tasks, rig, "budget")
            await rig.llm_slots.requested["budget", "query_planning"].wait()
            assert rig.llm_slots.statistics().tasks_waiting == 1
            assert not rig.search.calls
            clock.spend(0.1)  # Planner queue, then 0.1 of planning work.
            rig.llm_slots.inner.release()
            await rig.search_slots.requested["budget", "search"].wait()
            assert rig.search_slots.statistics().tasks_waiting == 1
            clock.spend(0.1)  # Search queue.
            await rig.llm_slots.inner.acquire()  # Hold only after planning has released it.
            rig.search_slots.inner.release()
            await rig.llm_slots.requested["budget", "grounded_generation"].wait()
            assert rig.llm_slots.statistics().tasks_waiting == 1
            clock.spend(0.1)  # Writer queue, after 0.2 of Search work.
            rig.llm_slots.inner.release()
            await backoff.entered.wait()
            assert rig.search_slots.value == rig.llm_slots.value == 1
            backoff.release.set()
            await call.done.wait()
            assert_success(call)
            # Balance the explicit releases before exiting the holding contexts.
            await rig.search_slots.inner.acquire()
            await rig.llm_slots.inner.acquire()
    assert len(clock.scopes) == 1
    assert [call[2] for call in rig.planner.calls] == pytest.approx([0.9])
    assert [call[2] for call in rig.search.calls] == pytest.approx([0.7])
    assert [call[2] for call in rig.llm.calls] == pytest.approx([0.4, 0.3])
    assert backoff.calls == [0.1]
    rig.assert_idle()


async def test_planner_search_writer_retries_spend_one_shared_deadline(make_rig, monkeypatch):
    rig = make_rig(RAG_REQUEST_TIMEOUT_SECONDS=10, RAG_MAX_RETRIES=1)
    clock = BudgetClock(monkeypatch)
    sleep_calls = []

    async def sleep(seconds):
        assert seconds == 0.25
        assert rig.search_slots.value == 2
        assert rig.llm_slots.value == 5
        assert rig.service._capacity.value == 9
        sleep_calls.append(seconds)
        clock.spend(seconds)
        await anyio.lowlevel.checkpoint()

    monkeypatch.setattr(service_module.random, "uniform", Mock(side_effect=lambda low, high: low))
    monkeypatch.setattr(service_module, "anyio", AnyioProxy(service_module.anyio, sleep=sleep))

    def make_attempt(stage):
        reply = stage.reply

        def attempt(question, payload):
            clock.spend(0.5)
            if len(stage.calls) == 1:
                raise transient_error()
            return reply(question, payload)

        return attempt

    for stage in (rig.planner, rig.search, rig.llm):
        stage.allow_all()
        stage.reply = make_attempt(stage)
    with anyio.fail_after(_GUARD_SECONDS):
        answer, sources = await rig.service.chat("shared-retries")
    assert answer == "An answer[0:0†source]"
    assert len(sources) == 1
    assert len(clock.scopes) == 1
    assert [call[2] for call in rig.planner.calls] == pytest.approx([10, 9.25])
    assert [call[2] for call in rig.search.calls] == pytest.approx([8.75, 8])
    assert [call[2] for call in rig.llm.calls] == pytest.approx([7.5, 6.75])
    assert sleep_calls == [0.25, 0.25, 0.25]
    rig.assert_idle()


@pytest.mark.parametrize("stage_name", ["planner", "search", "llm"])
@pytest.mark.parametrize("max_retries", [0, 1, 2, 3])
async def test_each_workflow_stage_has_exact_application_retry_count(
    make_rig, monkeypatch, stage_name, max_retries
):
    rig = make_rig(RAG_MAX_RETRIES=max_retries)
    stage = getattr(rig, stage_name)
    rig.search.allow_all()
    rig.llm.allow_all()
    stage.failures.extend(transient_error() for _ in range(max_retries + 1))
    delay = Mock(return_value=0.075)
    sleep = AsyncMock()
    monkeypatch.setattr(service_module, "_retry_delay", delay)
    monkeypatch.setattr(service_module, "anyio", AnyioProxy(service_module.anyio, sleep=sleep))
    with anyio.fail_after(_GUARD_SECONDS), pytest.raises(BackendError) as raised:
        await rig.service.chat("retry-count")
    assert (raised.value.status_code, raised.value.code) == (503, "upstream_throttled")
    rig.assert_failed_attempts(stage_name, max_retries + 1)
    assert sleep.await_count == delay.call_count == max_retries
    assert [args.args for args in sleep.await_args_list] == [(0.075,)] * max_retries
    assert [args.args[1] for args in delay.call_args_list] == list(range(max_retries))
    rig.assert_idle()


@pytest.mark.parametrize("stage_name", ["planner", "search", "llm"])
@pytest.mark.parametrize("header", ["ReTrY-AfTeR", "Retry-After-Ms", "X-MS-RETRY-AFTER-MS"])
@pytest.mark.parametrize("seconds", [1, 2], ids=["equal-budget", "over-budget"])
async def test_retry_after_headers_cannot_exceed_any_workflow_stage_deadline(
    make_rig, monkeypatch, stage_name, header, seconds
):
    rig = make_rig(RAG_REQUEST_TIMEOUT_SECONDS=1, RAG_MAX_RETRIES=3)
    clock = BudgetClock(monkeypatch)
    stage = getattr(rig, stage_name)
    rig.search.allow_all()
    rig.llm.allow_all()
    value = seconds * (1000 if header.lower().endswith("-ms") else 1)
    stage.failures.append(transient_error(headers={header: str(value)}))
    uniform = Mock(return_value=0)
    sleep = AsyncMock(side_effect=AssertionError("Retry-After must fit the remaining deadline"))
    monkeypatch.setattr(service_module.random, "uniform", uniform)
    monkeypatch.setattr(service_module, "anyio", AnyioProxy(service_module.anyio, sleep=sleep))
    with anyio.fail_after(_GUARD_SECONDS), pytest.raises(BackendError) as raised:
        await rig.service.chat("retry-after-budget")
    assert (raised.value.status_code, raised.value.code) == (503, "upstream_throttled")
    rig.assert_failed_attempts(stage_name, 1)
    assert len(clock.scopes) == 1
    uniform.assert_called_once_with(0, 0.1)
    sleep.assert_not_awaited()
    rig.assert_idle()


@pytest.mark.parametrize("stage_name", ["planner", "search", "llm"])
async def test_successive_stages_cannot_start_upstream_after_budget_is_spent(
    make_rig, monkeypatch, stage_name
):
    rig = make_rig(RAG_REQUEST_TIMEOUT_SECONDS=1)
    clock = BudgetClock(monkeypatch)
    rig.search.allow_all()
    slots = rig.search_slots if stage_name == "search" else rig.llm_slots
    if stage_name == "llm":
        rig.search.open = False
        original_reply = rig.search.reply

        def finish_search(question, payload):
            clock.spend(0.6)
            return original_reply(question, payload)

        rig.search.reply = finish_search
    with anyio.fail_after(_GUARD_SECONDS):
        if stage_name != "llm":
            await slots.inner.acquire()
        try:
            async with anyio.create_task_group() as tasks:
                call = await start_call(tasks, rig, "exhausted")
                if stage_name == "llm":
                    await rig.search.entered["exhausted"].wait()
                    await slots.inner.acquire()
                    rig.search.release["exhausted"].set()
                await slots.requested["exhausted", _STAGE_NAMES[stage_name]].wait()
                clock.spend(0.4 if stage_name == "llm" else 1)
                slots.inner.release()
                await call.done.wait()
                assert_error(call, 504, "request_timeout")
                await slots.inner.acquire()
        finally:
            slots.inner.release()
    assert len(clock.scopes) == 1
    assert len(rig.planner.calls) == (0 if stage_name == "planner" else 1)
    assert len(rig.search.calls) == (1 if stage_name == "llm" else 0)
    assert not rig.llm.calls
    rig.assert_idle()


@pytest.mark.parametrize("stage_name", ["planner", "search", "llm"])
@pytest.mark.parametrize("delay", [0.125, 0.25], ids=["equal-budget", "over-budget"])
async def test_retry_cannot_start_or_sleep_beyond_remaining_budget(
    make_rig, monkeypatch, stage_name, delay
):
    rig = make_rig(RAG_REQUEST_TIMEOUT_SECONDS=1, RAG_MAX_RETRIES=3)
    clock = BudgetClock(monkeypatch)
    stage = getattr(rig, stage_name)
    rig.search.allow_all()
    rig.llm.allow_all()

    def fail(question, payload):
        clock.spend(0.875)
        raise transient_error()

    stage.reply = fail
    monkeypatch.setattr(service_module, "_retry_delay", lambda error, attempt: delay)
    sleep = AsyncMock(side_effect=AssertionError("Must not sleep beyond the deadline"))
    monkeypatch.setattr(service_module, "anyio", AnyioProxy(service_module.anyio, sleep=sleep))
    with anyio.fail_after(_GUARD_SECONDS), pytest.raises(BackendError) as raised:
        await rig.service.chat("retry-budget")
    assert (raised.value.status_code, raised.value.code) == (503, "upstream_throttled")
    rig.assert_failed_attempts(stage_name, 1)
    sleep.assert_not_awaited()
    rig.assert_idle()


@pytest.mark.parametrize("stage_name", ["planner", "search", "llm"])
async def test_real_deadline_cancels_retry_sleep_without_another_attempt(
    make_rig, monkeypatch, stage_name
):
    rig = make_rig(RAG_REQUEST_TIMEOUT_SECONDS=0.1, RAG_MAX_RETRIES=3)
    stage = getattr(rig, stage_name)
    backoff = intercept_retry(monkeypatch, delay=0.001)
    rig.search.allow_all()
    rig.llm.allow_all()
    stage.failures.append(transient_error())
    with anyio.fail_after(_GUARD_SECONDS):
        async with anyio.create_task_group() as tasks:
            call = await start_call(tasks, rig, "retry-expiry")
            await call.done.wait()
            assert_error(call, 504, "request_timeout")
    assert backoff.entered.is_set()
    assert backoff.cancelled.is_set()
    rig.assert_failed_attempts(stage_name, 1)
    rig.assert_idle()


async def test_concurrent_users_keep_questions_evidence_outputs_and_sources_isolated(
    make_rig, response_factory
):
    rig = make_rig()
    original_row = rig.bundle.search.search.return_value[0]
    users = [f"user-{index}" for index in range(10)]

    def plan(question, payload):
        assert payload == {"question": question, "category": None}
        return response_factory(text=json.dumps({"search_query": f"{question} query"}))

    def evidence(question, query):
        assert query["search"] == query["vectorQueries"][0]["text"] == f"{question} query"
        return [
            {
                **original_row,
                "chunk_id": f"chunk-{question}",
                "parent_id": f"document-{question}",
                "content": f"PRIVATE_EVIDENCE_{question}",
                "title": f"Document {question}",
                "url": f"https://docs.test/{question}.pdf",
            }
        ]

    def answer(question, payload):
        assert payload["question"] == question
        assert len(payload["evidence"]) == 1
        assert payload["evidence"][0]["content"] == f"PRIVATE_EVIDENCE_{question}"
        assert payload["evidence"][0]["chunk_id"] == f"chunk-{question}"
        return response_factory(
            text=json.dumps(
                {
                    "sections": [{"text": f"Answer for {question}", "source_ids": [0]}],
                }
            )
        )

    rig.planner.reply = plan
    rig.search.reply = evidence
    rig.llm.reply = answer
    with anyio.fail_after(_GUARD_SECONDS):
        async with anyio.create_task_group() as tasks:
            calls = {user: await start_call(tasks, rig, user) for user in users}
            for user in users:
                await rig.search_slots.requested[user, "search"].wait()
            assert len(rig.planner.calls) == 10
            assert rig.planner.active == 0
            rig.search.allow_all()
            for user in users:
                await rig.llm_slots.requested[user, "grounded_generation"].wait()
            assert rig.llm.active == 5
            assert rig.llm_slots.statistics().tasks_waiting == 5
            rig.llm.allow_all()
            for user, call in reversed(list(calls.items())):
                await call.done.wait()
                assert_success(call)
                text, sources = call.result
                assert text == f"Answer for {user}[0:0†source]"
                assert len(sources) == 1
                assert sources[0].title == f"Document {user}"
                assert sources[0].url == f"https://docs.test/{user}.pdf#page=2"
                assert sources[0].document_match.document_ids == [f"chunk-{user}"]
                assert text[sources[0].start_index : sources[0].end_index] == "[0:0†source]"
    assert len({call.result[1][0].document_key for call in calls.values()}) == 10
    assert len({id(call.result[1][0]) for call in calls.values()}) == 10
    assert len(rig.planner.calls) == len(rig.search.calls) == len(rig.llm.calls) == 10
    rig.factory.assert_awaited_once_with(rig.settings)
    rig.assert_idle()


class AsgiRequest:
    """In-memory ASGI peer: disconnect is a message, never task cancellation."""

    def __init__(self, question):
        self.question = question
        self.disconnect = anyio.Event()
        self.disconnect_received = anyio.Event()
        self.done = anyio.Event()
        self.messages = []

    async def run(self, app, *, task_status=anyio.TASK_STATUS_IGNORED):
        body_sent = False
        token = _request.set(self.question)

        async def receive():
            nonlocal body_sent
            if not body_sent:
                body_sent = True
                return {
                    "type": "http.request",
                    "body": json.dumps({"question": self.question}).encode(),
                    "more_body": False,
                }
            await self.disconnect.wait()
            self.disconnect_received.set()
            return {"type": "http.disconnect"}

        async def send(message):
            self.messages.append(message)

        scope = {
            "type": "http",
            "asgi": {"version": "3.0", "spec_version": "2.4"},
            "http_version": "1.1",
            "method": "POST",
            "scheme": "http",
            "path": "/api/chat",
            "raw_path": b"/api/chat",
            "query_string": b"",
            "root_path": "",
            "headers": [(b"content-type", b"application/json")],
            "client": ("127.0.0.1", 12345),
            "server": ("offline.test", 80),
        }
        try:
            task_status.started(self)
            await app(scope, receive, send)
        finally:
            _request.reset(token)
            self.done.set()

    def assert_success(self):
        assert self.done.is_set()
        assert not self.disconnect_received.is_set()
        start = next(
            message for message in self.messages if message["type"] == "http.response.start"
        )
        assert start["status"] == 200
        body = b"".join(
            message.get("body", b"")
            for message in self.messages
            if message["type"] == "http.response.body"
        )
        assert json.loads(body)["answer"] == "An answer[0:0†source]"


@pytest.mark.parametrize("stage_name", ["planner", "search", "llm"])
@pytest.mark.parametrize("queued", [False, True], ids=["active", "queued"])
async def test_asgi_disconnect_cancels_real_pipeline_and_reuses_slots(make_rig, stage_name, queued):
    rig = make_rig(
        asgi=True,
        RAG_MAX_REQUESTS=2,
        RAG_SEARCH_CONCURRENCY=1,
        RAG_LLM_CONCURRENCY=1,
    )
    stage = getattr(rig, stage_name)
    slots = rig.search_slots if stage_name == "search" else rig.llm_slots
    if stage_name == "planner":
        rig.planner.open = False
    if stage_name == "llm" and not queued:
        rig.search.allow_all()
    with anyio.fail_after(_GUARD_SECONDS):
        async with rig.app.router.lifespan_context(rig.app):
            async with anyio.create_task_group() as tasks:
                holder = None
                if queued:
                    holder, target = await start_queued_pair(
                        tasks, rig, stage_name, "disconnect-me", asgi=True
                    )
                else:
                    target = await tasks.start(AsgiRequest("disconnect-me").run, rig.app)
                if queued:
                    await slots.requested["disconnect-me", _STAGE_NAMES[stage_name]].wait()
                    assert slots.statistics().tasks_waiting == 1
                    assert not stage.entered["disconnect-me"].is_set()
                else:
                    await stage.entered["disconnect-me"].wait()
                assert rig.service._capacity.value == (0 if queued else 1)

                target.disconnect.set()  # The receive callback explicitly emits http.disconnect.
                await target.disconnect_received.wait()
                await target.done.wait()
                rig.assert_failed_attempts(stage_name, 0 if queued else 1, question="disconnect-me")
                assert slots.statistics().tasks_waiting == 0
                assert rig.service._capacity.value == (1 if queued else 2)
                if queued:
                    assert [call[0] for call in stage.calls] == ["holder"]
                    assert not stage.cancelled["holder"].is_set()
                    assert stage.active == 1
                else:
                    assert stage.cancelled["disconnect-me"].is_set()
                    assert stage.finished["disconnect-me"].is_set()
                    assert stage.active == 0

                survivor = await tasks.start(AsgiRequest("survivor").run, rig.app)
                if queued:
                    # A new writer candidate must first wait at the SAME model gate
                    # for planning; the previous target had already been planned.
                    waiting_stage = (
                        "query_planning" if stage_name == "llm" else _STAGE_NAMES[stage_name]
                    )
                    await slots.requested["survivor", waiting_stage].wait()
                    assert slots.statistics().tasks_waiting == 1
                    rig.planner.release["holder"].set()
                    rig.search.release["holder"].set()
                    rig.llm.release["holder"].set()
                    if stage_name == "llm":
                        rig.search.allow_all()
                await stage.entered["survivor"].wait()
                rig.planner.allow_all()
                rig.search.allow_all()
                rig.llm.allow_all()
                await survivor.done.wait()
                survivor.assert_success()
                if holder is not None:
                    await holder.done.wait()
                    holder.assert_success()
            rig.assert_idle()
            rig.factory.assert_awaited_once_with(rig.settings)
        rig.bundle.close.assert_awaited_once()


@pytest.mark.parametrize("queued", [False, True], ids=["initializing", "initialization-waiter"])
async def test_asgi_disconnect_during_client_initialization_preserves_lock_and_admission(
    make_rig, queued
):
    rig = make_rig(asgi=True, RAG_MAX_REQUESTS=2)
    initialization = Stage(lambda question, payload: rig.bundle)

    async def initialize(settings):
        assert settings is rig.settings
        return await initialization.run(_request.get(), settings, 120)

    rig.factory.side_effect = initialize
    with anyio.fail_after(_GUARD_SECONDS):
        async with rig.app.router.lifespan_context(rig.app):
            async with anyio.create_task_group() as tasks:
                holder = None
                if queued:
                    holder = await tasks.start(AsgiRequest("holder").run, rig.app)
                    await initialization.entered["holder"].wait()
                target = await tasks.start(AsgiRequest("initialization-target").run, rig.app)
                if queued:
                    await rig.clients_requested["initialization-target"].wait()
                    assert not initialization.entered["initialization-target"].is_set()
                else:
                    await initialization.entered["initialization-target"].wait()
                assert rig.service._capacity.value == (0 if queued else 1)
                assert not rig.planner.calls
                target.disconnect.set()
                await target.disconnect_received.wait()
                await target.done.wait()
                assert rig.service._capacity.value == (1 if queued else 2)
                assert not rig.planner.calls
                assert not rig.search.calls
                assert not rig.llm.calls
                if queued:
                    assert [call[0] for call in initialization.calls] == ["holder"]
                    assert initialization.active == 1
                    assert not initialization.cancelled["holder"].is_set()
                else:
                    assert initialization.cancelled["initialization-target"].is_set()
                    assert initialization.finished["initialization-target"].is_set()
                    assert initialization.active == 0
                rig.bundle.close.assert_not_awaited()

                survivor = await tasks.start(AsgiRequest("initialization-survivor").run, rig.app)
                await rig.clients_requested["initialization-survivor"].wait()
                initialization.allow_all()
                rig.search.allow_all()
                rig.llm.allow_all()
                await survivor.done.wait()
                survivor.assert_success()
                if holder is not None:
                    await holder.done.wait()
                    holder.assert_success()
                assert rig.factory.await_count == (1 if queued else 2)
                assert initialization.active == 0
                assert rig.service._lock.statistics().tasks_waiting == 0
            rig.assert_idle()
        rig.bundle.close.assert_awaited_once_with()


@pytest.mark.parametrize("stage_name", ["planner", "search", "llm"])
async def test_asgi_disconnect_during_retry_cancels_backoff_and_reuses_slots(
    make_rig, monkeypatch, stage_name
):
    rig = make_rig(asgi=True, RAG_MAX_REQUESTS=2, RAG_MAX_RETRIES=1)
    stage = getattr(rig, stage_name)
    backoff = intercept_retry(monkeypatch)
    rig.search.allow_all()
    rig.llm.allow_all()
    stage.failures.append(transient_error())
    with anyio.fail_after(_GUARD_SECONDS):
        async with rig.app.router.lifespan_context(rig.app):
            async with anyio.create_task_group() as tasks:
                target = await tasks.start(AsgiRequest("retry-disconnect").run, rig.app)
                await backoff.entered.wait()
                assert rig.service._capacity.value == 1
                assert rig.search_slots.value == rig.settings.rag_search_concurrency
                assert rig.llm_slots.value == rig.settings.rag_llm_concurrency
                survivor = await tasks.start(AsgiRequest("retry-survivor").run, rig.app)
                await survivor.done.wait()
                survivor.assert_success()
                assert not target.done.is_set()
                target.disconnect.set()
                await target.disconnect_received.wait()
                await target.done.wait()
                assert backoff.cancelled.is_set()
                assert backoff.calls == [0.25]
                assert [call[0] for call in stage.calls].count("retry-disconnect") == 1
                rig.assert_failed_attempts(stage_name, 1, question="retry-disconnect")
            rig.assert_idle()
            rig.factory.assert_awaited_once_with(rig.settings)
        rig.bundle.close.assert_awaited_once_with()


@pytest.mark.parametrize("stage_name", ["planner", "search", "llm"])
async def test_retry_failure_and_cancellation_logs_do_not_contain_secrets(
    make_rig, monkeypatch, caplog, stage_name
):
    logger = logging.getLogger(LOGGER_NAME)
    monkeypatch.setattr(logger, "handlers", [])
    monkeypatch.setattr(logger, "propagate", True)
    caplog.set_level(logging.INFO, logger=LOGGER_NAME)
    monkeypatch.setenv("OFFLINE_TEST_API_TOKEN", "PRIVATE_ENV_TOKEN")
    rig = make_rig(RAG_MAX_RETRIES=1)
    backoff = intercept_retry(monkeypatch)
    rig.search.allow_all()
    rig.llm.allow_all()
    stage = getattr(rig, stage_name)
    stage.failures.append(transient_error())
    secret_question = "PRIVATE_QUESTION_TOKEN"
    with anyio.fail_after(_GUARD_SECONDS):
        async with anyio.create_task_group() as tasks:
            retrying = await start_call(tasks, rig, secret_question)
            await backoff.entered.wait()
            retrying.scope.cancel()
            await retrying.done.wait()
            assert retrying.cancelled.is_set()

        def fail(question, payload):
            raise RuntimeError(
                "PRIVATE_QUESTION_TOKEN PRIVATE_ENV_TOKEN Bearer PRIVATE_BEARER_TOKEN "
                "https://offline.test/?sig=PRIVATE_URL_TOKEN "
                "response_body=PRIVATE_UPSTREAM_BODY"
            )

        stage.reply = fail
        with pytest.raises(BackendError) as raised:
            await rig.service.chat(secret_question, request_id="offline-failure")
        assert raised.value.code == "upstream_failure"
    records = [record for record in caplog.records if record.name == LOGGER_NAME]
    assert {record.event for record in records} == {"chat_retry", "chat_cancelled", "chat_failed"}
    assert [record.stage for record in records if record.event == "chat_cancelled"] == [
        _STAGE_NAMES[stage_name] + "_retry"
    ]
    assert all(
        record.stage == _STAGE_NAMES[stage_name]
        for record in records
        if record.event in {"chat_retry", "chat_failed"}
    )
    formatted = "\n".join(JsonFormatter().format(record) for record in records)
    for secret in (
        secret_question,
        "PRIVATE_ENV_TOKEN",
        "PRIVATE_BEARER_TOKEN",
        "PRIVATE_URL_TOKEN",
        "PRIVATE_UPSTREAM_BODY",
        "offline.test",
    ):
        assert secret not in formatted
        assert secret not in str(raised.value)
    assert all(record.exc_info is None for record in records)
    assert all("question" not in json.loads(JsonFormatter().format(record)) for record in records)
    rig.assert_idle()
