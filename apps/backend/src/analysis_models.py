"""Bounded analysis plans, outputs and asynchronous job responses."""

from typing import Annotated, Literal

from pydantic import BaseModel, ConfigDict, Field, StringConstraints, model_validator

Text = Annotated[str, StringConstraints(max_length=10000)]
Scalar = Text | int | Annotated[float, Field(allow_inf_nan=False)] | bool | None


class AnalysisModel(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)


class AnalysisPlan(AnalysisModel):
    kind: Literal["python", "explanation"]
    code: str = Field(default="", max_length=50000)
    reply: str = Field(default="", max_length=10000)

    @model_validator(mode="after")
    def require_content(self) -> "AnalysisPlan":
        if self.kind == "python" and not self.code.strip():
            raise ValueError("A Python plan needs code")
        if self.kind == "explanation" and (not self.reply.strip() or self.code):
            raise ValueError("An explanation needs a reply and no code")
        return self


class AnalysisTable(AnalysisModel):
    title: str = Field(min_length=1, max_length=160)
    columns: list[Annotated[str, StringConstraints(min_length=1, max_length=160)]] = Field(
        min_length=1, max_length=30
    )
    rows: list[list[Scalar]] = Field(max_length=100)
    total_rows: int = Field(ge=0)

    @model_validator(mode="after")
    def validate_rows(self) -> "AnalysisTable":
        if self.total_rows < len(self.rows) or any(
            len(row) != len(self.columns) for row in self.rows
        ):
            raise ValueError("Invalid table dimensions")
        return self


class AnalysisChart(AnalysisModel):
    title: str = Field(min_length=1, max_length=160)
    kind: Literal["plotly", "image"]
    filename: str = Field(pattern=r"^chart-[0-9]+\.(?:plotly\.json|png)$")

    @model_validator(mode="after")
    def validate_extension(self) -> "AnalysisChart":
        extension = ".plotly.json" if self.kind == "plotly" else ".png"
        if not self.filename.endswith(extension):
            raise ValueError("The chart kind does not match its file")
        return self


class AnalysisResult(AnalysisModel):
    metrics: dict[Annotated[str, StringConstraints(min_length=1, max_length=160)], Scalar] = Field(
        default_factory=dict, max_length=50
    )
    tables: list[AnalysisTable] = Field(default_factory=list, max_length=10)
    charts: list[AnalysisChart] = Field(default_factory=list, max_length=5)
    notes: list[Text] = Field(default_factory=list, max_length=10)

    @model_validator(mode="after")
    def require_outputs(self) -> "AnalysisResult":
        if not self.metrics and not self.tables and not self.charts:
            raise ValueError("Analysis code must produce metrics, a table or a chart")
        return self


class AnalysisError(AnalysisModel):
    code: str
    message: str = Field(max_length=4000)


class AnalysisJob(AnalysisModel):
    id: str
    question: str
    status: Literal["queued", "running", "completed", "failed", "timed_out", "cancelled"]
    phase: str
    attempt: int = Field(ge=0, le=10)
    max_attempts: int = Field(ge=1, le=10)
    timeout_seconds: float = Field(gt=0, le=600, allow_inf_nan=False)
    created_at: float
    elapsed_seconds: float = Field(ge=0, allow_inf_nan=False)
    data_version: str
    reply: str = ""
    result: AnalysisResult | None = None
    error: AnalysisError | None = None
    code: str = ""
