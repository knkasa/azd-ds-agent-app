"""Per-process bounded async RAG pipeline with one deadline and owned retries."""

import math
import random
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from datetime import UTC, datetime
from email.utils import parsedate_to_datetime

import anyio
import httpx2
from azure.core.exceptions import ServiceRequestError, ServiceResponseError
from openai import APIConnectionError

from .agent_workflow import PlannerWriterWorkflow
from .category_service import validate_category
from .clients import ClientBundle, create_clients
from .errors import (
    BackendError,
    configuration_error,
    translate_upstream_error,
    upstream_status_code,
)
from .input_guardrail import PII_TIMEOUT_SECONDS
from .logging_config import log_chat_failure, log_event
from .schemas import Source
from .settings import UPSTREAM_TIMEOUT_SECONDS, Settings

ClientFactory = Callable[[Settings], Awaitable[ClientBundle]]


@dataclass
class _Progress:
    stage: str = "category_validation"


def _retry_delay(error: Exception, attempt: int) -> float:
    headers = getattr(getattr(error, "response", None), "headers", {}) or {}
    for name in ("retry-after-ms", "x-ms-retry-after-ms", "retry-after"):
        value = headers.get(name)
        if value is None:
            continue
        try:
            delay = float(value) / (1000 if name.endswith("-ms") else 1)
        except (ValueError, TypeError):
            try:
                date = parsedate_to_datetime(value)
                delay = (date - datetime.now(UTC)).total_seconds()
            except (ValueError, TypeError, OverflowError):
                continue
        if math.isfinite(delay) and delay >= 0:
            return delay + random.uniform(0, 0.1)
    return random.uniform(0.25, min(4.0, 0.5 * 2**attempt))


def _transient(error: Exception) -> bool:
    return not isinstance(error, BackendError) and (
        upstream_status_code(error) in (408, 429, 500, 502, 503, 504)
        or isinstance(
            error,
            (APIConnectionError, httpx2.RequestError, ServiceRequestError, ServiceResponseError),
        )
    )


class ChatService:
    def __init__(
        self,
        settings: Settings,
        client_factory: ClientFactory = create_clients,
    ) -> None:
        self._settings = settings
        self._factory = client_factory
        self._clients: ClientBundle | None = None
        self._lock = anyio.Lock()
        self._capacity = anyio.Semaphore(settings.rag_max_requests)
        self._pii_capacity = anyio.Semaphore(settings.rag_search_concurrency)
        self._search_capacity = anyio.Semaphore(settings.rag_search_concurrency)
        self._llm_capacity = anyio.Semaphore(settings.rag_llm_concurrency)

    async def _get_clients(self) -> ClientBundle:
        async with self._lock:
            if self._clients is None:
                try:
                    self._clients = await self._factory(self._settings)
                except Exception as error:
                    # Preserve the original type for server-side diagnostics only.
                    raise configuration_error() from error
            return self._clients

    async def _run_stage(
        self, operation, capacity, stage: str, progress: _Progress, deadline: float, request_id: str
    ):
        for attempt in range(self._settings.rag_max_retries + 1):
            progress.stage = stage + "_wait"
            try:
                async with capacity:
                    progress.stage = stage
                    remaining = deadline - anyio.current_time()
                    if remaining <= 0:
                        raise BackendError(504, "request_timeout", "The request deadline expired.")
                    result = await operation(min(UPSTREAM_TIMEOUT_SECONDS, remaining))
                    await anyio.lowlevel.checkpoint()
                    return result
            except Exception as error:
                if attempt == self._settings.rag_max_retries or not _transient(error):
                    raise
                delay = _retry_delay(error, attempt)
                if delay >= deadline - anyio.current_time():
                    raise  # Respect Retry-After; never retry beyond the remaining budget.
                progress.stage = stage + "_retry"
                fields = {
                    "request_id": request_id,
                    "stage": stage,
                    "attempt": attempt + 1,
                    "retry_delay_seconds": round(delay, 3),
                    "error_code": (
                        "upstream_throttled"
                        if upstream_status_code(error) == 429
                        else "upstream_transient"
                    ),
                }
                if (status := upstream_status_code(error)) is not None:
                    fields["upstream_status_code"] = status
                log_event("chat_retry", **fields)
                # Stage slot is released; admission remains held during backoff.
                await anyio.sleep(delay)

    async def chat(
        self, question: str, *, category: str | None = None, request_id: str = ""
    ) -> tuple[str, list[Source]]:
        progress = _Progress()
        acquired = False
        try:
            validate_category(category)
            progress.stage = "configuration_validation"
            self._settings.require_chat()
            progress.stage = "admission"
            try:
                self._capacity.acquire_nowait()
            except anyio.WouldBlock:
                raise BackendError(
                    429, "server_busy", "Service is busy. Please try again shortly"
                ) from None
            acquired = True
            with anyio.fail_after(self._settings.rag_request_timeout_seconds) as budget:
                deadline = budget.deadline
                progress.stage = "client_initialization"
                clients = await self._get_clients()
                # Reject sensitive input before either agent or Search sees it.
                await self._run_stage(
                    lambda timeout: clients.pii.check(
                        question, timeout=min(PII_TIMEOUT_SECONDS, timeout)
                    ),
                    self._pii_capacity,
                    "input_pii_guardrail",
                    progress,
                    deadline,
                    request_id,
                )

                async def run_stage(operation, stage: str):
                    capacity = self._search_capacity if stage == "search" else self._llm_capacity
                    return await self._run_stage(
                        operation, capacity, stage, progress, deadline, request_id
                    )

                def set_stage(stage: str) -> None:
                    progress.stage = stage

                workflow = PlannerWriterWorkflow(
                    clients, self._settings, run_stage=run_stage, set_stage=set_stage
                )
                result = await workflow.run(question, category)
                await anyio.lowlevel.checkpoint()
                log_event(
                    "chat_completed",
                    request_id=request_id,
                    route="/api/chat",
                    status_code=200,
                    stage=progress.stage,
                )
                return result
        except anyio.get_cancelled_exc_class():
            log_event(
                "chat_cancelled",
                request_id=request_id,
                stage=progress.stage,
                error_code="request_cancelled",
            )
            raise
        except Exception as error:
            if isinstance(error, TimeoutError) and acquired and budget.cancel_called:
                waiting = progress.stage.endswith("_wait")
                public_error = BackendError(
                    504,
                    "queue_timeout" if waiting else "request_timeout",
                    "Timed out waiting for service capacity. Please try again shortly."
                    if waiting
                    else "The request deadline expired. Please try again shortly.",
                )
            else:
                public_error = translate_upstream_error(error)
            original = (
                error.__cause__
                if isinstance(error, BackendError) and isinstance(error.__cause__, Exception)
                else error
            )
            log_chat_failure(
                original,
                request_id=request_id,
                stage=progress.stage,
                status_code=public_error.status_code,
                error_code=public_error.code,
                question=question,
            )
            raise public_error from None
        finally:
            if acquired:
                self._capacity.release()

    async def close(self) -> None:
        with anyio.CancelScope(shield=True):
            async with self._lock:
                if self._clients is not None:
                    try:
                        await self._clients.close()
                    except Exception:
                        log_event(
                            "client_cleanup_failed", operation="cleanup", stage="client_cleanup"
                        )
                    finally:
                        self._clients = None
