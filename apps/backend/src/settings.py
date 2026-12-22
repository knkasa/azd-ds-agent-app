"""Environment-only settings with explicit, config-only readiness validation."""

import re
from typing import Annotated, Literal
from urllib.parse import urlsplit
from uuid import UUID

from pydantic import Field, SecretStr, field_validator
from pydantic_settings import BaseSettings, NoDecode, SettingsConfigDict

from .citation_hosts import is_dns_hostname
from .errors import configuration_error

UPSTREAM_TIMEOUT_SECONDS = 120.0
MAX_RETRIES = 0  # Retries for chat are owned by the end-to-end request budget.


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_file=None, extra="ignore", case_sensitive=True, str_strip_whitespace=True
    )

    analysis_data_dir: str = Field(default="", validation_alias="ANALYSIS_DATA_DIR")
    analysis_db_path: str = Field(default="", validation_alias="ANALYSIS_DB_PATH")
    analysis_work_dir: str = Field(default="", validation_alias="ANALYSIS_WORK_DIR")
    analysis_timeout_seconds: float = Field(
        default=600, gt=0, le=600, allow_inf_nan=False,
        validation_alias="ANALYSIS_TIMEOUT_SECONDS",
    )
    analysis_max_attempts: int = Field(
        default=10, ge=1, le=10, validation_alias="ANALYSIS_MAX_ATTEMPTS"
    )
    analysis_memory_mb: int = Field(
        default=640, ge=128, le=4096, validation_alias="ANALYSIS_MEMORY_MB"
    )

    local_diagnostics_enabled: bool = Field(
        default=False, validation_alias="LOCAL_DIAGNOSTICS_ENABLED"
    )
    diagnostics_enabled: bool = Field(default=False, validation_alias="DIAGNOSTICS_ENABLED")
    diagnostics_auth: SecretStr = Field(
        default=SecretStr(""), validation_alias="DIAGNOSTICS_BASIC_AUTH_SECRET"
    )
    diagnostics_workspace_id: str = Field(default="", validation_alias="DIAGNOSTICS_WORKSPACE_ID")
    diagnostics_backend_name: str = Field(default="", validation_alias="DIAGNOSTICS_BACKEND_NAME")

    def require_diagnostics(self) -> None:
        try:
            UUID(self.diagnostics_workspace_id)
        except ValueError:
            raise configuration_error() from None
        if (
            not self.diagnostics_enabled
            or not re.fullmatch(
                r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}:\$2[by]\$12\$[./A-Za-z0-9]{53}",
                self.diagnostics_auth.get_secret_value(),
            )
            or not re.fullmatch(r"[a-z0-9-]{1,64}", self.diagnostics_backend_name)
            or not re.fullmatch(r"[a-z0-9]{3,24}", self.storage_account_name)
        ):
            raise configuration_error()
        self.require_project()
        if not self.model_deployment_name:
            raise configuration_error()

    log_directory: str = Field(default=".logs", min_length=1, validation_alias="LOG_DIRECTORY")
    log_max_bytes: int = Field(
        default=10 * 1024 * 1024,
        ge=1024,
        le=100 * 1024 * 1024,
        validation_alias="LOG_MAX_BYTES",
    )
    log_backup_count: int = Field(default=5, ge=1, le=20, validation_alias="LOG_BACKUP_COUNT")
    error_history_max_rows: int = Field(
        default=10000, ge=1, le=100000, validation_alias="ERROR_HISTORY_MAX_ROWS"
    )
    error_history_retention_days: int = Field(
        default=30, ge=1, le=365, validation_alias="ERROR_HISTORY_RETENTION_DAYS"
    )

    rag_max_requests: Annotated[int, Field(ge=1, le=1000)] = Field(
        default=10, validation_alias="RAG_MAX_REQUESTS"
    )
    rag_search_concurrency: Annotated[int, Field(ge=1, le=1000)] = Field(
        default=2, validation_alias="RAG_SEARCH_CONCURRENCY"
    )
    rag_llm_concurrency: Annotated[int, Field(ge=1, le=1000)] = Field(
        default=5, validation_alias="RAG_LLM_CONCURRENCY"
    )
    # Browser timeout is 150s. Preserve at least 15s for proxy/response delivery.
    rag_request_timeout_seconds: Annotated[float, Field(ge=0.01, le=135, allow_inf_nan=False)] = (
        Field(default=120, validation_alias="RAG_REQUEST_TIMEOUT_SECONDS")
    )
    rag_max_retries: Annotated[int, Field(ge=0, le=3)] = Field(
        default=2, validation_alias="RAG_MAX_RETRIES"
    )

    project_endpoint: str = Field(default="", validation_alias="AZURE_AI_PROJECT_ENDPOINT")
    language_endpoint: str = Field(default="", validation_alias="AZURE_LANGUAGE_ENDPOINT")
    client_id: str = Field(default="", validation_alias="AZURE_CLIENT_ID")
    sdk_console_logging: str = Field(
        default="", validation_alias="AZURE_AI_PROJECTS_CONSOLE_LOGGING"
    )
    genai_tracing: str = Field(
        default="", validation_alias="AZURE_EXPERIMENTAL_ENABLE_GENAI_TRACING"
    )
    citation_allowed_hosts: Annotated[frozenset[str], NoDecode] = Field(
        default=frozenset(), validation_alias="CITATION_ALLOWED_HOSTS"
    )
    pdf_preview_enabled: bool = Field(default=False, validation_alias="PDF_PREVIEW_ENABLED")
    pdf_preview_timeout_seconds: Annotated[float, Field(ge=0.5, le=30, allow_inf_nan=False)] = (
        Field(default=6, validation_alias="PDF_PREVIEW_TIMEOUT_SECONDS")
    )
    pdf_max_bytes: Annotated[int, Field(ge=1024, le=100 * 1024 * 1024)] = Field(
        default=25 * 1024 * 1024, validation_alias="PDF_MAX_BYTES"
    )
    pdf_transfer_timeout_seconds: Annotated[float, Field(ge=1, le=120, allow_inf_nan=False)] = (
        Field(default=30, validation_alias="PDF_TRANSFER_TIMEOUT_SECONDS")
    )
    pdf_max_concurrency: Annotated[int, Field(ge=1, le=4)] = Field(
        default=2, validation_alias="PDF_MAX_CONCURRENCY"
    )
    search_endpoint: str = Field(default="", validation_alias="AZURE_SEARCH_ENDPOINT")
    search_index_name: str = Field(default="", validation_alias="AZURE_SEARCH_INDEX_NAME")
    model_deployment_name: str = Field(default="", validation_alias="CHAT_MODEL_DEPLOYMENT_NAME")
    search_query_mode: Literal["hybrid"] = Field(
        default="hybrid", validation_alias="SEARCH_QUERY_MODE"
    )
    semantic_ranker_enabled: bool = Field(default=True, validation_alias="SEMANTIC_RANKER_ENABLED")
    semantic_score_threshold: float = Field(
        default=2.0, ge=0, le=4, allow_inf_nan=False, validation_alias="SEMANTIC_SCORE_THRESHOLD"
    )
    max_retrieved_documents: int = Field(
        default=3, ge=1, le=10, validation_alias="MAX_RETRIEVED_DOCUMENTS"
    )
    max_pages_per_document: int = Field(
        default=5, ge=1, le=10, validation_alias="MAX_PAGES_PER_DOCUMENT"
    )
    semantic_configuration: str = Field(
        default="default-semantic", min_length=1, validation_alias="SEARCH_SEMANTIC_CONFIGURATION"
    )
    storage_account_name: str = Field(default="", validation_alias="AZURE_STORAGE_ACCOUNT_NAME")
    storage_container_name: str = Field(default="", validation_alias="AZURE_STORAGE_CONTAINER_NAME")

    @field_validator("citation_allowed_hosts", mode="before")
    @classmethod
    def parse_citation_allowed_hosts(cls, value: object) -> frozenset[str]:
        """CSV only; one invalid entry disables all URL links, not chat readiness."""
        if isinstance(value, str):
            if not value.strip():
                return frozenset()
            entries = value.split(",")
        elif isinstance(value, frozenset):
            entries = value
        else:
            return frozenset()
        hosts: set[str] = set()
        for entry in entries:
            if not isinstance(entry, str):
                return frozenset()
            host = entry.strip()
            if not host.isascii():
                return frozenset()
            host = host.lower()
            if not is_dns_hostname(host):
                return frozenset()
            hosts.add(host)
        return frozenset(hosts)

    def require_preview(self) -> None:
        if (
            not re.fullmatch(
                r"https://[a-z0-9][a-z0-9-]{1,58}[a-z0-9]\.search\.windows\.net/?",
                self.search_endpoint,
            )
            or not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,126}[a-z0-9]", self.search_index_name)
            or "--" in self.search_index_name
            or not re.fullmatch(r"[a-z0-9]{3,24}", self.storage_account_name)
            or not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,61}[a-z0-9]", self.storage_container_name)
            or "--" in self.storage_container_name
        ):
            raise ValueError("Preview configuration is unavailable.")

    def require_search(self) -> None:
        if (
            not re.fullmatch(
                r"https://[a-z0-9][a-z0-9-]{1,58}[a-z0-9]\.search\.windows\.net/?",
                self.search_endpoint,
            )
            or not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,126}[a-z0-9]", self.search_index_name)
            or "--" in self.search_index_name
        ):
            raise configuration_error()

    def require_chat(self) -> None:
        self.require_search()
        self.require_input_guardrail()
        if not self.model_deployment_name:
            raise configuration_error()
        self.require_project()

    def require_input_guardrail(self) -> None:
        # Azure public-cloud custom subdomain only: no arbitrary host, credentials,
        # path, port, query, redirect or local endpoint can receive questions/tokens.
        if not re.fullmatch(
            r"https://[a-z0-9][a-z0-9-]{1,62}[a-z0-9]\.cognitiveservices\.azure\.com/?",
            self.language_endpoint,
        ):
            raise configuration_error()

    def require_project(self) -> None:
        try:
            endpoint = urlsplit(self.project_endpoint)
            valid_endpoint = (
                endpoint.scheme == "https"
                and bool(endpoint.hostname)
                and endpoint.username is None
                and endpoint.password is None
                and not endpoint.query
                and not endpoint.fragment
                and bool(re.fullmatch(r"/api/projects/[^/\s]+/?", endpoint.path))
                and not any(c.isspace() or c == "\\" for c in self.project_endpoint)
            )
            _ = endpoint.port
            if self.client_id:
                UUID(self.client_id)
        except ValueError:
            raise configuration_error() from None
        if (
            not valid_endpoint
            or self.sdk_console_logging.lower() == "true"
            or self.genai_tracing.lower() == "true"
        ):
            raise configuration_error()
