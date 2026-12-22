"""Read-only service tools. Run as ``python -m src.service_mcp --database ABSOLUTE_PATH``."""

import argparse
import json
import logging
import sys
from collections.abc import Generator
from contextlib import contextmanager
from pathlib import Path
from typing import Annotated, NoReturn

from fastmcp import FastMCP
from fastmcp.exceptions import ToolError
from fastmcp.exceptions import ValidationError as ToolValidationError
from fastmcp.server.middleware import CallNext, Middleware, MiddlewareContext
from fastmcp.tools import ToolResult
from mcp.types import CallToolRequestParams, ToolAnnotations
from pydantic import Field, ValidationError

from .errors import BackendError
from .service_catalog import MAX_NUMBER, QueryText, ServiceCatalog, ServiceSearchResult, SortBy

_INVALID_CONDITIONS = (
    "検索条件が不正です。カテゴリ・地域・タグは説明またはlist_*の許可値を指定し、"
    "数値条件を確認してください。"
)
_CATALOG_UNAVAILABLE = "サービス情報を取得できませんでした。しばらくしてから再試行してください。"
_TOOL_UNAVAILABLE = "検索処理を完了できませんでした。しばらくしてから再試行してください。"


class _SafeToolError(ToolError):
    """Only fixed, reviewed messages may cross this tool-error boundary."""


@contextmanager
def _catalog_errors() -> Generator[None]:
    # FastMCP logs body exceptions before masking them. Convert here, not after dispatch.
    try:
        yield
    except (ValueError, ValidationError):
        raise _SafeToolError(_INVALID_CONDITIONS) from None
    except BackendError:
        raise _SafeToolError(_CATALOG_UNAVAILABLE) from None
    except Exception:
        raise _SafeToolError(_TOOL_UNAVAILABLE) from None


class _SafeToolErrors(Middleware):
    async def on_call_tool(
        self,
        context: MiddlewareContext[CallToolRequestParams],
        call_next: CallNext[CallToolRequestParams, ToolResult],
    ) -> ToolResult:
        # Schema validation happens before the wrapper, and can echo input values.
        try:
            return await call_next(context)
        except _SafeToolError:
            raise
        except (ToolValidationError, ValidationError):
            raise _SafeToolError(_INVALID_CONDITIONS) from None
        except Exception:
            raise _SafeToolError(_TOOL_UNAVAILABLE) from None


class _SafeArgumentParser(argparse.ArgumentParser):
    def error(self, message: str) -> NoReturn:
        # argparse's default error includes unrecognized user-supplied argv values.
        self.exit(
            2, "service-catalog: --database must be an absolute path to an existing SQLite DB.\n"
        )


def build_server(database_path: str | Path) -> FastMCP:
    """Build tools from an existing SQLite snapshot; never import CSV or call a model."""
    path = Path(database_path)
    if not path.is_absolute():
        raise ValueError("database_path must be absolute")
    catalog = ServiceCatalog.from_database(path, readonly=True)
    categories = json.dumps(catalog.list_categories(), ensure_ascii=False)
    regions = json.dumps(catalog.list_regions(), ensure_ascii=False)
    tags = json.dumps(catalog.list_tags(), ensure_ascii=False)
    server = FastMCP("service-catalog", mask_error_details=True, middleware=[_SafeToolErrors()])
    hints = ToolAnnotations(
        read_only_hint=True,
        destructive_hint=False,
        idempotent_hint=True,
        open_world_hint=False,
    )

    # No postponed annotations: Field descriptions must capture this database's live labels.
    @server.tool(annotations=hints)
    def search_services(
        categories: Annotated[
            list[QueryText] | None,
            Field(
                description=(
                    "Exact labels from categories (JSON array); OR within this list. "
                    "AND with all other field filters. NFKC+casefold comparison; unknown labels "
                    f"are errors. Allowed values: {categories}. "
                    "None or [] means no category filter."
                )
            ),
        ] = None,
        regions: Annotated[
            list[QueryText] | None,
            Field(
                description=(
                    "Exact labels from regions (JSON array); OR within this list. "
                    "AND with all other field filters. NFKC+casefold comparison; unknown labels "
                    f"are errors. Allowed values: {regions}. None or [] means no region filter."
                )
            ),
        ] = None,
        tags: Annotated[
            list[QueryText] | None,
            Field(
                description=(
                    "Exact labels from tags (JSON array); ALL supplied tags must match (AND). "
                    "AND with all other field filters. NFKC+casefold comparison; unknown labels "
                    f"are errors. Allowed values: {tags}. None or [] means no tag filter."
                )
            ),
        ] = None,
        keyword: Annotated[
            QueryText | None,
            Field(
                description=(
                    "Literal substring of serviceName OR summary only (NFKC+casefold); "
                    "% and _ are literal characters, not wildcards. AND with other field filters. "
                    "None means no keyword filter."
                )
            ),
        ] = None,
        min_price: Annotated[
            int | None,
            Field(
                strict=True,
                ge=0,
                le=MAX_NUMBER,
                description=(
                    "Inclusive lower bound on benefitPrice in JPY; 0 means free, NULL is unknown "
                    "and excluded when filtering. AND with other filters. "
                    "None means no lower bound."
                ),
            ),
        ] = None,
        max_price: Annotated[
            int | None,
            Field(
                strict=True,
                ge=0,
                le=MAX_NUMBER,
                description=(
                    "Inclusive upper bound on benefitPrice in JPY (3000 includes 3000); "
                    "0 means free, NULL is unknown and excluded when filtering. AND with other "
                    "filters. None means no upper bound."
                ),
            ),
        ] = None,
        max_points: Annotated[
            int | None,
            Field(
                strict=True,
                ge=0,
                le=MAX_NUMBER,
                description=(
                    "Inclusive upper bound on requiredPoints: "
                    "points needed to purchase the service. "
                    "0 means points-free; NULL means unknown and is excluded when filtering. "
                    "AND with other filters. None means no points bound."
                ),
            ),
        ] = None,
        sort_by: Annotated[
            SortBy,
            Field(
                description=(
                    "Sort after all AND filters: price_asc/price_desc use benefitPrice (JPY); "
                    "rating_desc uses reviewRating (0..5); popularity_desc uses usageCount (uses). "
                    "NULL values sort last in every mode; serviceId ascending breaks ties."
                )
            ),
        ] = "price_asc",
        limit: Annotated[
            int,
            Field(
                strict=True,
                ge=1,
                le=20,
                description=(
                    "Maximum number of matching services rows to return, 1..20 (hard maximum 20). "
                    "total_count counts all matches before this limit; truncated indicates omitted "
                    "rows. Does not change the AND field filters."
                ),
            ),
        ] = 20,
    ) -> ServiceSearchResult:
        """Use to find or compare services with explicit filters, prices or ranking.

        Categories and regions use OR; tags use ALL/AND; fields combine with AND.
        Returns original CSV fields (categories/regions/tags stay JSON array strings),
        total_count before limiting, and truncated. Use list tools if a label is unknown.
        benefitPrice is the price in JPY. requiredPoints is the points required to purchase
        the service, separate from the JPY price. usageCount is the use count.
        reviewRating is the review rating in the range 0..5.
        """
        with _catalog_errors():
            return catalog.search(
                categories=categories,
                regions=regions,
                tags=tags,
                keyword=keyword,
                min_price=min_price,
                max_price=max_price,
                max_points=max_points,
                sort_by=sort_by,
                limit=limit,
            )

    @server.tool(annotations=hints)
    def list_categories() -> list[str]:
        """Use when category labels are unknown: read all distinct original categories labels."""
        with _catalog_errors():
            return catalog.list_categories()

    @server.tool(annotations=hints)
    def list_regions() -> list[str]:
        """Use when region labels are unknown: read all distinct original regions labels."""
        with _catalog_errors():
            return catalog.list_regions()

    @server.tool(annotations=hints)
    def list_tags() -> list[str]:
        """Use when tag labels are unknown: read all distinct original tags labels."""
        with _catalog_errors():
            return catalog.list_tags()

    return server


def main(argv: list[str] | None = None) -> None:
    """Serve MCP over stdio in the Python executable selected by the HTTP parent."""
    # This dedicated child never emits library logs: debug records include arguments,
    # and Rich exception handlers can print database data even with error masking on.
    # Do not do this in build_server: an in-process caller owns its logging policy.
    logging.basicConfig(handlers=[logging.NullHandler()], force=True)
    logging.disable(logging.CRITICAL)
    parser = _SafeArgumentParser(
        prog="service-catalog", description="Read-only SQLite service MCP server"
    )
    parser.add_argument("--database", type=Path, required=True, help="Absolute existing SQLite DB")
    args = parser.parse_args(argv)
    if not args.database.is_absolute():
        parser.error("--database must be an absolute path")
    try:
        build_server(args.database).run(transport="stdio", show_banner=False, log_level=None)
    except KeyboardInterrupt:
        return
    except Exception:
        # Only this fixed diagnostic is allowed on stderr, never an exception/path.
        sys.stderr.write(
            "service-catalog: startup or execution failed; verify the database and retry.\n"
        )
        raise SystemExit(1) from None


if __name__ == "__main__":
    main()
