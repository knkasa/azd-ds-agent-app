"""Preview HTTP adapter and existing limited keyword interpretation."""

import re
from typing import Annotated, Literal
from uuid import UUID

import anyio
from fastapi import APIRouter, Request
from pydantic import BaseModel, ConfigDict, Field, StringConstraints, model_validator

from .errors import BackendError
from .service_catalog import (
    MAX_NUMBER,
    DemoServiceCandidate,
    ServiceSearchAction,
    ServiceSearchContext,
    ServiceSearchFilters,
    ServiceSearchResult,
    SortOrder,
    normalize,
    require_catalog,
)

router = APIRouter(prefix="/api/service-search", tags=["service-search-demo"])
_PRICE = re.compile(
    r"(?<![\d.,+-])(?P<amount>[0-9]+(?:,[0-9]{3})*)\s*円\s*(?P<bound>以下|以内|未満|以上|超)"
)
_SORT = re.compile(r"評価\s*高い順|人気順|(?:料金|価格)?(?:が)?\s*(?:安い順|高い順)")
_DIRECTIVE_FILLER = re.compile(
    r"(?:で|の|に|して|ください|お願いします|探して|探したい|見せて|見たい|サービス|料金|価格|"
    r"並べて|並べ替えて|並び替えて|[、。,\s])*"
)


class ServiceSearchDemoResponse(BaseModel):
    is_demo: Literal[True] = True
    items: list[DemoServiceCandidate]
    total: int
    request_id: str


class ServiceSearchRequest(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)

    query: Annotated[str, StringConstraints(strip_whitespace=True, max_length=4000)]
    keywords: (
        list[
            Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=4000)]
        ]
        | None
    ) = Field(default=None, max_length=4000)
    min_price: int | None = Field(default=None, ge=0, le=MAX_NUMBER)
    max_price: int | None = Field(default=None, ge=0, le=MAX_NUMBER)
    sort_order: SortOrder = "popular"

    @model_validator(mode="after")
    def validate_context(self) -> "ServiceSearchRequest":
        if not self.query and self.keywords is None:
            raise ValueError("A query or explicit keyword context is required")
        if len(" ".join([*(self.keywords or []), self.query]).strip()) > 4000:
            raise ValueError("Search context exceeds 4000 characters")
        if (
            self.min_price is not None
            and self.max_price is not None
            and self.min_price > self.max_price
        ):
            raise ValueError("Invalid price range")
        return self


class ServiceSearchResponse(ServiceSearchDemoResponse):
    search_mode: Literal["keyword"] = "keyword"
    keywords: list[str]
    min_price: int | None
    max_price: int | None
    sort_order: SortOrder


class ServiceChatRequest(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)

    message: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=4000)]
    conversation_id: Annotated[str, StringConstraints(min_length=36, max_length=36)] | None = None
    action: ServiceSearchAction | None = None

    @model_validator(mode="after")
    def validate_conversation(self) -> "ServiceChatRequest":
        if self.conversation_id is not None:
            value = UUID(self.conversation_id)
            if str(value) != self.conversation_id:
                raise ValueError("Invalid conversation identifier")
        return self


class ServiceChatResponse(BaseModel):
    reply: str
    conversation_id: str
    table_update: ServiceSearchResult | None
    request_id: str
    search_context: ServiceSearchContext | None


@router.post("/chat", response_model=ServiceChatResponse)
async def service_chat(body: ServiceChatRequest, request: Request) -> ServiceChatResponse:
    """Run the shopping agent; only its final real search result may update the table."""
    catalog = require_catalog(request.app.state.service_catalog)
    disconnected = False
    failure = None

    async def watch_disconnect():
        nonlocal disconnected
        while True:
            event = await request.receive()
            if event["type"] == "http.disconnect":
                disconnected = True
                group.cancel_scope.cancel()
                return

    async with anyio.create_task_group() as group:
        group.start_soon(watch_disconnect)
        try:
            turn = await request.app.state.service_agent.chat(
                body.message,
                database_path=catalog.database_path,
                conversation_id=body.conversation_id,
                action=body.action,
            )
        except BackendError as error:
            failure = error
        finally:
            group.cancel_scope.cancel()
    if disconnected:
        raise BackendError(499, "request_cancelled", "The client disconnected.")
    if failure is not None:
        raise failure
    return ServiceChatResponse(
        reply=turn.reply,
        conversation_id=turn.conversation_id,
        table_update=turn.table_update,
        search_context=turn.search_context,
        request_id=request.state.request_id,
    )


@router.get("/demo", response_model=ServiceSearchDemoResponse)
def service_search_demo(request: Request) -> ServiceSearchDemoResponse:
    """Provisional contract: return every demo item, without filtering or ranking."""
    items = require_catalog(request.app.state.service_catalog).search_services(
        ServiceSearchFilters()
    )
    return ServiceSearchDemoResponse(
        items=items, total=len(items), request_id=request.state.request_id
    )


@router.post("", response_model=ServiceSearchResponse)
def service_search(body: ServiceSearchRequest, request: Request) -> ServiceSearchResponse:
    """Apply explicit keyword context, limited price expressions and deterministic ordering."""
    catalog = require_catalog(request.app.state.service_catalog)
    vocabulary = catalog.vocabulary
    keywords = [normalize(word) for word in body.keywords or []]
    min_price, max_price, sort_order = body.min_price, body.max_price, body.sort_order
    query = normalize(body.query)
    has_directive = bool(_PRICE.search(query) or _SORT.search(query))
    for match in _PRICE.finditer(query):
        amount = int(match["amount"].replace(",", ""))
        if match["bound"] in ("以上", "超"):
            min_price = amount + (match["bound"] == "超")
        else:
            max_price = amount - (match["bound"] == "未満")
    for match in _SORT.finditer(query):
        text = match[0].strip()
        sort_order = (
            "rating_desc"
            if text.startswith("評価")
            else "popular"
            if text == "人気順"
            else "price_asc"
            if "安い順" in text
            else "price_desc"
        )
    for fragment in _SORT.sub("", _PRICE.sub("", query)).split():
        if not fragment or (has_directive and _DIRECTIVE_FILLER.fullmatch(fragment)):
            continue
        labels = sorted(
            (label for label in vocabulary if label in fragment),
            key=lambda label: (fragment.index(label), label),
        )
        keywords.extend(labels or [fragment])
    keywords = list(dict.fromkeys(keywords))
    if any(
        value is not None and not 0 <= value <= MAX_NUMBER for value in (min_price, max_price)
    ) or (min_price is not None and max_price is not None and min_price > max_price):
        raise BackendError(422, "invalid_request", "料金条件の範囲が正しくありません。")
    items = catalog.search_services(
        ServiceSearchFilters(
            keywords=keywords, min_price=min_price, max_price=max_price, sort_order=sort_order
        )
    )
    return ServiceSearchResponse(
        items=items,
        total=len(items),
        request_id=request.state.request_id,
        keywords=keywords,
        min_price=min_price,
        max_price=max_price,
        sort_order=sort_order,
    )
