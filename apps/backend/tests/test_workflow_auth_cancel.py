"""Real Agent/WorkflowBuilder cancellation must retain ownership of bounded CLI work.

Only the SDK/network boundaries and the synchronous credential are mocked. The
service, framework executors, async credential, exit stack and 10/2/5 semaphores
are real. Coroutine frames expose the existing request budget and worker without
replacing the stage runner, clock, scheduler or cancellation implementation.

Sixteen cases cover both model phases and all four cancellation paths. Each path
includes both token APIs and both worker outcomes; every phase/API/outcome occurs.
All ordering uses events or wait_all_tasks_blocked; five seconds is a watchdog,
not a simulated SDK latency. No credential constructor invokes Azure CLI.
"""

import asyncio
import json
import threading
from collections import defaultdict
from contextlib import AsyncExitStack
from contextvars import ContextVar
from inspect import getclosurevars
from unittest.mock import AsyncMock, Mock

import anyio
import pytest
from azure.core.credentials import AccessToken, AccessTokenInfo
from azure.core.exceptions import ClientAuthenticationError
from azure.identity import DefaultAzureCredential
from fastapi.middleware.asyncexitstack import AsyncExitStackMiddleware

from src import clients
from src.errors import BackendError
from src.main import create_app
from src.service import ChatService
from src.settings import Settings

pytestmark = pytest.mark.anyio
_GUARD_SECONDS = 5
_SCOPE = "https://cognitiveservices.azure.com/.default"
_AUTH_CALL = ContextVar("workflow_auth_cancel_call", default=None)
_PHASES = {"planner": "query_planning", "writer": "grounded_generation"}


def _frame_for(task, function):
    """Read a suspended real coroutine, including through SDK/framework adapters."""
    awaitable = task.get_coro()
    while awaitable is not None:
        for attribute in ("cr_frame", "ag_frame", "gi_frame"):
            frame = getattr(awaitable, attribute, None)
            if frame is not None and frame.f_code is function.__code__:
                return frame
        awaitable = next(
            (
                value
                for attribute in ("cr_await", "ag_await", "gi_yieldfrom")
                if (value := getattr(awaitable, attribute, None)) is not None
            ),
            None,
        )
    raise AssertionError(f"Task is not suspended in {function.__qualname__}")


class WorkflowCall:
    def __init__(self, question):
        self.question = question
        self.task = None
        self.scope = None
        self.done = anyio.Event()
        self.cancelled = anyio.Event()
        self.result = None
        self.error = None

    async def run(self, service, *, task_status=anyio.TASK_STATUS_IGNORED):
        self.task = asyncio.current_task()
        try:
            with anyio.CancelScope() as self.scope:
                task_status.started(self)
                try:
                    self.result = await service.chat(self.question, request_id=self.question)
                except asyncio.CancelledError:
                    self.cancelled.set()
                    if not self.scope.cancel_called:
                        # Own a native-cancelled request here rather than letting
                        # AnyIO cancel the test's unrelated sibling requests.
                        return
                    raise
                except BackendError as error:
                    self.error = error
        finally:
            self.done.set()

    def assert_success(self):
        assert self.done.is_set()
        assert not self.cancelled.is_set()
        assert self.error is None
        assert self.result is not None
        assert self.result[0] == "An answer[0:0†source]"


class AsgiCall(WorkflowCall):
    """A disconnect is an ASGI message, never a direct cancellation of the request.

    Invoke create_app's actual router/endpoint, with FastAPI's required exit-stack
    middleware. Bypass BaseHTTPMiddleware's receive buffering so the test controls
    exactly when the chat endpoint sees disconnect. A disconnected router raises
    its real BackendError(499); no response is fabricated for the absent peer.
    """

    def __init__(self, question):
        super().__init__(question)
        self.disconnect = anyio.Event()
        self.disconnect_received = anyio.Event()
        self.messages = []

    async def run(self, router, *, task_status=anyio.TASK_STATUS_IGNORED):
        self.task = asyncio.current_task()
        body_sent = False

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
            "state": {"request_id": self.question},
        }
        try:
            task_status.started(self)
            try:
                await router(scope, receive, send)
            except BackendError as error:
                self.error = error
            else:
                start = next(
                    message for message in self.messages if message["type"] == "http.response.start"
                )
                assert start["status"] == 200
                body = b"".join(
                    message.get("body", b"")
                    for message in self.messages
                    if message["type"] == "http.response.body"
                )
                response = json.loads(body)
                self.result = (response["answer"], response["sources"])
        finally:
            self.done.set()


class AuthWorkflowRig:
    def __init__(self, bundle, response_factory, monkeypatch, phase, method, worker_fails, asgi):
        self.settings = Settings(RAG_MAX_RETRIES=0)
        self.phase = _PHASES[phase]
        self.method = method
        self.worker_fails = worker_fails
        self.loop = asyncio.get_running_loop()
        self.loop_thread = threading.get_ident()
        self.started = anyio.Event()
        self.finished = anyio.Event()
        self.release_worker = threading.Event()
        self.worker_finished = threading.Event()
        self.worker_thread = None
        self.worker_task = None
        self.release_models = anyio.Event()
        self.entered = defaultdict(anyio.Event)
        self.model_finished = defaultdict(anyio.Event)
        self.model_cancelled = defaultdict(anyio.Event)
        self.queued_entered = anyio.Event()
        self.executors = {}
        self.model_calls = []
        self.search_calls = []
        self.tokens = []
        self.downstream = []
        self.active = 0
        self.peak = 0
        self.closed = []
        self.close_threads = []
        self.premature_close = False
        self.failure = ClientAuthenticationError("offline CLI authentication failure")
        self.token = (
            AccessToken("offline-token", 3600)
            if method == "get_token"
            else AccessTokenInfo("offline-token", 3600, token_type="Bearer", refresh_on=1800)
        )
        self.token_kwargs = (
            {"enable_cae": True} if method == "get_token" else {"options": {"enable_cae": True}}
        )
        self.inner = Mock(spec=DefaultAzureCredential)
        getattr(self.inner, method).side_effect = self.sync_cli_work
        self.inner.close.side_effect = self.close_inner
        # Mock the sync boundary, not the wrapper or any of its task/shield/join logic.
        monkeypatch.setattr(clients, "create_credential", lambda settings: self.inner)
        self.credential = clients.create_async_credential(self.settings)
        assert isinstance(self.credential, clients._AsyncCliCredential)
        assert self.credential.credential is self.inner

        self.rows = bundle.search.search.return_value
        self.writer_response = bundle.openai.responses.create.return_value
        self.response_factory = response_factory
        bundle.openai.responses.create.side_effect = self.respond
        bundle.search.search.side_effect = self.search
        bundle.openai.close = self.sdk_close("openai")
        bundle.search.close = self.sdk_close("search")
        stack = AsyncExitStack()
        stack.push_async_callback(self.credential.close)
        stack.push_async_callback(bundle.openai.close)
        stack.push_async_callback(bundle.search.close)
        self.bundle = clients.ClientBundle(bundle.openai, bundle.search, stack, pii=bundle.pii)
        self.factory = AsyncMock(return_value=self.bundle)
        self.router = None
        if asgi:
            app = create_app(settings=self.settings, client_factory=self.factory)
            endpoint = next(
                route.endpoint
                for route in app.routes
                if getattr(route, "path", None) == "/api/chat"
            )
            self.service = getclosurevars(endpoint).nonlocals["service"]
            self.router = AsyncExitStackMiddleware(app.router)
        else:
            self.service = ChatService(self.settings, self.factory)

    def sync_cli_work(self, *scopes, **kwargs):
        assert threading.get_ident() != self.loop_thread
        assert scopes == (_SCOPE,)
        assert kwargs == self.token_kwargs
        if _AUTH_CALL.get() != ("target", self.phase):
            return self.token
        self.worker_thread = threading.get_ident()
        anyio.from_thread.run_sync(self.started.set)
        try:
            assert self.release_worker.wait(timeout=_GUARD_SECONDS), "CLI work was not released"
            if self.worker_fails:
                raise self.failure
            return self.token
        finally:
            self.worker_finished.set()
            anyio.from_thread.run_sync(self.finished.set)

    async def respond(self, *, timeout, **request):
        assert asyncio.get_running_loop() is self.loop
        assert 0 < timeout <= 120
        payload = json.loads(request["input"])
        question = payload["question"]
        stage = (
            "query_planning"
            if request["text"]["format"]["name"] == "search_plan"
            else "grounded_generation"
        )
        key = (question, stage)
        self.executors[key] = asyncio.current_task()
        self.model_calls.append(key)
        self.active += 1
        self.peak = max(self.peak, self.active)
        self.entered[key].set()
        context = _AUTH_CALL.set(key)
        try:
            # Four real workflows fill the other model slots. Five more workflows
            # must remain at the actual semaphore, never reaching this SDK stub.
            if question.startswith(("holder-", "queued-")):
                if question.startswith("queued-"):
                    self.queued_entered.set()
                await self.release_models.wait()
            token = await getattr(self.credential, self.method)(_SCOPE, **self.token_kwargs)
            self.tokens.append((question, stage, token))
            # Represents the SDK's HTTP operation AFTER authentication, not just
            # the pre-auth responses.create entry recorded above.
            self.downstream.append(key)
            if stage == "query_planning":
                return self.response_factory(text=json.dumps({"search_query": question}))
            return self.writer_response
        except asyncio.CancelledError:
            self.model_cancelled[key].set()
            raise
        finally:
            _AUTH_CALL.reset(context)
            self.active -= 1
            self.model_finished[key].set()

    async def search(self, query, *, timeout):
        assert asyncio.get_running_loop() is self.loop
        assert 0 < timeout <= 120
        self.search_calls.append(query["search"])
        return self.rows

    def record_close(self, name):
        self.premature_close |= self.active != 0 or (
            self.started.is_set() and not self.worker_finished.is_set()
        )
        self.closed.append(name)

    def close_inner(self):
        self.close_threads.append(threading.get_ident())
        self.record_close("credential")

    def sdk_close(self, name):
        async def close():
            assert asyncio.get_running_loop() is self.loop
            await anyio.lowlevel.checkpoint()
            self.record_close(name)

        return AsyncMock(side_effect=close)

    def release_all(self):
        self.release_worker.set()
        self.release_models.set()

    def assert_target_did_not_escape(self):
        expected = [("target", "query_planning")]
        if self.phase == "grounded_generation":
            expected.append(("target", "grounded_generation"))
        assert [key for key in self.model_calls if key[0] == "target"] == expected
        assert self.search_calls.count("target") == (self.phase == "grounded_generation")
        assert ("target", self.phase) not in self.downstream
        assert not any(
            (question, stage) == ("target", self.phase) for question, stage, _ in self.tokens
        )
        assert self.model_cancelled["target", self.phase].is_set() == self.worker_finished.is_set()

    def assert_retained(self, target, queued, executor, progress):
        assert self.started.is_set()
        assert not self.worker_finished.is_set()
        assert not self.finished.is_set()
        assert self.worker_thread != self.loop_thread
        assert self.worker_task is not None
        assert not self.worker_task.done()
        assert self.worker_task.cancelling() == 0
        assert not executor.done()
        assert not target.done.is_set()
        assert not target.cancelled.is_set()
        assert target.result is target.error is None
        assert progress.stage == self.phase
        assert not self.model_finished["target", self.phase].is_set()
        assert self.active == self.peak == 5
        assert self.service._capacity.value == 0
        assert self.service._capacity.statistics().tasks_waiting == 0
        assert self.service._llm_capacity.value == 0
        assert self.service._llm_capacity.statistics().tasks_waiting == 5
        assert self.service._search_capacity.value == 2
        assert self.service._search_capacity.statistics().tasks_waiting == 0
        assert not self.queued_entered.is_set()
        for call in queued:
            assert not call.done.is_set()
            assert (call.question, "query_planning") not in self.model_calls
            frame = _frame_for(call.task, ChatService.chat)
            assert frame.f_locals["progress"].stage == "query_planning_wait"
        assert self.service._clients is self.bundle
        assert self.closed == []
        self.inner.close.assert_not_called()
        self.bundle.openai.close.assert_not_awaited()
        self.bundle.search.close.assert_not_awaited()
        self.assert_target_did_not_escape()

    def assert_idle(self):
        assert self.active == 0
        assert self.peak <= 5
        for semaphore, limit in (
            (self.service._capacity, 10),
            (self.service._search_capacity, 2),
            (self.service._llm_capacity, 5),
        ):
            assert semaphore.value == limit
            assert semaphore.statistics().tasks_waiting == 0
        assert all(task.done() for task in self.executors.values())


async def _heartbeat(loop):
    """A round trip through the event loop while the synchronous worker is blocked."""
    responded = anyio.Event()
    loop.call_soon(responded.set)
    await responded.wait()


@pytest.mark.parametrize("phase", ["planner", "writer"])
@pytest.mark.parametrize(
    "method,worker_fails,cancel_via",
    [
        pytest.param("get_token", False, "scope", id="scope-token-success"),
        pytest.param("get_token_info", True, "scope", id="scope-info-failure"),
        pytest.param("get_token", True, "deadline", id="deadline-token-failure"),
        pytest.param("get_token_info", False, "deadline", id="deadline-info-success"),
        pytest.param("get_token", True, "native", id="native-token-failure"),
        pytest.param("get_token_info", False, "native", id="native-info-success"),
        pytest.param("get_token", False, "disconnect", id="disconnect-token-success"),
        pytest.param("get_token_info", True, "disconnect", id="disconnect-info-failure"),
    ],
)
async def test_workflow_auth_cancellation_joins_cli_before_releasing_capacity(
    configured, bundle, response_factory, monkeypatch, phase, method, worker_fails, cancel_via
):
    rig = AuthWorkflowRig(
        bundle,
        response_factory,
        monkeypatch,
        phase,
        method,
        worker_fails,
        cancel_via == "disconnect",
    )
    assert (
        rig.settings.rag_max_requests,
        rig.settings.rag_search_concurrency,
        rig.settings.rag_llm_concurrency,
        rig.settings.rag_request_timeout_seconds,
        rig.settings.rag_max_retries,
    ) == (10, 2, 5, 120, 0)
    try:
        with anyio.fail_after(_GUARD_SECONDS):
            async with anyio.create_task_group() as tasks:
                try:
                    if cancel_via == "disconnect":
                        target = await tasks.start(AsgiCall("target").run, rig.router)
                    else:
                        target = await tasks.start(WorkflowCall("target").run, rig.service)
                    await rig.started.wait()
                    executor = rig.executors["target", rig.phase]
                    assert executor is not target.task
                    assert executor.cancelling() == 0
                    auth_frame = _frame_for(executor, clients._AsyncCliCredential._run_bounded)
                    rig.worker_task = auth_frame.f_locals["worker"]
                    assert rig.worker_task is not executor
                    worker_frame = _frame_for(rig.worker_task, anyio.to_thread.run_sync)
                    assert worker_frame.f_locals["abandon_on_cancel"] is False
                    request_frame = _frame_for(target.task, ChatService.chat)
                    budget = request_frame.f_locals["budget"]
                    progress = request_frame.f_locals["progress"]
                    stage_frame = _frame_for(executor, ChatService._run_stage)
                    assert stage_frame.f_locals["progress"] is progress
                    assert stage_frame.f_locals["capacity"] is rig.service._llm_capacity
                    assert stage_frame.f_locals["deadline"] == budget.deadline

                    holders = []
                    for index in range(4):
                        question = f"holder-{index}"
                        holders.append(await tasks.start(WorkflowCall(question).run, rig.service))
                        await rig.entered[question, "query_planning"].wait()
                    queued = [
                        await tasks.start(WorkflowCall(f"queued-{index}").run, rig.service)
                        for index in range(5)
                    ]
                    await anyio.wait_all_tasks_blocked()
                    rig.assert_retained(target, queued, executor, progress)

                    if cancel_via == "scope":
                        target.scope.cancel()
                    elif cancel_via == "deadline":
                        # Expire the actual default-120s request scope only after
                        # authentication is definitely in flight; no fake clock.
                        budget.deadline = anyio.current_time()
                    elif cancel_via == "disconnect":
                        target.disconnect.set()
                        await target.disconnect_received.wait()
                    else:
                        assert executor.cancel("offline native cancellation 1")

                    await _heartbeat(rig.loop)
                    await anyio.wait_all_tasks_blocked()
                    # For scope/deadline/disconnect no test code cancelled this
                    # child. The real framework must have used native Task.cancel.
                    assert executor.cancelling() > 0
                    if cancel_via != "native":
                        assert target.task.cancelling() > 0
                    else:
                        assert target.task.cancelling() == 0
                    rig.assert_retained(target, queued, executor, progress)
                    if cancel_via == "deadline":
                        assert budget.cancel_called
                    elif cancel_via == "scope":
                        assert target.scope.cancel_called

                    if cancel_via == "native":
                        for number in (2, 3):
                            previous = executor.cancelling()
                            assert executor.cancel(f"offline native cancellation {number}")
                            await _heartbeat(rig.loop)
                            await anyio.wait_all_tasks_blocked()
                            assert executor.cancelling() > previous
                            rig.assert_retained(target, queued, executor, progress)

                    # No admission escapes while authentication is unfinished,
                    # even though its owning request has already been cancelled.
                    with pytest.raises(BackendError) as rejected:
                        await rig.service.chat("overflow", request_id="overflow")
                    assert (rejected.value.status_code, rejected.value.code) == (429, "server_busy")
                    assert not any(question == "overflow" for question, _ in rig.model_calls)
                    rig.factory.assert_awaited_once_with(rig.settings)

                    rig.release_worker.set()
                    await target.done.wait()
                    await rig.finished.wait()
                    assert rig.worker_task.done()
                    assert not rig.worker_task.cancelled()
                    # Inspect before reading exception(): the production join must
                    # already have consumed the late failure, not leave a warning.
                    assert not rig.worker_task._log_traceback
                    if worker_fails:
                        assert rig.worker_task.exception() is rig.failure
                    else:
                        assert rig.worker_task.result() is rig.token
                    assert target.result is None
                    if cancel_via in ("scope", "native"):
                        assert target.cancelled.is_set()
                        assert target.error is None
                        assert target.scope.cancel_called == (cancel_via == "scope")
                        if cancel_via == "scope":
                            assert target.scope.cancelled_caught
                    else:
                        assert not target.cancelled.is_set()
                        assert isinstance(target.error, BackendError)
                        expected = (
                            (504, "request_timeout")
                            if cancel_via == "deadline"
                            else (499, "request_cancelled")
                        )
                        assert (target.error.status_code, target.error.code) == expected
                        assert "offline CLI" not in target.error.message
                        if cancel_via == "disconnect":
                            assert target.messages == []
                    rig.assert_target_did_not_escape()
                    assert rig.model_finished["target", rig.phase].is_set()

                    # Exactly one waiter can now reuse the target's model slot;
                    # all other holders remain blocked and clients stay borrowed.
                    await rig.queued_entered.wait()
                    await anyio.wait_all_tasks_blocked()
                    assert (
                        len([key for key in rig.model_calls if key[0].startswith("queued-")]) == 1
                    )
                    assert rig.active == 5
                    assert rig.service._capacity.value == 1
                    assert rig.service._llm_capacity.value == 0
                    assert rig.service._llm_capacity.statistics().tasks_waiting == 4
                    assert rig.service._search_capacity.value == 2
                    assert rig.closed == []
                    assert rig.service._clients is rig.bundle
                    rig.release_models.set()
                    for call in [*holders, *queued]:
                        await call.done.wait()
                        call.assert_success()
                finally:
                    # Release BEFORE task-group exit, including on an assertion
                    # failure, so an owned non-abandoned worker can always finish.
                    rig.release_all()
            rig.assert_idle()
            rig.assert_target_did_not_escape()
            expected_auth_calls = 18 + (1 if phase == "planner" else 2)
            operation = getattr(rig.inner, method)
            assert operation.call_count == expected_auth_calls
            assert all(
                call.args == (_SCOPE,) and call.kwargs == rig.token_kwargs
                for call in operation.call_args_list
            )
            other_method = "get_token_info" if method == "get_token" else "get_token"
            getattr(rig.inner, other_method).assert_not_called()
            # Reuse the same clients after every cancellation path, including the
            # actual ASGI endpoint after a disconnect and the real expired scope.
            async with anyio.create_task_group() as tasks:
                if cancel_via == "disconnect":
                    survivor = await tasks.start(AsgiCall("reuse").run, rig.router)
                else:
                    survivor = await tasks.start(WorkflowCall("reuse").run, rig.service)
                await survivor.done.wait()
                survivor.assert_success()
            rig.assert_idle()
            rig.factory.assert_awaited_once_with(rig.settings)
            assert rig.closed == []
    finally:
        rig.release_all()
        with anyio.CancelScope(shield=True), anyio.fail_after(_GUARD_SECONDS):
            if rig.started.is_set():
                await rig.finished.wait()
            if rig.worker_task is not None:
                await asyncio.gather(rig.worker_task, return_exceptions=True)
            await rig.service.close()
            await rig.service.close()
    assert not rig.premature_close
    assert rig.closed == ["search", "openai", "credential"]
    assert rig.close_threads and all(thread != rig.loop_thread for thread in rig.close_threads)
    rig.inner.close.assert_called_once_with()
    rig.bundle.openai.close.assert_awaited_once_with()
    rig.bundle.search.close.assert_awaited_once_with()
    assert rig.service._clients is None
