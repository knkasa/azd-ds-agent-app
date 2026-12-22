import asyncio
import inspect
import json
import threading
from contextlib import AsyncExitStack
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock, call

import anyio
import httpx2
import pytest
from azure.ai.projects import AIProjectClient
from azure.ai.projects.aio import AIProjectClient as AsyncAIProjectClient
from azure.core.credentials import AccessToken, AccessTokenInfo
from azure.core.exceptions import ClientAuthenticationError, HttpResponseError
from azure.core.pipeline.policies import AsyncRetryPolicy
from azure.identity import AzureCliCredential, DefaultAzureCredential, ManagedIdentityCredential
from azure.identity.aio import ManagedIdentityCredential as AsyncManagedIdentityCredential
from openai import APIStatusError, AsyncOpenAI

from src import clients, source_resolution
from src.agent_workflow import planning_request
from src.errors import BackendError
from src.main import create_app
from src.retrieval import generation_request
from src.service import ChatService
from src.settings import Settings


@pytest.fixture
def async_client_resources(monkeypatch):
    closed = []

    def close_callback(name):
        async def close():
            await anyio.lowlevel.checkpoint()
            closed.append(name)

        return AsyncMock(side_effect=close)

    credential = SimpleNamespace(close=close_callback("credential"))
    openai = SimpleNamespace(close=close_callback("openai"))
    project = SimpleNamespace(
        close=close_callback("project"), get_openai_client=Mock(return_value=openai)
    )
    transport = SimpleNamespace(aclose=close_callback("transport"))
    search = SimpleNamespace(close=close_callback("search"))
    pii = SimpleNamespace(check=AsyncMock(return_value=None), close=close_callback("pii"))
    factories = {
        "credential": Mock(return_value=credential),
        "project": Mock(return_value=project),
        "transport": Mock(return_value=transport),
        "openai": project.get_openai_client,
        "search": Mock(return_value=search),
        "pii": Mock(return_value=pii),
    }
    monkeypatch.setattr(clients, "create_async_credential", factories["credential"])
    monkeypatch.setattr("azure.ai.projects.aio.AIProjectClient", factories["project"])
    monkeypatch.setattr(clients, "DefaultAsyncHttpxClient", factories["transport"])
    monkeypatch.setattr(source_resolution, "AsyncSearchClient", factories["search"])
    monkeypatch.setattr(clients, "AsyncPiiClient", factories["pii"])
    return SimpleNamespace(
        credential=credential,
        project=project,
        transport=transport,
        openai=openai,
        search=search,
        pii=pii,
        factories=factories,
        closed=closed,
    )


@pytest.fixture
def blocked_cli_credential(method, worker_fails):
    started = anyio.Event()
    release = threading.Event()
    finished = threading.Event()
    worker_threads = []
    token = (
        AccessToken("offline-token", 3600)
        if method == "get_token"
        else AccessTokenInfo("offline-token", 3600)
    )
    failure = ClientAuthenticationError("offline authentication failure")

    def sdk_cli_work(*scopes, **kwargs):
        worker_threads.append(threading.get_ident())
        anyio.from_thread.run_sync(started.set)
        try:
            # Watchdog only; events determine cancellation/completion ordering.
            assert release.wait(timeout=5), "CLI work was not released"
            if worker_fails:
                raise failure
            return token
        finally:
            finished.set()

    inner = Mock(spec=DefaultAzureCredential)
    getattr(inner, method).side_effect = sdk_cli_work
    try:
        yield SimpleNamespace(
            credential=clients._AsyncCliCredential(inner),
            inner=inner,
            started=started,
            release=release,
            finished=finished,
            worker_threads=worker_threads,
        )
    finally:
        release.set()


@pytest.mark.parametrize(
    "value,expected",
    [
        (None, frozenset()),
        ("", frozenset()),
        (" \t\n ", frozenset()),
        ("docs.test", frozenset({"docs.test"})),
        ("\u00a0docs.test\u00a0", frozenset({"docs.test"})),
        (
            " DOCS.TEST , private.blob.core.windows.net , docs.test ",
            frozenset({"docs.test", "private.blob.core.windows.net"}),
        ),
        (
            "source.blob.core.usgovcloudapi.net,source.blob.core.chinacloudapi.cn",
            frozenset({"source.blob.core.usgovcloudapi.net", "source.blob.core.chinacloudapi.cn"}),
        ),
        ("a-b." + "x" * 63 + ".test", frozenset({"a-b." + "x" * 63 + ".test"})),
        ("xn--bcher-kva.test", frozenset({"xn--bcher-kva.test"})),
        (
            ".".join(["x" * 63] * 3 + ["test" * 15 + "x"]),
            frozenset({".".join(["x" * 63] * 3 + ["test" * 15 + "x"])}),
        ),
    ],
)
def test_citation_hosts_environment_parsing(monkeypatch, value, expected):
    if value is not None:
        monkeypatch.setenv("CITATION_ALLOWED_HOSTS", value)
    settings = Settings()
    assert isinstance(settings.citation_allowed_hosts, frozenset)
    assert settings.citation_allowed_hosts == expected


@pytest.mark.parametrize(
    "invalid",
    [
        "https://docs.test",
        "*.docs.test",
        ".docs.test",
        "docs.test.",
        "docs..test",
        "docs.test/path",
        "docs.test:443",
        "user@docs.test",
        "docs.test?sig=SECRET",
        "docs.test#page=2",
        "docs.test\\path",
        "docs .test",
        "docs\n.test",
        "-docs.test",
        "docs-.test",
        "docs_test.test",
        "b\u00fccher.test",
        "\u212a.test",
        "%64ocs.test",
        "localhost",
        "127.0.0.1",
        "10.0.0.1",
        "169.254.169.254",
        "[::1]",
        "::1",
        "[fd00::1]",
        "127.1",
        "2130706433",
        "0177.0.0.1",
        "0x7f.0.0.1",
        "0x7f.0x1",
        "127.0.0.0x",
        '["docs.test"]',
        "docs.test;other.test",
        ",docs.test",
        "docs.test,",
        "docs.test,,other.test",
        "docs.test, \t ,other.test",
        "x" * 64 + ".test",
        ".".join(["x" * 63] * 3 + ["test" * 15 + "xx"]),
    ],
)
def test_invalid_citation_host_entry_disables_entire_allowlist(monkeypatch, invalid):
    for value in (invalid, "docs.test," + invalid):
        monkeypatch.setenv("CITATION_ALLOWED_HOSTS", value)
        assert Settings().citation_allowed_hosts == frozenset()


def test_citation_hosts_are_explicit_not_derived_or_loaded_from_dotenv(monkeypatch, tmp_path):
    monkeypatch.setenv("AZURE_STORAGE_ACCOUNT_NAME", "private")
    (tmp_path / ".env").write_text("CITATION_ALLOWED_HOSTS=docs.test\n", encoding="utf-8")
    monkeypatch.chdir(tmp_path)
    assert Settings().citation_allowed_hosts == frozenset()


def test_citation_hosts_accept_explicit_immutable_settings():
    settings = Settings(CITATION_ALLOWED_HOSTS=frozenset({" DOCS.TEST "}))
    assert settings.citation_allowed_hosts == frozenset({"docs.test"})


@pytest.mark.parametrize(
    "name,value",
    [
        ("AZURE_AI_PROJECT_ENDPOINT", ""),
        ("AZURE_AI_PROJECT_ENDPOINT", "http://foundry.test/api/projects/test"),
        ("AZURE_AI_PROJECT_ENDPOINT", "https://user:SECRET@foundry.test/api/projects/test"),
        ("AZURE_AI_PROJECT_ENDPOINT", "https://foundry.test/api/projects/test?sig=SECRET"),
        ("AZURE_AI_PROJECT_ENDPOINT", "https://foundry.test/api/projects/test#SECRET"),
        ("AZURE_AI_PROJECT_ENDPOINT", "https://foundry.test/not-a-project"),
        ("AZURE_AI_PROJECT_ENDPOINT", "https://[invalid"),
        ("AZURE_AI_PROJECT_ENDPOINT", "https://foundry.test:bad/api/projects/test"),
        ("AZURE_SEARCH_ENDPOINT", ""),
        ("AZURE_SEARCH_ENDPOINT", "https://evil.test"),
        ("AZURE_SEARCH_INDEX_NAME", ""),
        ("CHAT_MODEL_DEPLOYMENT_NAME", ""),
        ("AZURE_CLIENT_ID", "SECRET"),
        ("AZURE_AI_PROJECTS_CONSOLE_LOGGING", "true"),
        ("AZURE_EXPERIMENTAL_ENABLE_GENAI_TRACING", "true"),
    ],
)
def test_invalid_or_unsafe_config_keeps_liveness(configured, monkeypatch, name, value):
    from fastapi.testclient import TestClient

    monkeypatch.setenv(name, value)
    factory = AsyncMock()
    with TestClient(create_app(client_factory=factory)) as client:
        assert client.get("/health").status_code == 200
        result = client.get("/ready")
        assert result.status_code == 503
        assert "SECRET" not in result.text
    factory.assert_not_called()
    factory.assert_not_awaited()


def test_config_whitespace_and_no_agent_fields_needed(configured, monkeypatch):
    monkeypatch.setenv("AZURE_AI_AGENT_NAME", "invalid/unused")
    monkeypatch.setenv("AZURE_CLIENT_ID", "  00000000-0000-0000-0000-000000000001 ")
    settings = Settings()
    settings.require_chat()
    assert settings.client_id == "00000000-0000-0000-0000-000000000001"
    monkeypatch.delenv("AZURE_SEARCH_INDEX_NAME")
    settings.require_chat()
    with pytest.raises(BackendError):
        Settings().require_chat()


def test_local_credential_is_default_azure_credential_with_only_cli(configured):
    credential = clients.create_credential(Settings())
    try:
        assert isinstance(credential, DefaultAzureCredential)
        assert len(credential.credentials) == 1
        assert isinstance(credential.credentials[0], AzureCliCredential)
    finally:
        credential.close()


def test_user_assigned_identity_is_selected_explicitly(configured, monkeypatch):
    monkeypatch.setenv("AZURE_CLIENT_ID", "00000000-0000-0000-0000-000000000001")
    factory = Mock()
    monkeypatch.setattr(clients, "ManagedIdentityCredential", factory)
    clients.create_credential(Settings())
    factory.assert_called_once_with(client_id="00000000-0000-0000-0000-000000000001")


@pytest.mark.anyio
async def test_async_local_credential_wraps_sync_default_azure_credential_with_only_cli(configured):
    credential = clients.create_async_credential(Settings())
    try:
        assert isinstance(credential, clients._AsyncCliCredential)
        assert isinstance(credential.credential, DefaultAzureCredential)
        assert len(credential.credential.credentials) == 1
        cli = credential.credential.credentials[0]
        assert isinstance(cli, AzureCliCredential)
        assert cli._process_timeout == 10
    finally:
        await credential.close()


def test_async_user_assigned_identity_is_selected_explicitly(configured, monkeypatch):
    monkeypatch.setenv("AZURE_CLIENT_ID", "00000000-0000-0000-0000-000000000001")
    factory = Mock()
    monkeypatch.setattr("azure.identity.aio.ManagedIdentityCredential", factory)
    assert clients.create_async_credential(Settings()) is factory.return_value
    factory.assert_called_once_with(client_id="00000000-0000-0000-0000-000000000001", retry_total=0)


@pytest.mark.parametrize("factory_name", ["create_credential", "create_async_credential"])
def test_local_credential_excludes_unsafe_fallbacks(configured, monkeypatch, factory_name):
    constructor = Mock()
    async_default = Mock(side_effect=AssertionError("Async CLI credentials are forbidden"))
    async_cli = Mock(side_effect=AssertionError("Async CLI credentials are forbidden"))
    monkeypatch.setattr(clients, "DefaultAzureCredential", constructor)
    monkeypatch.setattr("azure.identity.aio.DefaultAzureCredential", async_default)
    monkeypatch.setattr("azure.identity.aio.AzureCliCredential", async_cli)
    credential = getattr(clients, factory_name)(Settings())
    if factory_name == "create_async_credential":
        assert isinstance(credential, clients._AsyncCliCredential)
        credential = credential.credential
    assert credential is constructor.return_value
    constructor.assert_called_once_with(
        exclude_environment_credential=True,
        exclude_workload_identity_credential=True,
        exclude_managed_identity_credential=True,
        exclude_shared_token_cache_credential=True,
        exclude_visual_studio_code_credential=True,
        exclude_cli_credential=False,
        exclude_developer_cli_credential=True,
        exclude_powershell_credential=True,
        exclude_interactive_browser_credential=True,
        exclude_broker_credential=True,
        process_timeout=10,
    )
    async_default.assert_not_called()
    async_cli.assert_not_called()


@pytest.mark.anyio
@pytest.mark.parametrize("method", ["get_token", "get_token_info"])
async def test_async_local_credential_forwards_token_calls_and_closes_off_loop(
    configured, monkeypatch, method
):
    loop_thread = threading.get_ident()
    worker_threads = []
    token = (
        AccessToken("offline-token", 3600)
        if method == "get_token"
        else AccessTokenInfo("offline-token", 3600, token_type="Bearer", refresh_on=1800)
    )

    def provide_token(*scopes, **kwargs):
        worker_threads.append(threading.get_ident())
        return token

    inner = Mock(spec=DefaultAzureCredential)
    operation = getattr(inner, method)
    operation.side_effect = provide_token
    inner.close.side_effect = lambda: worker_threads.append(threading.get_ident())
    monkeypatch.setattr(clients, "DefaultAzureCredential", Mock(return_value=inner))
    credential = clients.create_async_credential(Settings())
    scopes = ("https://search.azure.com/.default", "https://management.azure.com/.default")
    options = {
        "claims": "offline-claims",
        "tenant_id": "00000000-0000-0000-0000-000000000002",
        "enable_cae": True,
    }
    kwargs = options if method == "get_token" else {"options": options}
    try:
        assert await getattr(credential, method)(*scopes, **kwargs) is token
        operation.assert_called_once_with(*scopes, **kwargs)
        other_method = "get_token_info" if method == "get_token" else "get_token"
        getattr(inner, other_method).assert_not_called()
    finally:
        await credential.close()
    inner.close.assert_called_once_with()
    assert len(worker_threads) == 2
    assert all(thread != loop_thread for thread in worker_threads)


@pytest.mark.anyio
@pytest.mark.parametrize("method", ["get_token", "get_token_info"])
async def test_async_local_credential_preserves_authentication_failure(
    configured, monkeypatch, method
):
    inner = Mock(spec=DefaultAzureCredential)
    failure = ClientAuthenticationError("offline authentication failure")
    operation = getattr(inner, method)
    operation.side_effect = failure
    monkeypatch.setattr(clients, "DefaultAzureCredential", Mock(return_value=inner))
    credential = clients.create_async_credential(Settings())
    scope = "https://search.azure.com/.default"
    try:
        with pytest.raises(ClientAuthenticationError) as error:
            await getattr(credential, method)(scope)
        assert error.value is failure
        operation.assert_called_once_with(scope)
        other_method = "get_token_info" if method == "get_token" else "get_token"
        getattr(inner, other_method).assert_not_called()
    finally:
        await credential.close()
    inner.close.assert_called_once_with()


@pytest.mark.anyio
@pytest.mark.parametrize("method", ["get_token", "get_token_info"])
@pytest.mark.parametrize("worker_fails", [False, True])
async def test_async_local_cancellation_waits_for_cli_work_and_retains_stage(
    configured, monkeypatch, method, worker_fails
):
    loop_thread = threading.get_ident()
    worker_threads = []
    work_started = anyio.Event()
    release_work = threading.Event()
    work_finished = threading.Event()
    request_finished = anyio.Event()
    cancellation_observed = anyio.Event()
    loop_responded = anyio.Event()
    stage = anyio.Semaphore(1)
    escaped_tokens = []
    token = (
        AccessToken("offline-token", 3600)
        if method == "get_token"
        else AccessTokenInfo("offline-token", 3600)
    )

    def sdk_cli_work(*scopes, **kwargs):
        # Model the SDK-owned subprocess lifetime without invoking Azure CLI.
        worker_threads.append(threading.get_ident())
        anyio.from_thread.run_sync(work_started.set)
        try:
            # A watchdog only: all test ordering uses events, not elapsed time.
            assert release_work.wait(timeout=5), "CLI work was not released"
            if worker_fails:
                raise ClientAuthenticationError("offline authentication failure")
            return token
        finally:
            work_finished.set()

    inner = Mock(spec=DefaultAzureCredential)
    operation = getattr(inner, method)
    operation.side_effect = sdk_cli_work
    monkeypatch.setattr(clients, "DefaultAzureCredential", Mock(return_value=inner))
    credential = clients.create_async_credential(Settings())
    cancelled = anyio.get_cancelled_exc_class()

    async def acquire_token(*, task_status=anyio.TASK_STATUS_IGNORED):
        try:
            with anyio.CancelScope() as scope:
                async with stage:
                    task_status.started(scope)
                    try:
                        escaped_tokens.append(
                            await getattr(credential, method)("https://search.azure.com/.default")
                        )
                    except cancelled:
                        cancellation_observed.set()
                        raise
        finally:
            request_finished.set()

    async def respond_on_loop():
        await anyio.lowlevel.checkpoint()
        loop_responded.set()

    try:
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tasks:
                scope = await tasks.start(acquire_token)
                try:
                    await work_started.wait()
                    assert len(worker_threads) == 1
                    assert worker_threads[0] != loop_thread
                    assert stage.value == 0
                    scope.cancel()
                    tasks.start_soon(respond_on_loop)
                    await loop_responded.wait()
                    await anyio.wait_all_tasks_blocked()
                    assert not work_finished.is_set()
                    assert not cancellation_observed.is_set()
                    assert not request_finished.is_set()
                    assert stage.value == 0
                    assert escaped_tokens == []
                finally:
                    release_work.set()
                await request_finished.wait()
            assert work_finished.is_set()
            assert cancellation_observed.is_set()
            assert scope.cancelled_caught
            assert stage.value == 1
            assert escaped_tokens == []
        operation.assert_called_once_with("https://search.azure.com/.default")
    finally:
        release_work.set()
        with anyio.CancelScope(shield=True):
            await credential.close()
    inner.close.assert_called_once_with()


@pytest.mark.anyio
@pytest.mark.parametrize("method", ["get_token", "get_token_info"])
@pytest.mark.parametrize("worker_fails", [False, True])
@pytest.mark.parametrize("cancel_count", [1, 3])
async def test_native_cancellation_waits_for_cli_work_and_retains_stage(
    blocked_cli_credential, method, worker_fails, cancel_count
):
    work = blocked_cli_credential
    stage = anyio.Semaphore(1)
    cancellation_observed = anyio.Event()
    request_finished = anyio.Event()
    escaped_tokens = []
    finished_before_release = []
    scopes = ("https://search.azure.com/.default", "https://management.azure.com/.default")
    options = {"claims": "offline-claims", "enable_cae": True}
    kwargs = options if method == "get_token" else {"options": options}

    async def acquire_token():
        try:
            async with stage:
                try:
                    escaped_tokens.append(await getattr(work.credential, method)(*scopes, **kwargs))
                except asyncio.CancelledError:
                    cancellation_observed.set()
                    raise
                finally:
                    finished_before_release.append(work.finished.is_set())
        finally:
            request_finished.set()

    loop = asyncio.get_running_loop()
    task = loop.create_task(acquire_token())
    try:
        with anyio.fail_after(5):
            try:
                await work.started.wait()
                assert len(work.worker_threads) == 1
                assert work.worker_threads[0] != threading.get_ident()
                for _ in range(cancel_count):
                    assert task.cancel()
                    loop_responded = anyio.Event()
                    # FIFO loop callback: the cancelled task runs before this
                    # event wakes the controller, without timing-based sleeps.
                    loop.call_soon(loop_responded.set)
                    await loop_responded.wait()
                    assert not work.finished.is_set()
                    assert not cancellation_observed.is_set()
                    assert not request_finished.is_set()
                    assert not task.done()
                    assert stage.value == 0
                    assert escaped_tokens == []
            finally:
                work.release.set()
            with pytest.raises(asyncio.CancelledError):
                await task
            assert task.cancelled()
            assert task.cancelling() == cancel_count  # No uncancel() suppression.
            assert work.finished.is_set()
            assert cancellation_observed.is_set()
            assert request_finished.is_set()
            assert finished_before_release == [True]
            assert stage.value == 1
            assert escaped_tokens == []
        getattr(work.inner, method).assert_called_once_with(*scopes, **kwargs)
        other_method = "get_token_info" if method == "get_token" else "get_token"
        getattr(work.inner, other_method).assert_not_called()
    finally:
        work.release.set()
        with anyio.CancelScope(shield=True):
            await asyncio.gather(task, return_exceptions=True)
            await work.credential.close()
    work.inner.close.assert_called_once_with()


@pytest.mark.anyio
@pytest.mark.parametrize("method", ["get_token", "get_token_info"])
@pytest.mark.parametrize("worker_fails", [False, True])
async def test_native_cli_cancellation_retains_request_and_detector_slots(
    configured, monkeypatch, bundle, blocked_cli_credential, method, worker_fails
):
    work = blocked_cli_credential
    settings = Settings(RAG_MAX_REQUESTS=1, RAG_SEARCH_CONCURRENCY=1, RAG_MAX_RETRIES=0)
    pii = clients.AsyncPiiClient(settings, work.credential)
    bundle.pii = pii
    service = ChatService(settings, AsyncMock(return_value=bundle))
    escaped_tokens = []
    releases = []
    cancellation_observed = anyio.Event()
    request_finished = anyio.Event()
    scope = "https://cognitiveservices.azure.com/.default"

    async def acquire_pii_token():
        # Exercise either credential entry point behind the real detector's
        # token boundary; no HTTP transport can run until this returns.
        token = await getattr(work.credential, method)(scope)
        escaped_tokens.append(token)
        return token.token

    monkeypatch.setattr(pii, "_token", acquire_pii_token)
    http = Mock(side_effect=AssertionError("HTTP after cancellation is forbidden"))
    monkeypatch.setattr(pii._session, "stream", http)

    capacity_type = type(service._capacity)
    release = capacity_type.release

    def checked_release(capacity):
        if capacity is service._pii_capacity:
            releases.append(("detector", work.finished.is_set()))
        elif capacity is service._capacity:
            releases.append(("request", work.finished.is_set()))
        release(capacity)

    # AnyIO semaphore instances have read-only method slots; observe the class
    # method and filter by identity without replacing the real service gates.
    monkeypatch.setattr(capacity_type, "release", checked_release)

    async def chat():
        try:
            await service.chat("offline question")
        except asyncio.CancelledError:
            cancellation_observed.set()
            raise
        finally:
            request_finished.set()

    loop = asyncio.get_running_loop()
    task = loop.create_task(chat())
    try:
        with anyio.fail_after(5):
            try:
                await work.started.wait()
                for _ in range(3):
                    assert task.cancel()
                    loop_responded = anyio.Event()
                    loop.call_soon(loop_responded.set)
                    await loop_responded.wait()
                    assert not work.finished.is_set()
                    assert not cancellation_observed.is_set()
                    assert not request_finished.is_set()
                    assert not task.done()
                    assert service._capacity.value == 0
                    assert service._pii_capacity.value == 0
                    assert releases == []
                    assert escaped_tokens == []
                    http.assert_not_called()
                    bundle.search.search.assert_not_called()
                    bundle.openai.responses.create.assert_not_called()
            finally:
                work.release.set()
            with pytest.raises(asyncio.CancelledError):
                await task
            assert task.cancelled()
            assert task.cancelling() == 3
            assert work.finished.is_set()
            assert cancellation_observed.is_set()
            assert request_finished.is_set()
            assert releases == [("detector", True), ("request", True)]
            assert service._capacity.value == 1
            assert service._pii_capacity.value == 1
            assert escaped_tokens == []
            http.assert_not_called()
            bundle.search.search.assert_not_called()
            bundle.openai.responses.create.assert_not_called()
        getattr(work.inner, method).assert_called_once_with(scope)
    finally:
        work.release.set()
        with anyio.CancelScope(shield=True):
            await asyncio.gather(task, return_exceptions=True)
            await service.close()
            await pii.close()
            await work.credential.close()
    work.inner.close.assert_called_once_with()


@pytest.mark.anyio
async def test_async_managed_identity_has_effective_zero_retry_policy(configured, monkeypatch):
    forbidden_token = AsyncMock(side_effect=AssertionError("Token acquisition is forbidden"))
    monkeypatch.setattr(AsyncManagedIdentityCredential, "get_token", forbidden_token)
    monkeypatch.setattr(AsyncManagedIdentityCredential, "get_token_info", forbidden_token)
    credential = clients.create_async_credential(
        Settings(AZURE_CLIENT_ID="00000000-0000-0000-0000-000000000001")
    )
    try:
        assert isinstance(credential, AsyncManagedIdentityCredential)
        # Inspect the installed SDK's actual pipeline, not constructor arguments.
        policies = [
            getattr(runner, "_policy", runner)
            for runner in credential._credential._client._pipeline._impl_policies
        ]
        retry_policies = [policy for policy in policies if isinstance(policy, AsyncRetryPolicy)]
        assert len(retry_policies) == 1
        assert retry_policies[0].total_retries == 0
    finally:
        await credential.close()
    forbidden_token.assert_not_called()
    forbidden_token.assert_not_awaited()


@pytest.mark.anyio
async def test_client_options_and_owned_cleanup(configured, async_client_resources):
    resources = async_client_resources
    settings = Settings()
    bundle = await clients.create_clients(settings)
    try:
        assert bundle.openai is resources.openai
        assert bundle.search is resources.search
        assert bundle.pii is resources.pii
        assert resources.closed == []
        resources.factories["credential"].assert_called_once_with(settings)
        resources.factories["project"].assert_called_once_with(
            endpoint=settings.project_endpoint,
            credential=resources.credential,
            connection_timeout=120.0,
            read_timeout=120.0,
            retry_total=0,
            logging_enable=False,
        )
        resources.factories["transport"].assert_called_once_with(
            timeout=120.0, follow_redirects=False
        )
        resources.project.get_openai_client.assert_called_once_with(
            timeout=120.0, max_retries=0, http_client=resources.transport
        )
        resources.factories["search"].assert_called_once_with(settings, resources.credential)
        resources.factories["pii"].assert_called_once_with(settings, resources.credential)
    finally:
        await bundle.close()
        await bundle.close()
    resources.pii.close.assert_awaited_once_with()
    resources.search.close.assert_awaited_once_with()
    resources.openai.close.assert_awaited_once_with()
    resources.transport.aclose.assert_awaited_once_with()
    resources.project.close.assert_awaited_once_with()
    resources.credential.close.assert_awaited_once_with()
    assert resources.closed == ["pii", "search", "openai", "transport", "project", "credential"]


@pytest.mark.anyio
@pytest.mark.parametrize("client_id", ["", "00000000-0000-0000-0000-000000000001"])
async def test_real_sdk_offline_client_has_effective_limits(configured, monkeypatch, client_id):
    # Constructs real installed SDK clients, without acquiring a token or sending HTTP.
    sync_get_token = Mock(side_effect=AssertionError("Token acquisition is forbidden"))
    async_get_token = AsyncMock(side_effect=AssertionError("Token acquisition is forbidden"))
    for method in ("get_token", "get_token_info"):
        monkeypatch.setattr(DefaultAzureCredential, method, sync_get_token)
        monkeypatch.setattr(AsyncManagedIdentityCredential, method, async_get_token)
    bundle = await clients.create_clients(Settings(AZURE_CLIENT_ID=client_id))
    try:
        assert isinstance(bundle.openai, AsyncOpenAI)
        assert bundle.openai.max_retries == 0
        # OpenAI preserves a scalar timeout; the transport receives per-phase limits.
        assert bundle.openai.timeout == 120.0
        transport = bundle.openai._client
        assert transport.timeout == httpx2.Timeout(120.0)
        assert transport.follow_redirects is False
        assert not transport.is_closed
        assert not bundle.search._session.is_closed
        assert bundle.search._session.follow_redirects is False
        assert isinstance(bundle.pii, clients.AsyncPiiClient)
        assert isinstance(bundle.pii._session, httpx2.AsyncClient)
        assert not bundle.pii._session.is_closed
        assert bundle.pii._session.trust_env is False
        assert bundle.pii._session.follow_redirects is False
    finally:
        await bundle.close()
        await bundle.close()
    assert bundle.openai.is_closed()
    assert bundle.search._session.is_closed
    assert bundle.pii._session.is_closed
    sync_get_token.assert_not_called()
    async_get_token.assert_not_called()
    async_get_token.assert_not_awaited()


@pytest.mark.anyio
@pytest.mark.parametrize(
    "stage,expected_closed",
    [
        ("credential", []),
        ("project", ["credential"]),
        ("transport", ["project", "credential"]),
        ("openai", ["transport", "project", "credential"]),
        ("search", ["openai", "transport", "project", "credential"]),
        ("pii", ["search", "openai", "transport", "project", "credential"]),
    ],
)
async def test_partial_initialization_cleans_all_owned_resources(
    configured, async_client_resources, stage, expected_closed
):
    resources = async_client_resources
    failure = RuntimeError("SECRET")
    resources.factories[stage].side_effect = failure
    with pytest.raises(RuntimeError) as error:
        await clients.create_clients(Settings())
    assert error.value is failure
    assert resources.closed == expected_closed
    for name in ("credential", "project", "transport", "openai", "search", "pii"):
        resource = getattr(resources, name)
        close = resource.aclose if name == "transport" else resource.close
        if name in expected_closed:
            close.assert_awaited_once_with()
        else:
            close.assert_not_called()
    later_stages = list(resources.factories)[list(resources.factories).index(stage) + 1 :]
    for name in later_stages:
        resources.factories[name].assert_not_called()


@pytest.mark.anyio
async def test_invalid_configuration_creates_no_clients(async_client_resources):
    with pytest.raises(BackendError) as error:
        await clients.create_clients(Settings(AZURE_AI_PROJECT_ENDPOINT=""))
    assert error.value.code == "configuration_unavailable"
    for factory in async_client_resources.factories.values():
        factory.assert_not_called()
    assert async_client_resources.closed == []


@pytest.mark.anyio
@pytest.mark.parametrize(
    "stage,expected_closed",
    [
        ("search", ["openai", "transport", "project", "credential"]),
        ("pii", ["search", "openai", "transport", "project", "credential"]),
    ],
)
async def test_partial_initialization_cleanup_is_shielded_on_cancellation(
    configured, async_client_resources, stage, expected_closed
):
    resources = async_client_resources
    cancelled = anyio.get_cancelled_exc_class()
    failure = cancelled()
    resources.factories[stage].side_effect = failure
    with anyio.CancelScope() as scope:
        scope.cancel()
        with pytest.raises(cancelled) as error:
            await clients.create_clients(Settings())
    assert error.value is failure
    assert resources.closed == expected_closed
    resources.openai.close.assert_awaited_once_with()
    resources.transport.aclose.assert_awaited_once_with()
    resources.project.close.assert_awaited_once_with()
    resources.credential.close.assert_awaited_once_with()
    if stage == "pii":
        resources.search.close.assert_awaited_once_with()
    else:
        resources.search.close.assert_not_called()
        resources.factories["pii"].assert_not_called()
    resources.pii.close.assert_not_called()


@pytest.mark.anyio
@pytest.mark.parametrize("cancelled", [False, True])
async def test_cleanup_continues_after_a_close_fails(cancelled):
    stack = AsyncExitStack()

    async def checkpoint():
        await anyio.lowlevel.checkpoint()

    first = AsyncMock(side_effect=checkpoint)
    last = AsyncMock(side_effect=RuntimeError("SECRET"))
    stack.push_async_callback(first)
    stack.push_async_callback(last)
    bundle = clients.ClientBundle(Mock(), Mock(), stack, pii=Mock(spec=clients.AsyncPiiClient))
    with anyio.CancelScope() as scope:
        if cancelled:
            scope.cancel()
        await bundle.close()
    await bundle.close()
    first.assert_awaited_once_with()
    last.assert_awaited_once_with()


def test_project_limits_are_explicit(configured, monkeypatch):
    constructor = Mock()
    credential = Mock()
    monkeypatch.setattr(clients, "AIProjectClient", constructor)
    settings = Settings()
    clients.create_project(settings, credential)
    constructor.assert_called_once_with(
        endpoint=settings.project_endpoint,
        credential=credential,
        connection_timeout=120.0,
        read_timeout=120.0,
        retry_total=0,
        logging_enable=False,
    )


@pytest.mark.anyio
async def test_service_clients_are_lazy_and_reused(configured, bundle):
    factory = AsyncMock(return_value=bundle)
    settings = Settings(RAG_MAX_RETRIES=0)
    service = ChatService(settings, factory)
    factory.assert_not_called()
    await service.close()
    factory.assert_not_awaited()
    bundle.close.assert_not_awaited()
    try:
        for _ in range(2):
            assert (await service.chat("q"))[0] == "An answer[0:0†source]"
        factory.assert_awaited_once_with(settings)
        assert bundle.search.search.await_count == 2
        assert bundle.openai.responses.create.await_count == 4
        assert [
            args.kwargs["text"]["format"]["name"]
            for args in bundle.openai.responses.create.await_args_list
        ] == ["search_plan", "grounded_answer"] * 2
    finally:
        await service.close()
        await service.close()
    bundle.close.assert_awaited_once_with()


@pytest.mark.anyio
async def test_failure_releases_capacity_and_allows_retry(configured, bundle):
    factory = AsyncMock(side_effect=[RuntimeError("SECRET"), bundle])
    settings = Settings(RAG_MAX_REQUESTS=1, RAG_MAX_RETRIES=0)
    service = ChatService(settings, factory)
    try:
        with pytest.raises(BackendError) as error:
            await service.chat("q")
        assert error.value.status_code == 503
        assert error.value.code == "configuration_unavailable"
        assert "SECRET" not in str(error.value)
        for _ in range(5):
            assert (await service.chat("q"))[0] == "An answer[0:0†source]"
        assert factory.await_args_list == [call(settings), call(settings)]
        assert bundle.search.search.await_count == 5
        assert bundle.openai.responses.create.await_count == 10
    finally:
        await service.close()
    bundle.close.assert_awaited_once_with()


@pytest.mark.anyio
async def test_service_close_clears_clients_even_if_cleanup_fails(configured, bundle):
    bundle.close.side_effect = RuntimeError("SECRET")
    service = ChatService(Settings(RAG_MAX_RETRIES=0), AsyncMock(return_value=bundle))
    try:
        await service.chat("q")
    finally:
        await service.close()
        await service.close()
    bundle.close.assert_awaited_once_with()


@pytest.mark.anyio
@pytest.mark.parametrize("stage", ["query_planning", "grounded_generation"])
async def test_authentication_errors_are_503(configured, bundle, response_factory, stage):
    failure = ClientAuthenticationError("SECRET")
    bundle.openai.responses.create.side_effect = (
        [failure]
        if stage == "query_planning"
        else [response_factory(text='{"search_query":"q"}'), failure]
    )
    service = ChatService(Settings(RAG_MAX_RETRIES=0), AsyncMock(return_value=bundle))
    try:
        with pytest.raises(BackendError) as error:
            await service.chat("q")
        assert error.value.status_code == 503
        assert error.value.code == "service_unavailable"
        assert "SECRET" not in str(error.value)
        assert bundle.openai.responses.create.await_count == (1 if stage == "query_planning" else 2)
        if stage == "query_planning":
            bundle.search.search.assert_not_awaited()
        else:
            bundle.search.search.assert_awaited_once()
    finally:
        await service.close()


@pytest.mark.anyio
@pytest.mark.parametrize("stage", ["search", "query_planning", "grounded_generation"])
@pytest.mark.parametrize(
    "status,expected,code",
    [
        (401, 503, "service_unavailable"),
        (403, 503, "service_unavailable"),
        (408, 504, "upstream_timeout"),
        (429, 503, "upstream_throttled"),
        (500, 502, "upstream_failure"),
        (502, 502, "upstream_failure"),
        (503, 503, "service_unavailable"),
        (504, 504, "upstream_timeout"),
    ],
)
async def test_azure_core_error_mapping(
    configured, bundle, response_factory, stage, status, expected, code
):
    error = HttpResponseError("SECRET")
    error.status_code = status
    operation = bundle.search.search if stage == "search" else bundle.openai.responses.create
    operation.side_effect = (
        [response_factory(text='{"search_query":"q"}'), error]
        if stage == "grounded_generation"
        else error
    )
    service = ChatService(Settings(RAG_MAX_RETRIES=0), AsyncMock(return_value=bundle))
    try:
        with pytest.raises(BackendError) as translated:
            await service.chat("q")
        assert translated.value.status_code == expected
        assert translated.value.code == code
        assert "SECRET" not in str(translated.value)
        if stage == "grounded_generation":
            assert operation.await_count == 2
        else:
            operation.assert_awaited_once()
        if stage == "search":
            bundle.openai.responses.create.assert_awaited_once()
            assert (
                bundle.openai.responses.create.await_args.kwargs["text"]["format"]["name"]
                == "search_plan"
            )
        elif stage == "query_planning":
            bundle.search.search.assert_not_awaited()
        else:
            bundle.search.search.assert_awaited_once()
    finally:
        await service.close()


@pytest.mark.anyio
@pytest.mark.parametrize("stage", ["query_planning", "grounded_generation"])
@pytest.mark.parametrize(
    "status,expected,code",
    [
        (429, 503, "upstream_throttled"),
        (500, 502, "upstream_failure"),
        (504, 504, "upstream_timeout"),
    ],
)
async def test_openai_error_mapping(
    configured, bundle, response_factory, stage, status, expected, code
):
    response = httpx2.Response(status, request=httpx2.Request("POST", "https://foundry.test"))
    failure = APIStatusError("SECRET", response=response, body={})
    bundle.openai.responses.create.side_effect = (
        [failure]
        if stage == "query_planning"
        else [response_factory(text='{"search_query":"q"}'), failure]
    )
    service = ChatService(Settings(RAG_MAX_RETRIES=0), AsyncMock(return_value=bundle))
    try:
        with pytest.raises(BackendError) as translated:
            await service.chat("q")
        assert translated.value.status_code == expected
        assert translated.value.code == code
        assert "SECRET" not in str(translated.value)
        assert bundle.openai.responses.create.await_count == (1 if stage == "query_planning" else 2)
        if stage == "query_planning":
            bundle.search.search.assert_not_awaited()
        else:
            bundle.search.search.assert_awaited_once()
    finally:
        await service.close()


@pytest.mark.anyio
async def test_installed_sdk_signatures_are_supported(configured):
    from importlib.metadata import version

    assert version("azure-ai-projects") == "2.8.0"
    assert version("openai") == "3.31.0"
    with (
        ManagedIdentityCredential(client_id="00000000-0000-0000-0000-000000000001") as credential,
        AIProjectClient(endpoint=Settings().project_endpoint, credential=credential) as project,
    ):
        parameters = inspect.signature(project.get_openai_client).parameters
        assert "kwargs" in parameters

    async with (
        AsyncManagedIdentityCredential(
            client_id="00000000-0000-0000-0000-000000000001"
        ) as credential,
        AsyncAIProjectClient(
            endpoint=Settings().project_endpoint, credential=credential
        ) as project,
    ):
        parameters = inspect.signature(project.get_openai_client).parameters
        assert "kwargs" in parameters
        assert not inspect.iscoroutinefunction(project.get_openai_client)


@pytest.mark.anyio
async def test_service_passes_remaining_timeout_to_all_three_stages(configured, bundle):
    rows = bundle.search.search.return_value

    async def search(query, *, timeout):
        # Windows monotonic clocks can tick coarser than 10ms.
        await anyio.sleep(0.05)
        return rows

    bundle.search.search.side_effect = search
    service = ChatService(
        Settings(RAG_MAX_RETRIES=0, RAG_REQUEST_TIMEOUT_SECONDS=10),
        AsyncMock(return_value=bundle),
    )
    try:
        await service.chat("q")
        assert bundle.openai.responses.create.await_count == 2
        bundle.search.search.assert_awaited_once()
        planner_call, writer_call = bundle.openai.responses.create.await_args_list
        assert planner_call.kwargs["text"]["format"]["name"] == "search_plan"
        assert writer_call.kwargs["text"]["format"]["name"] == "grounded_answer"
        planner_timeout = planner_call.kwargs["timeout"]
        search_timeout = bundle.search.search.await_args.kwargs["timeout"]
        generation_timeout = writer_call.kwargs["timeout"]
        assert 0 < generation_timeout < search_timeout <= planner_timeout <= 10
    finally:
        await service.close()


@pytest.mark.anyio
@pytest.mark.parametrize("category", [None, "ガバナンス", "人事・労務", "システム"])
async def test_real_openai_serialization_on_mock_transport(configured, bundle, category):
    sent = []
    model_timeouts = []

    async def respond(request):
        timeouts = request.extensions["timeout"]
        assert set(timeouts) == {"connect", "read", "write", "pool"}
        assert len(set(timeouts.values())) == 1
        assert all(0 < timeout <= 120 for timeout in timeouts.values())
        payload = json.loads(request.content)
        assert "timeout" not in payload
        if payload["text"]["format"]["name"] == "search_plan":
            assert sent == []
            bundle.search.search.assert_not_awaited()
        else:
            assert payload["text"]["format"]["name"] == "grounded_answer"
            assert len(sent) == 1
            bundle.search.search.assert_awaited_once()
            search_timeout = bundle.search.search.await_args.kwargs["timeout"]
            assert all(0 < timeout <= search_timeout <= 120 for timeout in timeouts.values())
        sent.append(payload)
        model_timeouts.append(timeouts["read"])
        return httpx2.Response(
            200,
            json={
                "id": "resp_test",
                "object": "response",
                "created_at": 1,
                "status": "completed",
                "model": "test-model",
                "parallel_tool_calls": True,
                "tools": [],
                "output": [
                    {
                        "type": "message",
                        "id": "msg_test",
                        "role": "assistant",
                        "status": "completed",
                        "content": [
                            {
                                "type": "output_text",
                                "text": json.dumps(
                                    {"search_query": "Question"}
                                    if sent[-1]["text"]["format"]["name"] == "search_plan"
                                    else {"sections": [{"text": "Test answer", "source_ids": [0]}]}
                                ),
                                "annotations": [],
                            }
                        ],
                    }
                ],
            },
        )

    async with (
        httpx2.AsyncClient(transport=httpx2.MockTransport(respond)) as transport,
        AsyncOpenAI(
            api_key="offline-test-only",
            http_client=transport,
            base_url="https://foundry.test/openai/v1",
            max_retries=0,
            timeout=120,
        ) as openai,
    ):
        bundle.openai = openai
        settings = Settings(RAG_MAX_RETRIES=0)
        factory = AsyncMock(return_value=bundle)
        service = ChatService(settings, factory)
        try:
            answer, sources = await service.chat("Question", category=category)
            factory.assert_awaited_once_with(settings)
        finally:
            await service.close()
    assert answer == "Test answer[0:0†source]"
    assert sources[0].url == "https://docs.test/a.pdf#page=2"
    assert sent == [
        planning_request("Question", category, settings),
        generation_request("Question", bundle.search.search.return_value, settings),
    ]
    assert all("timeout" not in payload for payload in sent)
    bundle.search.search.assert_awaited_once()
    bundle.close.assert_awaited_once_with()
    planner_timeout, writer_timeout = model_timeouts
    search_timeout = bundle.search.search.await_args.kwargs["timeout"]
    assert 0 < writer_timeout <= search_timeout <= planner_timeout <= 120
    query = bundle.search.search.await_args.args[0]
    assert query["search"] == "Question"
    assert query["vectorQueries"][0]["text"] == "Question"
