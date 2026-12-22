"""ASGI application; no credentials or clients are constructed until valid chat."""

import logging
from collections import deque
from collections.abc import Callable
from contextlib import asynccontextmanager
from threading import Event
from time import monotonic, perf_counter
from uuid import uuid4

import anyio
from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse, Response, StreamingResponse
from pydantic import ValidationError
from starlette.concurrency import run_in_threadpool
from starlette.exceptions import HTTPException

from .analysis_agent import AnalysisGenerator
from .analysis_api import router as analysis_router
from .analysis_data import AnalysisCatalog
from .analysis_jobs import AnalysisJobs, AnalysisProvider
from .category_service import get_categories
from .clients import create_clients
from .dashboard import DashboardService, dashboard_router
from .diagnostics import Diagnostics, current_diagnostics, failure_stage
from .errors import BackendError
from .logging_config import configure_logging, log_event, log_request_failure
from .pdf_documents import DocumentService, PreparedPdf, RangeNotSatisfiable
from .schemas import (
    CategoryListResponse,
    ChatRequest,
    ChatResponse,
    ClientErrorReport,
    ErrorResponse,
    PublicError,
)
from .service import ChatService, ClientFactory
from .service_agent import ServiceAgentService
from .service_catalog import ServiceCatalog, require_catalog
from .service_search import router as service_search_router
from .settings import Settings

SERVICE_PATHS = {"/api/service-search", "/api/service-search/chat"}
CHAT_PATHS = {"/api/chat"} | SERVICE_PATHS
TRACKED_PATHS = CHAT_PATHS | {"/api/client-errors"}


def _error_response(request: Request, error: BackendError) -> JSONResponse:
    route = getattr(request.scope.get("route"), "path", "unmatched")
    if route != "/api/client-errors":
        log_request_failure(
            error,
            request_id=request.state.request_id,
            route=route,
            operation={
                "/api/chat": "chat",
                "/api/categories": "categories",
                "/api/service-search/demo": "service_search",
                "/api/service-search/chat": "service_search",
                "/api/service-search": "service_search",
                "/api/sources/{document_id}/pdf": "preview",
                "/ready": "configuration",
            }.get(route, "request"),
            status_code=error.status_code,
            error_code=error.code,
        )
    body = ErrorResponse(
        error=PublicError(code=error.code, message=error.message),
        request_id=request.state.request_id,
    )
    return JSONResponse(body.model_dump(), status_code=error.status_code)


class _PdfStreamingResponse(StreamingResponse):
    def __init__(self, prepared: PreparedPdf, request_id: str):
        super().__init__(
            prepared.chunks(), status_code=prepared.status_code, headers=prepared.headers
        )
        self._prepared = prepared
        self._request_id = request_id

    async def __call__(self, scope, receive, send):
        try:
            with failure_stage("pdf_streaming"):
                try:
                    await super().__call__(scope, receive, send)
                finally:
                    with anyio.CancelScope(shield=True):
                        await run_in_threadpool(self._prepared.close)
        except Exception as error:
            log_request_failure(
                error,
                request_id=self._request_id,
                route="/api/sources/{document_id}/pdf",
                operation="preview",
                status_code=502,
                error_code="upstream_failure",
            )
            raise


def create_app(
    *,
    settings: Settings | None = None,
    client_factory: ClientFactory = create_clients,
    document_factory: Callable[[Settings], DocumentService] = DocumentService,
    service_agent_factory: Callable[[Settings], ServiceAgentService] = ServiceAgentService,
    service_search_only: bool = False,
    analysis_only: bool = False,
    analysis_generator_factory: Callable[
        [Settings, AnalysisCatalog], AnalysisProvider
    ] = AnalysisGenerator,
) -> FastAPI:
    if service_search_only and analysis_only:
        raise ValueError("Choose either the service-search or analysis preview")
    config = settings if settings is not None else Settings()
    service = ChatService(config, client_factory)
    service_agent = service_agent_factory(config)
    documents = document_factory(config)
    client_reports: deque[tuple[float, str]] = deque()
    dashboard = DashboardService(config)

    @asynccontextmanager
    async def lifespan(application: FastAPI):
        configure_logging(config)
        try:
            try:
                if analysis_only:
                    catalog = await run_in_threadpool(
                        AnalysisCatalog, config.analysis_data_dir, config.analysis_db_path
                    )
                    application.state.analysis_jobs = AnalysisJobs(
                        config, catalog, analysis_generator_factory(config, catalog)
                    )
                else:
                    application.state.service_catalog = await run_in_threadpool(
                        ServiceCatalog.from_csv
                    )
            except BackendError as error:
                if service_search_only or analysis_only:
                    raise
                log_event(
                    "service_catalog_unavailable",
                    operation="service_search",
                    stage="startup",
                    status_code=error.status_code,
                    error_code=error.code,
                )
            async with anyio.create_task_group() as group:
                if config.diagnostics_enabled:
                    group.start_soon(dashboard.run)
                try:
                    yield
                finally:
                    group.cancel_scope.cancel()
        finally:
            try:
                try:
                    try:
                        try:
                            if application.state.analysis_jobs is not None:
                                await application.state.analysis_jobs.close()
                        finally:
                            if application.state.service_catalog is not None:
                                await run_in_threadpool(application.state.service_catalog.close)
                    finally:
                        await run_in_threadpool(dashboard.close)
                finally:
                    try:
                        await service.close()
                    finally:
                        try:
                            await service_agent.close()
                        finally:
                            await run_in_threadpool(documents.close)
            except Exception as error:
                log_event(
                    "shutdown_failed",
                    operation="cleanup",
                    stage="shutdown",
                    exception_type=type(error).__name__,
                )
                raise

    app = FastAPI(
        title="Data Science Demo" if analysis_only else (
            "Benefit Search Preview" if service_search_only else "Foundry RAG Backend"
        ),
        version="0.1.0",
        lifespan=lifespan,
        debug=False,
    )
    app.state.service_catalog = None
    app.state.analysis_jobs = None
    app.state.service_agent = service_agent
    app.include_router(dashboard_router(config, dashboard))
    if analysis_only:
        app.include_router(analysis_router)
    else:
        app.include_router(service_search_router)

    @app.middleware("http")
    async def operational_envelope(request: Request, call_next):
        # Do not trust caller-provided identifiers (log injection / sensitive values).
        request.state.request_id = str(uuid4())
        account = (
            "shared-app" if config.diagnostics_enabled and request.url.path in TRACKED_PATHS else ""
        )
        token = current_diagnostics.set(Diagnostics(account_id=account))
        started = perf_counter()
        if account and request.url.path in CHAT_PATHS:
            log_event(
                "request_received",
                request_id=request.state.request_id,
                operation="service_search" if request.url.path in SERVICE_PATHS else "chat",
            )
        try:
            try:
                with failure_stage("request"):
                    response = await call_next(request)
            except Exception:
                response = _error_response(
                    request,
                    BackendError(500, "internal_error", "The request could not be completed."),
                )
            response.headers["X-Request-ID"] = request.state.request_id
            response.headers["Cache-Control"] = "no-store"
            route = request.scope.get("route")
            log_event(
                "request_completed",
                request_id=request.state.request_id,
                route=getattr(route, "path", "unmatched"),
                status_code=response.status_code,
                duration_ms=round((perf_counter() - started) * 1000, 2),
            )
            return response
        finally:
            current_diagnostics.reset(token)

    @app.exception_handler(BackendError)
    async def backend_error_handler(request: Request, error: BackendError):
        return _error_response(request, error)

    @app.exception_handler(RequestValidationError)
    async def validation_error_handler(request: Request, error: RequestValidationError):
        return _error_response(
            request, BackendError(422, "invalid_request", "The request body is invalid.")
        )

    @app.exception_handler(HTTPException)
    async def http_error_handler(request: Request, error: HTTPException):
        response = _error_response(
            request, BackendError(error.status_code, "http_error", "The request is not supported.")
        )
        if error.status_code == 401 and error.headers:
            response.headers.update(error.headers)
        return response

    @app.get("/health")
    def health() -> dict[str, str]:
        return {"status": "ok"}

    @app.get("/ready", responses={503: {"model": ErrorResponse}})
    def ready() -> dict[str, str]:
        with failure_stage("configuration_validation"):
            if analysis_only:
                if app.state.analysis_jobs is None:
                    raise BackendError(
                        503, "analysis_not_ready", "The analysis service is not ready."
                    )
                app.state.analysis_jobs.catalog.require_ready()
                config.require_project()
                if not config.model_deployment_name:
                    raise BackendError(
                        503, "configuration_error", "Configure a chat model deployment."
                    )
            elif service_search_only:
                require_catalog(app.state.service_catalog).require_ready()
            else:
                config.require_chat()
        return {"status": "ready"}

    if service_search_only or analysis_only:
        return app

    @app.post(
        "/api/chat",
        response_model=ChatResponse,
        responses={code: {"model": ErrorResponse} for code in (400, 422, 429, 500, 502, 503, 504)},
    )
    async def chat(body: ChatRequest, request: Request) -> ChatResponse:
        if config.diagnostics_enabled:
            log_event(
                "request_validated",
                level=logging.DEBUG,
                request_id=request.state.request_id,
                operation="chat",
            )
            log_event("processing_started", request_id=request.state.request_id, operation="chat")
        # The body has already been consumed/validated by FastAPI. Listen for an
        # ASGI disconnect while running the fully cancellable upstream pipeline.
        disconnected = False
        failure = None

        async def watch_disconnect():
            nonlocal disconnected
            while True:
                message = await request.receive()
                if message["type"] == "http.disconnect":
                    disconnected = True
                    group.cancel_scope.cancel()
                    return

        async with anyio.create_task_group() as group:
            group.start_soon(watch_disconnect)
            try:
                answer, sources = await service.chat(
                    body.question, category=body.category, request_id=request.state.request_id
                )
            except BackendError as error:
                failure = error
            finally:
                group.cancel_scope.cancel()
        if disconnected:
            # Usually undeliverable, but makes the operational request log truthful.
            raise BackendError(499, "request_cancelled", "The client disconnected.")
        if failure is not None:
            raise failure
        if config.diagnostics_enabled:
            log_event("processing_completed", request_id=request.state.request_id, operation="chat")
        return ChatResponse(answer=answer, sources=sources, request_id=request.state.request_id)

    @app.get("/api/categories", response_model=CategoryListResponse)
    def categories() -> CategoryListResponse:
        return CategoryListResponse(categories=get_categories())

    @app.post("/api/client-errors", status_code=204)
    async def client_error(request: Request) -> Response:
        if request.headers.get("sec-fetch-site") == "cross-site":
            raise BackendError(403, "http_error", "Cross-site reports are not supported.")
        if request.headers.get("content-type", "").split(";")[0].strip() != "application/json":
            raise BackendError(415, "invalid_request", "JSON reports are required.")
        now = monotonic()
        while client_reports and client_reports[0][0] <= now - 60:
            client_reports.popleft()
        if len(client_reports) >= 30:
            raise BackendError(429, "server_busy", "Too many client reports.")
        data = bytearray()
        async for part in request.stream():
            if len(data) + len(part) > 1024:
                raise BackendError(413, "invalid_request", "Report exceeds the size limit.")
            data.extend(part)
        try:
            report = ClientErrorReport.model_validate_json(bytes(data))
        except ValidationError:
            raise BackendError(422, "invalid_request", "Invalid diagnostic report.") from None
        now = monotonic()
        while client_reports and client_reports[0][0] <= now - 60:
            client_reports.popleft()
        reference = str(report.reference_id)
        if any(identifier == reference for _, identifier in client_reports):
            return Response(status_code=204)
        if len(client_reports) >= 30:
            raise BackendError(429, "server_busy", "Too many client reports.")
        client_reports.append((now, reference))
        log_event(
            "client_error_failed",
            operation=report.operation,
            stage="frontend",
            error_code=report.event,
            reference_id=reference,
            related_request_id=str(report.request_id) if report.request_id else "",
            request_id=request.state.request_id,
        )
        return Response(status_code=204)

    @app.api_route("/api/sources/{document_id}/pdf", methods=["GET", "HEAD"])
    async def pdf(document_id: str, request: Request) -> Response:
        cancelled = Event()

        async def watch_disconnect():
            while True:
                message = await request.receive()
                if message["type"] == "http.disconnect":
                    cancelled.set()
                    return

        try:
            failure = None
            async with anyio.create_task_group() as group:
                group.start_soon(watch_disconnect)
                try:
                    with failure_stage("pdf_delivery"):
                        prepared = await run_in_threadpool(
                            documents.prepare,
                            document_id,
                            range_header=request.headers.get("range"),
                            if_range=request.headers.get("if-range"),
                            if_none_match=request.headers.get("if-none-match"),
                            if_match=request.headers.get("if-match"),
                            head=request.method == "HEAD",
                            cancelled=cancelled.is_set,
                        )
                except BackendError as error:
                    failure = error
                finally:
                    group.cancel_scope.cancel()
            if failure is not None:
                raise failure
        except BackendError as error:
            response = _error_response(request, error)
            if isinstance(error, RangeNotSatisfiable):
                response.headers["Content-Range"] = f"bytes */{error.size}"
            return response
        if request.method == "HEAD" or prepared.status_code == 304:
            prepared.close()
            return Response(status_code=prepared.status_code, headers=prepared.headers)
        return _PdfStreamingResponse(prepared, request.state.request_id)

    return app


app = create_app()
