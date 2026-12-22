"""Keyless clients: cancellable async chat, independent synchronous PDF access."""

import asyncio
from collections.abc import Callable
from contextlib import AsyncExitStack, asynccontextmanager

import anyio
from azure.ai.projects import AIProjectClient
from azure.core.credentials import TokenCredential
from azure.identity import DefaultAzureCredential, ManagedIdentityCredential
from openai import AsyncOpenAI, DefaultAsyncHttpxClient

from .input_guardrail import AsyncPiiClient
from .logging_config import log_event
from .settings import MAX_RETRIES, UPSTREAM_TIMEOUT_SECONDS, Settings

type Credential = DefaultAzureCredential | ManagedIdentityCredential


def create_credential(settings: Settings) -> Credential:
    if settings.client_id:
        return ManagedIdentityCredential(client_id=settings.client_id)
    # Keep DefaultAzureCredential but permit Azure CLI only: no environment secrets,
    # interactive browser, managed-identity probe, shared cache or other dev tools.
    return DefaultAzureCredential(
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


def create_project(settings: Settings, credential: TokenCredential) -> AIProjectClient:
    return AIProjectClient(
        endpoint=settings.project_endpoint,
        credential=credential,
        connection_timeout=UPSTREAM_TIMEOUT_SECONDS,
        read_timeout=UPSTREAM_TIMEOUT_SECONDS,
        retry_total=MAX_RETRIES,
        logging_enable=False,
    )


class ClientBundle:
    def __init__(
        self, openai: AsyncOpenAI, search, stack: AsyncExitStack, *, pii: AsyncPiiClient
    ) -> None:
        self.openai = openai
        self.search = search
        self.pii = pii
        self._stack = stack

    async def close(self) -> None:
        try:
            with anyio.CancelScope(shield=True):
                await self._stack.aclose()
        except Exception:
            # ExitStack still attempts every registered close, even if one fails.
            log_event("client_cleanup_failed")


class _AsyncCliCredential:
    """The CLI SDK owns a bounded subprocess, which cannot safely be abandoned.

    Its async variant can orphan subprocesses on cancellation (and on Windows
    selector loops falls back to blocking I/O). Keep the existing CLI-only chain
    off the event loop, and retain the stage slot until its 10s subprocess exits.
    HTTP requests remain natively cancellable. This cleanup fits the response margin.
    """

    def __init__(self, credential):
        self.credential = credential

    async def _run_bounded[T](self, operation: Callable[[], T]) -> T:
        # Framework executors use native Task.cancel(), which can abandon even
        # an AnyIO worker marked abandon_on_cancel=False. Shield the worker task,
        # then join it before propagating either scope or native cancellation.
        worker = asyncio.create_task(anyio.to_thread.run_sync(operation, abandon_on_cancel=False))
        try:
            return await asyncio.shield(worker)
        except asyncio.CancelledError:
            with anyio.CancelScope(shield=True):
                while not worker.done():
                    try:
                        await asyncio.shield(worker)
                    except asyncio.CancelledError:
                        # Repeated native cancellation must not release ownership.
                        continue
                    except Exception:
                        break
                if not worker.cancelled():
                    worker.exception()  # Retrieve a late failure; cancellation wins.
            raise
        finally:
            # Deferred cancellation must win even if the bounded CLI worker failed.
            await anyio.lowlevel.checkpoint()

    async def get_token(self, *scopes, **kwargs):
        return await self._run_bounded(lambda: self.credential.get_token(*scopes, **kwargs))

    async def get_token_info(self, *scopes, **kwargs):
        return await self._run_bounded(lambda: self.credential.get_token_info(*scopes, **kwargs))

    async def close(self):
        await anyio.to_thread.run_sync(self.credential.close)


def create_async_credential(settings: Settings):
    from azure.identity.aio import ManagedIdentityCredential as AsyncManagedIdentityCredential

    if settings.client_id:
        return AsyncManagedIdentityCredential(client_id=settings.client_id, retry_total=0)
    return _AsyncCliCredential(create_credential(settings))


async def create_clients(settings: Settings) -> ClientBundle:
    from azure.ai.projects.aio import AIProjectClient as AsyncAIProjectClient

    settings.require_chat()
    stack = AsyncExitStack()
    try:
        credential = create_async_credential(settings)
        stack.push_async_callback(credential.close)
        project = AsyncAIProjectClient(
            endpoint=settings.project_endpoint,
            credential=credential,
            connection_timeout=UPSTREAM_TIMEOUT_SECONDS,
            read_timeout=UPSTREAM_TIMEOUT_SECONDS,
            retry_total=0,
            logging_enable=False,
        )
        stack.push_async_callback(project.close)
        transport = DefaultAsyncHttpxClient(
            timeout=UPSTREAM_TIMEOUT_SECONDS, follow_redirects=False
        )
        stack.push_async_callback(transport.aclose)
        openai = project.get_openai_client(
            timeout=UPSTREAM_TIMEOUT_SECONDS,
            max_retries=0,
            http_client=transport,
        )
        stack.push_async_callback(openai.close)
        from .source_resolution import AsyncSearchClient

        search = AsyncSearchClient(settings, credential)
        stack.push_async_callback(search.close)
        pii = AsyncPiiClient(settings, credential)
        stack.push_async_callback(pii.close)
        return ClientBundle(openai, search, stack.pop_all(), pii=pii)
    except BaseException:
        with anyio.CancelScope(shield=True):
            await stack.aclose()
        raise


@asynccontextmanager
async def service_model_client(settings: Settings):
    """Independent, keyless model access: shopping needs neither Search nor PDF storage."""
    from agent_framework.openai import OpenAIChatClient
    from azure.ai.projects.aio import AIProjectClient as AsyncAIProjectClient

    settings.require_project()
    if not settings.model_deployment_name:
        from .errors import configuration_error

        raise configuration_error()
    async with AsyncExitStack() as stack:
        credential = create_async_credential(settings)
        stack.push_async_callback(credential.close)
        project = AsyncAIProjectClient(
            endpoint=settings.project_endpoint,
            credential=credential,
            retry_total=0,
            logging_enable=False,
        )
        stack.push_async_callback(project.close)
        transport = DefaultAsyncHttpxClient(
            timeout=settings.rag_request_timeout_seconds, follow_redirects=False
        )
        stack.push_async_callback(transport.aclose)
        openai = project.get_openai_client(
            timeout=settings.rag_request_timeout_seconds,
            max_retries=0,
            http_client=transport,
        )
        stack.push_async_callback(openai.close)
        yield OpenAIChatClient(
            model=settings.model_deployment_name,
            async_client=openai,
            function_invocation_configuration={
                "max_iterations": 6,
                "max_function_calls": 12,
                "max_duration_seconds": settings.rag_request_timeout_seconds,
                "allow_concurrent_invocation": False,
            },
        )
