"""Bounded metadata contracts for the diagnostics dashboard and model input."""

from datetime import datetime
from typing import Annotated, Literal
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field

Category = Literal["input", "configuration", "search", "generation", "preview", "frontend", "other"]
Severity = Literal["high", "medium", "low"]
LogLevel = Literal["DEBUG", "INFO", "WARNING", "ERROR", "CRITICAL"]
Token = Annotated[str, Field(max_length=128, pattern=r"^[A-Za-z0-9_./{}:-]*$")]


class OperationalLog(BaseModel):
    model_config = ConfigDict(extra="forbid")

    timestamp: datetime
    level: LogLevel
    event: Token
    request_id: UUID | None = None
    operation: Token = ""
    stage: Token = ""
    error_code: Token = ""
    exception_type: Token = ""
    status_code: Annotated[int, Field(ge=0, le=599)] = 0
    duration_ms: Annotated[float, Field(ge=0, allow_inf_nan=False)] = 0


class LogsPage(BaseModel):
    until: datetime
    offset: Annotated[int, Field(ge=0, le=10000)]
    entries: Annotated[list[OperationalLog], Field(max_length=200)]
    has_more: bool


class LogEntry(BaseModel):
    model_config = ConfigDict(extra="forbid")

    timestamp: datetime
    ingested_at: datetime
    key: Annotated[str, Field(max_length=300, pattern=r"^[A-Za-z0-9_:-]+$")]
    event: Token
    request_id: UUID
    operation: Token = ""
    stage: Token = ""
    error_code: Token = ""
    exception_type: Token = ""
    status_code: Annotated[int, Field(ge=0, le=599)] = 0
    duration_ms: Annotated[float, Field(ge=0, allow_inf_nan=False)] = 0
    account_id: Literal["shared-app", "system"] = "system"
    category: Category = "other"
    severity: Severity = "low"


def classify(entry: LogEntry) -> LogEntry:
    if entry.error_code in {"invalid_request", "unknown_category", "http_error"}:
        category: Category = "input"
    elif entry.error_code == "configuration_unavailable":
        category = "configuration"
    elif entry.stage == "search":
        category = "search"
    elif entry.stage == "grounded_generation":
        category = "generation"
    elif entry.operation == "preview":
        category = "preview"
    elif entry.stage == "frontend":
        category = "frontend"
    else:
        category = "other"
    severity: Severity = (
        "high" if entry.status_code >= 500 else "medium" if category == "frontend" else "low"
    )
    return entry.model_copy(update={"category": category, "severity": severity})


class Finding(BaseModel):
    model_config = ConfigDict(extra="forbid")

    category: Category
    explanation: Annotated[str, Field(min_length=1, max_length=1500)]
    likely_cause: Annotated[str, Field(min_length=1, max_length=1500)]
    suggested_check: Annotated[str, Field(min_length=1, max_length=1500)]


class Analysis(BaseModel):
    model_config = ConfigDict(extra="forbid")

    summary: Annotated[str, Field(min_length=1, max_length=2000)]
    findings: Annotated[list[Finding], Field(min_length=1, max_length=7)]


class BatchSummary(BaseModel):
    model_config = ConfigDict(extra="forbid")

    id: Annotated[str, Field(pattern=r"^[a-f0-9]{64}$")]
    created_at: datetime
    count: Literal[20] = 20
    first_error_at: datetime
    last_error_at: datetime
    request_ids: Annotated[list[UUID], Field(min_length=20, max_length=20)]
    model: Annotated[str, Field(min_length=1, max_length=128)]
    analysis: Analysis


class BatchState(BaseModel):
    model_config = ConfigDict(extra="forbid")

    since: datetime
    key: str = ""
    pending: Annotated[list[LogEntry], Field(max_length=20)] = Field(default_factory=list)
    last_summary_at: datetime | None = None
    analysis_status: Literal["waiting", "failed"] = "waiting"
    recent_ids: Annotated[
        list[Annotated[str, Field(pattern=r"^[a-f0-9]{64}$")]], Field(max_length=20)
    ] = Field(default_factory=list)


class ErrorGroup(BaseModel):
    category: Category
    severity: Severity
    error_code: Token
    count: Annotated[int, Field(ge=0)]


class DashboardSnapshot(BaseModel):
    fetched_at: datetime
    hours: int
    total_errors: int
    groups: list[ErrorGroup]
    errors: list[LogEntry]
    activity: list[LogEntry]
    summaries: list[BatchSummary]
    pending_count: int
    last_summary_at: datetime | None
    analysis_status: Literal["waiting", "failed"] = "waiting"
