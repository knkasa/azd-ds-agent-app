"""All tests run without credentials, Azure, or external sockets."""

import json
import socket
from ipaddress import ip_address
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest


@pytest.fixture(autouse=True)
def offline(monkeypatch, tmp_path):
    original_connect = socket.socket.connect

    def deny_external_connect(sock, address):
        # Windows asyncio uses a loopback socket pair for its own wakeup pipe.
        if isinstance(address, tuple) and ip_address(address[0]).is_loopback:
            return original_connect(sock, address)
        raise AssertionError("Network access is forbidden in backend tests")

    monkeypatch.setattr(socket.socket, "connect", deny_external_connect)
    monkeypatch.setenv("LOG_DIRECTORY", str(tmp_path / "logs"))
    monkeypatch.setenv("LOCAL_DIAGNOSTICS_ENABLED", "true")
    monkeypatch.setenv("SERVICE_SEARCH_DB_PATH", str(tmp_path / "services.db"))
    for name in (
        "AZURE_AI_PROJECT_ENDPOINT",
        "AZURE_LANGUAGE_ENDPOINT",
        "AZURE_AI_AGENT_NAME",
        "AZURE_CLIENT_ID",
        "AZURE_AI_SEARCH_CONNECTION_NAME",
        "AZURE_SEARCH_INDEX_NAME",
        "CHAT_MODEL_DEPLOYMENT_NAME",
        "AZURE_AI_PROJECTS_CONSOLE_LOGGING",
        "AZURE_EXPERIMENTAL_ENABLE_GENAI_TRACING",
        "CITATION_ALLOWED_HOSTS",
        "AZURE_STORAGE_ACCOUNT_NAME",
        "AZURE_STORAGE_CONTAINER_NAME",
        "AZURE_SEARCH_ENDPOINT",
        "PDF_PREVIEW_ENABLED",
        "PDF_PREVIEW_TIMEOUT_SECONDS",
        "PDF_MAX_BYTES",
        "PDF_TRANSFER_TIMEOUT_SECONDS",
        "PDF_MAX_CONCURRENCY",
        "SEARCH_QUERY_MODE",
        "SEMANTIC_RANKER_ENABLED",
        "SEMANTIC_SCORE_THRESHOLD",
        "MAX_RETRIEVED_DOCUMENTS",
        "MAX_PAGES_PER_DOCUMENT",
        "SEARCH_SEMANTIC_CONFIGURATION",
        "LOG_MAX_BYTES",
        "LOG_BACKUP_COUNT",
        "ERROR_HISTORY_MAX_ROWS",
        "ERROR_HISTORY_RETENTION_DAYS",
        "DIAGNOSTICS_ENABLED",
        "DIAGNOSTICS_BASIC_AUTH_SECRET",
        "DIAGNOSTICS_WORKSPACE_ID",
        "DIAGNOSTICS_BACKEND_NAME",
        "RAG_MAX_REQUESTS",
        "RAG_SEARCH_CONCURRENCY",
        "RAG_LLM_CONCURRENCY",
        "RAG_REQUEST_TIMEOUT_SECONDS",
        "RAG_MAX_RETRIES",
        "SERVICE_SEARCH_DATA_PATH",
        "ANALYSIS_DATA_DIR",
        "ANALYSIS_DB_PATH",
        "ANALYSIS_WORK_DIR",
        "ANALYSIS_TIMEOUT_SECONDS",
        "ANALYSIS_MAX_ATTEMPTS",
        "ANALYSIS_MEMORY_MB",
    ):
        monkeypatch.delenv(name, raising=False)


@pytest.fixture
def anyio_backend():
    return "asyncio"


@pytest.fixture
def configured(monkeypatch):
    values = {
        "SEARCH_QUERY_MODE": "hybrid",
        "AZURE_AI_PROJECT_ENDPOINT": "https://foundry.test/api/projects/unit-test",
        "AZURE_LANGUAGE_ENDPOINT": "https://test-foundry.cognitiveservices.azure.com",
        "AZURE_SEARCH_ENDPOINT": "https://test-search.search.windows.net",
        "AZURE_SEARCH_INDEX_NAME": "test-index",
        "CHAT_MODEL_DEPLOYMENT_NAME": "test-model",
        "CITATION_ALLOWED_HOSTS": "docs.test,private.blob.core.windows.net",
    }
    for name, value in values.items():
        monkeypatch.setenv(name, value)
    return values


@pytest.fixture
def response_factory():
    def build(*, text="An answer", status="completed", annotations=None):
        content = SimpleNamespace(type="output_text", text=text, annotations=annotations or [])
        return SimpleNamespace(
            status=status,
            output_text=text,
            output=[SimpleNamespace(type="message", content=[content])],
        )

    return build


@pytest.fixture
def bundle(response_factory):
    client = Mock()
    client.responses.create = AsyncMock()
    client.responses.create.return_value = response_factory(
        text=json.dumps({"sections": [{"text": "An answer", "source_ids": [0]}]})
    )

    def respond(**request):
        if request["text"]["format"]["name"] == "search_plan":
            return response_factory(
                text=json.dumps({"search_query": json.loads(request["input"])["question"]})
            )
        return client.responses.create.return_value

    client.responses.create.side_effect = respond
    search = Mock()
    search.search = AsyncMock()
    search.search.return_value = [
        {
            "chunk_id": "chunk-a",
            "parent_id": "document-a",
            "url": "https://docs.test/a.pdf",
            "title": "Example PDF",
            "page_number": 2,
            "content": "SECRET_TOOL_TEXT",
            "category": "ガバナンス",
            "@search.rerankerScore": 3.0,
        }
    ]
    return SimpleNamespace(
        openai=client,
        search=search,
        pii=SimpleNamespace(check=AsyncMock(return_value=None)),
        close=AsyncMock(),
    )
