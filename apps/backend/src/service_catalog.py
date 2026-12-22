"""Validated CSV snapshots in SQLite, with legacy and bounded search adapters."""

import csv
import json
import math
import os
import re
import sqlite3
import unicodedata
from collections.abc import Generator
from contextlib import contextmanager
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Lock
from typing import Annotated, Literal

from pydantic import (
    BaseModel,
    ConfigDict,
    Field,
    PrivateAttr,
    StringConstraints,
    field_validator,
    model_validator,
)

from .errors import BackendError

_DEMO_DATA_PATH = (
    Path(__file__).resolve().parent.parent.parent.parent / "sample-data" / "services.csv"
)
_DEFAULT_DB_PATH = Path(__file__).resolve().parent.parent / "data" / "services.db"
_CSV_COLUMNS = (
    "serviceId",
    "serviceName",
    "categories",
    "regions",
    "benefitPrice",
    "requiredPoints",
    "tags",
    "summary",
    "detailUrl",
    "usageCount",
    "reviewRating",
)
_JSON_COLUMNS = ("categories", "regions", "tags")
_COLUMN_TYPES = (
    "TEXT",
    "TEXT",
    "TEXT",
    "TEXT",
    "INTEGER",
    "INTEGER",
    "TEXT",
    "TEXT",
    "TEXT",
    "INTEGER",
    "REAL",
)
MAX_NUMBER = 9_007_199_254_740_991
SortOrder = Literal["popular", "price_asc", "price_desc", "rating_desc"]
SortBy = Literal["price_asc", "price_desc", "rating_desc", "popularity_desc"]
SearchLabel = Annotated[
    str, StringConstraints(strip_whitespace=True, min_length=1, max_length=4000)
]
QueryText = Annotated[str, Field(max_length=4000)]
SearchNumber = Annotated[int, Field(ge=0, le=MAX_NUMBER)]
_ORDER_BY = {
    "price_asc": "benefitPrice ASC NULLS LAST",
    "price_desc": "benefitPrice DESC NULLS LAST",
    "rating_desc": "reviewRating DESC NULLS LAST",
    "popularity_desc": "usageCount DESC NULLS LAST",
}
_CREATE_TABLE = f"""
    CREATE TABLE services (
        serviceId TEXT PRIMARY KEY NOT NULL CHECK (length(trim(serviceId)) > 0),
        serviceName TEXT NOT NULL,
        categories TEXT NOT NULL CHECK (json_valid(categories) AND json_type(categories) = 'array'),
        regions TEXT NOT NULL CHECK (json_valid(regions) AND json_type(regions) = 'array'),
        benefitPrice INTEGER CHECK (benefitPrice BETWEEN 0 AND {MAX_NUMBER}),
        requiredPoints INTEGER CHECK (requiredPoints BETWEEN 0 AND {MAX_NUMBER}),
        tags TEXT NOT NULL CHECK (json_valid(tags) AND json_type(tags) = 'array'),
        summary TEXT NOT NULL,
        detailUrl TEXT NOT NULL,
        usageCount INTEGER NOT NULL CHECK (usageCount BETWEEN 0 AND {MAX_NUMBER}),
        reviewRating REAL CHECK (reviewRating BETWEEN 0 AND 5)
    )
"""


def normalize(value: str) -> str:
    return unicodedata.normalize("NFKC", value).casefold()


def catalog_unavailable() -> BackendError:
    return BackendError(503, "service_data_unavailable", "Service data is unavailable.")


class DemoServiceCandidate(BaseModel):
    """Existing snake-case endpoint contract; JSON arrays remain Python lists here."""

    model_config = ConfigDict(extra="forbid", frozen=True, strict=True)

    id: str = Field(min_length=1)
    name: str
    description: str
    categories: list[str]
    regions: list[str]
    benefit_price: SearchNumber | None
    required_points: SearchNumber | None
    tags: list[str]
    detail_url: str
    usage_count: SearchNumber
    review_rating: float | None = Field(ge=0, le=5, allow_inf_nan=False)
    # Keep CSV JSON spelling/spacing without changing the existing public model.
    _json_text: dict[str, str] = PrivateAttr(default_factory=dict)


class ServiceRow(BaseModel):
    """Exact CSV/UI fields. Array-valued columns deliberately remain JSON TEXT."""

    model_config = ConfigDict(extra="forbid", frozen=True, strict=True)

    serviceId: str = Field(min_length=1)
    serviceName: str
    categories: str
    regions: str
    benefitPrice: SearchNumber | None
    requiredPoints: SearchNumber | None
    tags: str
    summary: str
    detailUrl: str
    usageCount: SearchNumber
    reviewRating: float | None = Field(ge=0, le=5, allow_inf_nan=False)

    @field_validator("serviceId")
    @classmethod
    def validate_service_id(cls, value: str) -> str:
        if not value.strip():
            raise ValueError("serviceId must not be empty or whitespace")
        return value

    @field_validator("categories", "regions", "tags")
    @classmethod
    def validate_json_labels(cls, value: str) -> str:
        _parse_labels(value)
        return value


class ServiceSearchResult(BaseModel):
    model_config = ConfigDict(extra="forbid", frozen=True, strict=True)

    rows: list[ServiceRow] = Field(max_length=20)
    total_count: SearchNumber
    truncated: bool

    @model_validator(mode="after")
    def validate_counts(self) -> "ServiceSearchResult":
        if self.total_count < len(self.rows):
            raise ValueError("total_count must be at least the number of rows")
        if self.truncated != (self.total_count > len(self.rows)):
            raise ValueError("truncated must reflect whether total_count exceeds the row count")
        return self


class ServiceSearchFilters(BaseModel):
    """Legacy contract: OR within every label field, AND across fields; no row limit."""

    model_config = ConfigDict(extra="forbid", frozen=True, strict=True)

    categories: list[SearchLabel] = Field(default_factory=list)
    regions: list[SearchLabel] = Field(default_factory=list)
    tags: list[SearchLabel] = Field(default_factory=list)
    keywords: list[SearchLabel] = Field(default_factory=list)
    min_price: SearchNumber | None = None
    max_price: SearchNumber | None = None
    min_points: SearchNumber | None = None
    max_points: SearchNumber | None = None
    sort_order: SortOrder | None = None

    @model_validator(mode="after")
    def validate_ranges(self) -> "ServiceSearchFilters":
        for minimum, maximum in (
            (self.min_price, self.max_price),
            (self.min_points, self.max_points),
        ):
            if minimum is not None and maximum is not None and minimum > maximum:
                raise ValueError("Invalid service search range")
        return self


class _SearchParameters(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)

    categories: list[QueryText] | None = None
    regions: list[QueryText] | None = None
    tags: list[QueryText] | None = None
    keyword: QueryText | None = None
    min_price: SearchNumber | None = None
    max_price: SearchNumber | None = None
    max_points: SearchNumber | None = None
    sort_by: SortBy = "price_asc"
    limit: int = Field(default=20, ge=1, le=20)

    @model_validator(mode="after")
    def validate_range(self) -> "_SearchParameters":
        if (
            self.min_price is not None
            and self.max_price is not None
            and self.min_price > self.max_price
        ):
            raise ValueError("min_price must not exceed max_price")
        return self


class ServiceSearchContext(_SearchParameters):
    """Complete arguments of the last validated successful MCP search."""

    model_config = ConfigDict(extra="forbid", strict=True, frozen=True)

    categories: list[QueryText] = Field(default_factory=list)
    regions: list[QueryText] = Field(default_factory=list)
    tags: list[QueryText] = Field(default_factory=list)

    @classmethod
    def from_arguments(cls, arguments: object) -> "ServiceSearchContext":
        parameters = _SearchParameters.model_validate(arguments).model_dump()
        for field in ("categories", "regions", "tags"):
            parameters[field] = parameters[field] or []
        return cls.model_validate(parameters)


class RemoveLabelFilter(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True, frozen=True)

    type: Literal["remove_filter"]
    field: Literal["categories", "regions", "tags"]
    value: Annotated[str, StringConstraints(min_length=1, max_length=4000)]


class RemoveScalarFilter(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True, frozen=True)

    type: Literal["remove_filter"]
    field: Literal["keyword", "min_price", "max_price", "max_points"]


class SetSearchSort(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True, frozen=True)

    type: Literal["set_sort"]
    sort_by: SortBy


type RemoveSearchFilter = Annotated[
    RemoveLabelFilter | RemoveScalarFilter, Field(discriminator="field")
]
ServiceSearchAction = Annotated[RemoveSearchFilter | SetSearchSort, Field(discriminator="type")]


def _parse_number(value: str, *, nullable: bool = True) -> int | None:
    if value == "" and nullable:
        return None
    if not re.fullmatch(r"[0-9]+", value):
        raise ValueError("Expected a nonnegative integer")
    number = int(value)
    if number > MAX_NUMBER:
        raise ValueError("Integer exceeds the safe integer range")
    return number


def _parse_labels(value: str) -> list[str]:
    labels = json.loads(value)
    if not isinstance(labels, list) or any(not isinstance(label, str) for label in labels):
        raise ValueError("Expected a JSON array of strings")
    return labels


def get_demo_candidates() -> list[DemoServiceCandidate]:
    """Read UTF-8 (optionally BOM) CSV; reject the entire source on any invalid row."""
    path = Path(os.environ.get("SERVICE_SEARCH_DATA_PATH", _DEMO_DATA_PATH))
    with path.open(encoding="utf-8-sig", newline="") as source:
        reader = csv.DictReader(source, strict=True)
        if (
            reader.fieldnames is None
            or len(reader.fieldnames) != len(_CSV_COLUMNS)
            or set(reader.fieldnames) != set(_CSV_COLUMNS)
        ):
            raise ValueError("Invalid demo CSV columns")
        items = []
        seen = set()
        for row in reader:
            if None in row or any(value is None for value in row.values()):
                raise ValueError("Invalid demo CSV row")
            if not row["serviceId"].strip() or row["serviceId"] in seen:
                raise ValueError("Empty or duplicate serviceId")
            seen.add(row["serviceId"])
            rating = float(row["reviewRating"]) if row["reviewRating"] else None
            if rating is not None and not math.isfinite(rating):
                raise ValueError("reviewRating must be finite")
            item = DemoServiceCandidate(
                id=row["serviceId"],
                name=row["serviceName"],
                description=row["summary"],
                categories=_parse_labels(row["categories"]),
                regions=_parse_labels(row["regions"]),
                benefit_price=_parse_number(row["benefitPrice"]),
                required_points=_parse_number(row["requiredPoints"]),
                tags=_parse_labels(row["tags"]),
                detail_url=row["detailUrl"],
                usage_count=_parse_number(row["usageCount"], nullable=False),
                review_rating=rating,
            )
            item._json_text.update({column: row[column] for column in _JSON_COLUMNS})
            items.append(item)
        return items


def _prepare_rows(items: list[DemoServiceCandidate]) -> list[tuple[object, ...]]:
    rows = []
    seen = set()
    for original in items:
        # Lists can still be mutated inside frozen Pydantic models. Revalidate at import.
        item = DemoServiceCandidate.model_validate(original.model_dump())
        if not item.id.strip() or item.id in seen:
            raise ValueError("Empty or duplicate serviceId")
        seen.add(item.id)
        arrays = {}
        for column in _JSON_COLUMNS:
            labels = getattr(item, column)
            raw = original._json_text.get(column)
            arrays[column] = (
                raw
                if raw is not None and _parse_labels(raw) == labels
                else json.dumps(labels, ensure_ascii=False)
            )
        rows.append(
            (
                item.id,
                item.name,
                arrays["categories"],
                arrays["regions"],
                item.benefit_price,
                item.required_points,
                arrays["tags"],
                item.description,
                item.detail_url,
                item.usage_count,
                item.review_rating,
            )
        )
    return rows


def _connect(path: Path, *, readonly: bool) -> sqlite3.Connection:
    connection = sqlite3.connect(path.as_uri() + ("?mode=ro" if readonly else "?mode=rw"), uri=True)
    connection.row_factory = sqlite3.Row
    connection.create_function("normalize", 1, normalize, deterministic=True)
    return connection


def _distinct_labels(connection: sqlite3.Connection, column: str) -> list[str]:
    if column not in _JSON_COLUMNS:
        raise ValueError("Not a service label column")
    return [
        row[0]
        for row in connection.execute(
            f"SELECT DISTINCT label.value FROM services, json_each(services.{column}) AS label "
            "ORDER BY label.value COLLATE BINARY"
        )
    ]


def _label_clause(column: str, labels: list[str]) -> tuple[str, list[object]]:
    if column not in _JSON_COLUMNS or not labels:
        raise ValueError("Expected a service label column and nonempty labels")
    normalized = list(dict.fromkeys(normalize(label) for label in labels))
    placeholders = ", ".join("?" for _ in normalized)
    return (
        f"EXISTS (SELECT 1 FROM json_each(services.{column}) AS label "
        f"WHERE normalize(label.value) IN ({placeholders}))",
        list(normalized),
    )


def _candidate(row: sqlite3.Row) -> DemoServiceCandidate:
    return DemoServiceCandidate(
        id=row["serviceId"],
        name=row["serviceName"],
        description=row["summary"],
        categories=json.loads(row["categories"]),
        regions=json.loads(row["regions"]),
        benefit_price=row["benefitPrice"],
        required_points=row["requiredPoints"],
        tags=json.loads(row["tags"]),
        detail_url=row["detailUrl"],
        usage_count=row["usageCount"],
        review_rating=row["reviewRating"],
    )


class ServiceCatalog:
    def __init__(self, items: list[DemoServiceCandidate]):
        """Create an isolated, temporary on-disk database (never the application DB)."""
        temporary = TemporaryDirectory(prefix="service-catalog-")
        self._initialize(Path(temporary.name) / "services.db", temporary=temporary)
        try:
            self._replace_items(items)
        except Exception:
            self.close()
            raise

    def _initialize(
        self,
        path: Path,
        *,
        readonly: bool = True,
        temporary: TemporaryDirectory | None = None,
    ) -> None:
        self.database_path = path.expanduser().resolve()
        self._temporary = temporary
        self._readonly = readonly
        self._closed = False
        self._lock = Lock()
        self.vocabulary: frozenset[str] = frozenset()

    def _replace_items(self, items: list[DemoServiceCandidate]) -> None:
        rows = _prepare_rows(items)
        self.database_path.parent.mkdir(parents=True, exist_ok=True)
        # An explicit transaction includes DDL: failed imports leave the old snapshot intact.
        connection = sqlite3.connect(self.database_path)
        try:
            connection.execute("BEGIN IMMEDIATE")
            connection.execute("DROP TABLE IF EXISTS services")
            connection.execute(_CREATE_TABLE)
            placeholders = ", ".join("?" for _ in _CSV_COLUMNS)
            connection.executemany(
                f"INSERT INTO services ({', '.join(_CSV_COLUMNS)}) VALUES ({placeholders})", rows
            )
            connection.commit()
        except Exception:
            connection.rollback()
            raise
        finally:
            connection.close()
        self._load_vocabulary()

    def _load_vocabulary(self) -> None:
        with self._connection() as connection:
            self.vocabulary = frozenset(
                normalize(label)
                for column in _JSON_COLUMNS
                for label in _distinct_labels(connection, column)
                if label.strip()
            )

    @classmethod
    def from_csv(cls) -> "ServiceCatalog":
        """Authoritatively replace the persistent snapshot on every HTTP app startup.

        SERVICE_SEARCH_DATA_PATH selects only the CSV. SERVICE_SEARCH_DB_PATH selects
        the DB, defaulting to apps/backend/data/services.db regardless of working directory.
        """
        try:
            items = get_demo_candidates()
            catalog = cls.__new__(cls)
            catalog._initialize(Path(os.environ.get("SERVICE_SEARCH_DB_PATH", _DEFAULT_DB_PATH)))
            catalog._replace_items(items)
            return catalog
        except (OSError, UnicodeError, csv.Error, ValueError, sqlite3.Error):
            raise catalog_unavailable() from None

    @classmethod
    def from_database(cls, database_path: str | Path, *, readonly: bool = True) -> "ServiceCatalog":
        """Open an existing snapshot without reading CSV, creating a DB, or rebuilding it."""
        catalog = cls.__new__(cls)
        catalog._initialize(Path(database_path), readonly=readonly)
        with catalog._connection() as connection:
            columns = connection.execute("PRAGMA table_info(services)").fetchall()
            actual = [(column["name"], column["type"]) for column in columns]
            if actual != list(zip(_CSV_COLUMNS, _COLUMN_TYPES, strict=True)):
                raise catalog_unavailable()
        catalog._load_vocabulary()
        return catalog

    @contextmanager
    def _connection(self) -> Generator[sqlite3.Connection, None, None]:
        # Each operation owns its connection on its own thread; close waits for readers.
        with self._lock:
            if self._closed:
                raise catalog_unavailable()
            try:
                connection = _connect(self.database_path, readonly=self._readonly)
                try:
                    yield connection
                finally:
                    connection.close()
            except sqlite3.Error:
                raise catalog_unavailable() from None

    def require_ready(self) -> None:
        with self._connection() as connection:
            connection.execute("SELECT count(*) FROM services").fetchone()

    def list_categories(self) -> list[str]:
        with self._connection() as connection:
            return _distinct_labels(connection, "categories")

    def list_regions(self) -> list[str]:
        with self._connection() as connection:
            return _distinct_labels(connection, "regions")

    def list_tags(self) -> list[str]:
        with self._connection() as connection:
            return _distinct_labels(connection, "tags")

    def search(
        self,
        categories: list[str] | None = None,
        regions: list[str] | None = None,
        tags: list[str] | None = None,
        keyword: str | None = None,
        min_price: int | None = None,
        max_price: int | None = None,
        max_points: int | None = None,
        sort_by: SortBy = "price_asc",
        limit: int = 20,
    ) -> ServiceSearchResult:
        """Bounded MCP search: category/region OR, tags ALL, AND across fields.

        Unknown labels are errors. Comparisons use NFKC+casefold without changing display.
        Keyword is a literal substring of serviceName OR summary, never other fields.
        """
        parameters = _SearchParameters(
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
        clauses = []
        values: list[object] = []
        with self._connection() as connection:
            # Keep validation, COUNT, and rows on one read snapshot during startup replacement.
            connection.execute("BEGIN")
            for column, labels in (
                ("categories", parameters.categories),
                ("regions", parameters.regions),
                ("tags", parameters.tags),
            ):
                if not labels:
                    continue
                allowed = _distinct_labels(connection, column)
                allowed_normalized = {normalize(label) for label in allowed}
                unknown = [label for label in labels if normalize(label) not in allowed_normalized]
                if unknown:
                    raise ValueError(
                        f"Unknown {column}: {unknown!r}. Allowed values: "
                        f"{json.dumps(allowed, ensure_ascii=False)}"
                    )
                groups = (
                    [[label] for label in dict.fromkeys(labels)] if column == "tags" else [labels]
                )
                for group in groups:
                    clause, bound = _label_clause(column, group)
                    clauses.append(clause)
                    values.extend(bound)
            for column, operator, value in (
                ("benefitPrice", ">=", parameters.min_price),
                ("benefitPrice", "<=", parameters.max_price),
                ("requiredPoints", "<=", parameters.max_points),
            ):
                if value is not None:
                    clauses.append(f"{column} {operator} ?")
                    values.append(value)
            if parameters.keyword is not None:
                literal = normalize(parameters.keyword)
                for original, escaped in (("\\", "\\\\"), ("%", "\\%"), ("_", "\\_")):
                    literal = literal.replace(original, escaped)
                clauses.append(
                    "(normalize(serviceName) LIKE ? ESCAPE '\\' "
                    "OR normalize(summary) LIKE ? ESCAPE '\\')"
                )
                values.extend([f"%{literal}%", f"%{literal}%"])
            where = " WHERE " + " AND ".join(clauses) if clauses else ""
            total = connection.execute(f"SELECT count(*) FROM services{where}", values).fetchone()[
                0
            ]
            rows = connection.execute(
                f"SELECT {', '.join(_CSV_COLUMNS)} FROM services{where} "
                f"ORDER BY {_ORDER_BY[parameters.sort_by]}, serviceId ASC LIMIT ?",
                [*values, parameters.limit],
            ).fetchall()
        result_rows = [ServiceRow.model_validate(dict(row)) for row in rows]
        return ServiceSearchResult(
            rows=result_rows, total_count=total, truncated=total > len(result_rows)
        )

    def search_services(self, filters: ServiceSearchFilters) -> list[DemoServiceCandidate]:
        """Compatibility: unrestricted count, source order, legacy tag OR/keywords."""
        clauses = []
        values: list[object] = []
        for column, labels in (
            ("categories", filters.categories),
            ("regions", filters.regions),
            ("tags", filters.tags),
        ):
            if labels:
                clause, bound = _label_clause(column, list(labels))
                clauses.append(clause)
                values.extend(bound)
        for column, operator, value in (
            ("benefitPrice", ">=", filters.min_price),
            ("benefitPrice", "<=", filters.max_price),
            ("requiredPoints", ">=", filters.min_points),
            ("requiredPoints", "<=", filters.max_points),
        ):
            if value is not None:
                clauses.append(f"{column} {operator} ?")
                values.append(value)
        label_text = " || ' ' || ".join(
            f"coalesce((SELECT group_concat(value, ' ') FROM json_each(services.{column})), '')"
            for column in _JSON_COLUMNS
        )
        for keyword in filters.keywords:
            clauses.append(
                f"instr(normalize(serviceName || ' ' || summary || ' ' || {label_text}), ?) > 0"
            )
            values.append(normalize(keyword))
        where = " WHERE " + " AND ".join(clauses) if clauses else ""
        sort_by = "popularity_desc" if filters.sort_order == "popular" else filters.sort_order
        order = f"{_ORDER_BY[sort_by]}, rowid" if sort_by else "rowid"
        with self._connection() as connection:
            rows = connection.execute(
                f"SELECT {', '.join(_CSV_COLUMNS)} FROM services{where} ORDER BY {order}", values
            ).fetchall()
        return [_candidate(row) for row in rows]

    def close(self) -> None:
        with self._lock:
            self._closed = True
            if self._temporary is not None:
                self._temporary.cleanup()
                self._temporary = None


def require_catalog(catalog: ServiceCatalog | None) -> ServiceCatalog:
    if catalog is None:
        raise catalog_unavailable()
    return catalog
