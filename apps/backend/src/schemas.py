"""Public API contracts. Validation errors must not serialize the submitted input."""

from typing import Annotated, Literal
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field, StringConstraints, model_validator

Question = Annotated[
    str, StringConstraints(strict=True, strip_whitespace=True, min_length=1, max_length=4000)
]


class ClientErrorReport(BaseModel):
    model_config = ConfigDict(extra="forbid")

    event: Literal["ui_crash", "uncaught_error", "unhandled_rejection", "operation_failed"]
    operation: Literal["ui", "chat", "library", "preview"]
    reference_id: UUID
    request_id: UUID | None = None


class ChatRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")
    question: Question
    category: (
        Annotated[str, StringConstraints(strict=True, min_length=1, max_length=128)] | None
    ) = None


class Category(BaseModel):
    model_config = ConfigDict(frozen=True, extra="forbid")
    id: Annotated[str, StringConstraints(strict=True, max_length=128, pattern=r"^[\w\u30fb-]+$")]
    name: Annotated[str, StringConstraints(strict=True, strip_whitespace=True, min_length=1)]

    @model_validator(mode="after")
    def validate_same_name(self) -> "Category":
        if self.id != self.name:
            raise ValueError("Category value and display name must match.")
        return self


class CategoryListResponse(BaseModel):
    categories: list[Category]


ChunkId = Annotated[
    str, StringConstraints(strict=True, min_length=1, max_length=1024, pattern=r"^[A-Za-z0-9_-]+$")
]


class DocumentMatch(BaseModel):
    model_config = ConfigDict(extra="forbid", frozen=True)

    status: Literal["confirmed", "ambiguous", "unavailable"]
    document_ids: list[ChunkId] = Field(default_factory=list, max_length=100)
    reason: Literal[
        "explicit_reference",
        "url_candidates_only",
        "no_tool_documents",
        "invalid_tool_output",
        "no_document_reference",
        "invalid_reference",
        "unmatched_reference",
        "conflicting_reference",
    ]

    @model_validator(mode="after")
    def validate_status(self) -> "DocumentMatch":
        count = len(self.document_ids)
        if len(set(self.document_ids)) != count:
            raise ValueError("Duplicate document identifiers.")
        if (
            (self.status == "confirmed" and (count != 1 or self.reason != "explicit_reference"))
            or (
                self.status == "ambiguous"
                and (
                    count == 0
                    or self.reason not in {"url_candidates_only", "conflicting_reference"}
                )
            )
            or (
                self.status == "unavailable"
                and (count != 0 or self.reason in {"explicit_reference", "url_candidates_only"})
            )
        ):
            raise ValueError("Inconsistent document match.")
        return self


class PreviewResolution(BaseModel):
    model_config = ConfigDict(extra="forbid", frozen=True)

    status: Literal["confirmed", "ambiguous", "unavailable"]
    document_id: ChunkId | None = None
    page_number: Annotated[int, Field(strict=True, ge=1, le=999999)] | None = None
    reason: Literal[
        "verified_reference",
        "explicit_reference_required",
        "page_unavailable",
        "matching_unavailable",
        "invalid_configuration",
        "missing_document",
        "invalid_document",
        "multiple_documents",
        "document_mismatch",
        "lookup_failed",
        "lookup_limit",
        "lookup_timeout",
        "lookup_busy",
    ]

    @model_validator(mode="after")
    def validate_resolution(self) -> "PreviewResolution":
        if self.status == "confirmed":
            valid = (
                self.document_id is not None
                and self.page_number is not None
                and self.reason == "verified_reference"
            )
        elif self.status == "ambiguous":
            valid = (
                self.document_id is not None
                and self.page_number is None
                and self.reason in {"explicit_reference_required", "page_unavailable"}
            )
        else:
            valid = (
                self.document_id is None
                and self.page_number is None
                and self.reason
                not in {"verified_reference", "explicit_reference_required", "page_unavailable"}
            )
        if not valid:
            raise ValueError("Inconsistent preview resolution.")
        return self


class Source(BaseModel):
    title: str
    search_score: Annotated[float, Field(strict=True, allow_inf_nan=False)] | None = Field(
        default=None, exclude_if=lambda value: value is None
    )
    document_key: Annotated[str, StringConstraints(pattern=r"^[a-f0-9]{64}$")] | None = Field(
        default=None, exclude_if=lambda value: value is None
    )
    url: str | None = None
    start_index: int | None = None
    end_index: int | None = None
    document_match: DocumentMatch = Field(
        default_factory=lambda: DocumentMatch(status="unavailable", reason="no_tool_documents")
    )
    preview: PreviewResolution | None = Field(default=None, exclude_if=lambda value: value is None)


class ChatResponse(BaseModel):
    answer: str
    sources: list[Source]
    request_id: str


class PublicError(BaseModel):
    code: str
    message: str


class ErrorResponse(BaseModel):
    error: PublicError
    request_id: str
