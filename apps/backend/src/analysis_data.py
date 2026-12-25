"""Validated, versioned SQLite snapshots of the CSVs described by ontology.json."""

import csv
import hashlib
import json
import os
import re
import sqlite3
import sys
import tempfile
from contextlib import closing
from datetime import date, datetime
from decimal import Decimal, InvalidOperation
from itertools import islice
from pathlib import Path

from .errors import BackendError

REPOSITORY = Path(__file__).resolve().parent.parent.parent.parent
ONTOLOGY_FILE = "ontology.json"
# Bump when parsing or normalization changes so cached snapshots are rebuilt.
LOADER_VERSION = b"analysis-loader-2"
IDENTIFIER = re.compile(r"\A[A-Za-z][A-Za-z0-9_]{0,63}\Z")
SQL_TYPES = {
    "Integer": "INTEGER",
    "Decimal": "REAL",
    "Date": "TEXT",
    "DateTime": "TEXT",
    "String": "TEXT",
}
NUMERIC_TYPES = {"Integer", "Decimal"}
TYPE_STORAGE = {
    "Integer": "SQLite INTEGER (64-bit).",
    "Decimal": "SQLite REAL (float).",
    "Date": "SQLite TEXT 'YYYY-MM-DD'.",
    "DateTime": "SQLite TEXT 'YYYY-MM-DDTHH:MM:SS' with optional '.ffffff'; no timezone (naive).",
    "String": "SQLite TEXT.",
}
INTEGER = re.compile(r"-?(?:0|[1-9][0-9]*)")
DECIMAL = re.compile(r"[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?")
DATE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")
DATETIME = re.compile(
    r"[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}(?::[0-9]{2}(?:\.[0-9]{1,6})?)?"
)
NUMBER = re.compile(r"-?[0-9]+(?:\.[0-9]+)?")
RANGE = re.compile(rf"({NUMBER.pattern})-({NUMBER.pattern})")
INTEGER_LIMIT = 2**63
BATCH_ROWS = 10_000


def _identifier(value: object, label: str) -> str:
    if not isinstance(value, str) or not IDENTIFIER.fullmatch(value):
        raise ValueError(
            f"Invalid {label} {value!r}: use 1-64 ASCII letters, digits or underscores, "
            "starting with a letter."
        )
    if value.lower().startswith("sqlite_"):
        raise ValueError(f"Invalid {label} {value!r}: the sqlite_ prefix is reserved.")
    return value


def _number(value: str, label: str) -> Decimal:
    if not NUMBER.fullmatch(value):
        raise ValueError(f"Invalid numeric constraint for {label}: {value!r}")
    return Decimal(value)


def _schema(ontology: object) -> list[dict]:
    """Validate the ontology contract and return normalized table definitions."""
    if not isinstance(ontology, dict) or not isinstance(ontology.get("entities"), list):
        raise ValueError(f"{ONTOLOGY_FILE} must be a JSON object with an 'entities' list.")
    if not ontology["entities"]:
        raise ValueError(f"{ONTOLOGY_FILE} defines no tables.")
    tables: list[dict] = []
    seen_tables: set[str] = set()
    for entity in ontology["entities"]:
        if not isinstance(entity, dict):
            raise ValueError("Each ontology entity must be a JSON object.")
        name = _identifier(entity.get("name"), "table name")
        if name.lower() in seen_tables:
            raise ValueError(f"Duplicate table name (case-insensitive): {name}")
        seen_tables.add(name.lower())
        source = _identifier(entity.get("source", name), f"source for table {name}")
        properties = entity.get("properties")
        if not isinstance(properties, list) or not properties:
            raise ValueError(f"Table {name} must define a non-empty 'properties' list.")
        columns = []
        seen_columns: set[str] = set()
        for column in properties:
            if not isinstance(column, dict):
                raise ValueError(f"Each property of table {name} must be a JSON object.")
            column_name = _identifier(column.get("name"), f"column name in table {name}")
            label = f"{name}.{column_name}"
            if column_name.lower() in seen_columns:
                raise ValueError(f"Duplicate column name (case-insensitive): {label}")
            seen_columns.add(column_name.lower())
            kind = column.get("type")
            if kind not in SQL_TYPES:
                raise ValueError(
                    f"Unsupported type {kind!r} for {label}; use one of {', '.join(SQL_TYPES)}."
                )
            constraints = column.get("constraints", [])
            if not isinstance(constraints, list) or not all(
                isinstance(item, str) for item in constraints
            ):
                raise ValueError(f"'constraints' for {label} must be a list of strings.")
            primary_key = "PRIMARY_KEY" in constraints
            definition = {
                "name": column_name,
                "label": label,
                "type": kind,
                "primary_key": primary_key,
                "required": primary_key
                or column.get("required") is True
                or "NOT_NULL" in constraints,
                "unique": column.get("unique") is True,
                "checks": [],
                "foreign_key": None,
            }
            for constraint in constraints:
                prefix, _, argument = constraint.partition(":")
                if prefix in {"MIN", "MAX", "RANGE"} and kind not in NUMERIC_TYPES:
                    raise ValueError(f"{prefix} needs an Integer or Decimal column: {label}")
                if prefix == "MIN":
                    definition["checks"].append(f">= {_number(argument, label)}")
                elif prefix == "MAX":
                    definition["checks"].append(f"<= {_number(argument, label)}")
                elif prefix == "RANGE":
                    bounds = RANGE.fullmatch(argument)
                    if not bounds or Decimal(bounds[1]) > Decimal(bounds[2]):
                        raise ValueError(f"RANGE must be 'RANGE:low-high' for {label}")
                    definition["checks"].append(
                        f"BETWEEN {Decimal(bounds[1])} AND {Decimal(bounds[2])}"
                    )
                elif prefix == "FOREIGN_KEY":
                    target_table, dot, target_column = argument.partition(".")
                    if not dot:
                        raise ValueError(f"FOREIGN_KEY must be 'table.column' for {label}")
                    definition["foreign_key"] = (
                        _identifier(target_table, f"foreign-key table for {label}"),
                        _identifier(target_column, f"foreign-key column for {label}"),
                    )
            columns.append(definition)
        tables.append({"name": name, "source": source, "columns": columns, "entity": entity})
    by_name = {table["name"]: table for table in tables}
    for table in tables:
        keys = [column for column in table["columns"] if column["primary_key"]]
        table["primary_key"] = [column["name"] for column in keys]
        for column in table["columns"]:
            if not column["foreign_key"]:
                continue
            target_table, target_name = column["foreign_key"]
            parent = by_name.get(target_table)
            target = (
                next((item for item in parent["columns"] if item["name"] == target_name), None)
                if parent
                else None
            )
            if target is None:
                raise ValueError(
                    f"{column['label']} references {target_table}.{target_name}, "
                    "which is not defined in the ontology."
                )
            parent_keys = [item for item in parent["columns"] if item["primary_key"]]
            if not (target["unique"] or parent_keys == [target]):
                raise ValueError(
                    f"{column['label']} references {target_table}.{target_name}, which must be "
                    "that table's only PRIMARY_KEY column or marked unique."
                )
            if target["type"] != column["type"]:
                raise ValueError(
                    f"{column['label']} ({column['type']}) and {target_table}.{target_name} "
                    f"({target['type']}) must have the same type."
                )
    return tables


def _cell(value: str, column: dict) -> str | int | float | None:
    if value == "":
        if column["required"]:
            raise ValueError(f"missing required value in column {column['name']}")
        return None
    kind = column["type"]
    try:
        if kind == "Integer":
            if not INTEGER.fullmatch(value) or not -INTEGER_LIMIT <= int(value) < INTEGER_LIMIT:
                raise ValueError
            return int(value)
        if kind == "Decimal":
            number = float(Decimal(value)) if DECIMAL.fullmatch(value) else float("nan")
            if number != number or number in {float("inf"), float("-inf")}:
                raise ValueError
            return number
        if kind == "Date":
            if not DATE.fullmatch(value):
                raise ValueError
            return date.fromisoformat(value).isoformat()
        if kind == "DateTime":
            if not DATETIME.fullmatch(value):
                raise ValueError
            return datetime.fromisoformat(value).isoformat()
    except (ValueError, ArithmeticError):
        expected = {
            "Integer": "a 64-bit integer",
            "Decimal": "a finite decimal number",
            "Date": "an ISO date YYYY-MM-DD",
            "DateTime": "a naive ISO datetime YYYY-MM-DD[T ]HH:MM[:SS[.ffffff]] without timezone",
        }[kind]
        raise ValueError(f"column {column['name']} must be {expected}") from None
    return value


def _stream_digest(digest, path: Path) -> None:
    digest.update(f"\0{path.name}\0{path.stat().st_size}\0".encode())
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)


class AnalysisCatalog:
    def __init__(self, data_directory: str = "", database_path: str = ""):
        directory = Path(data_directory).resolve() if data_directory else REPOSITORY / "sample-data"
        self.database_path = (
            Path(database_path).resolve()
            if database_path
            else REPOSITORY / ".analysis" / "sales.db"
        )
        try:
            ontology_path = directory / ONTOLOGY_FILE
            if not ontology_path.is_file():
                raise FileNotFoundError(f"{ONTOLOGY_FILE} was not found in {directory}")
            ontology = json.loads(ontology_path.read_text(encoding="utf-8-sig"))
            tables = _schema(ontology)
            digest = hashlib.sha256(LOADER_VERSION)
            _stream_digest(digest, ontology_path)
            sources = {}
            for table in tables:
                source = directory / f"{table['source']}.csv"
                if not source.is_file():
                    raise FileNotFoundError(
                        f"{source.name} for table {table['name']} was not found in {directory}"
                    )
                _stream_digest(digest, source)
                sources[table["name"]] = source
            self.data_version = digest.hexdigest()
            self.database_path.parent.mkdir(parents=True, exist_ok=True)
            if not self._current_snapshot():
                self._build(tables, sources)
            with closing(sqlite3.connect(self.database_path)) as connection:
                counts = {
                    table["name"]: connection.execute(
                        f'SELECT COUNT(*) FROM "{table["name"]}"'
                    ).fetchone()[0]
                    for table in tables
                }
            self.table_names = tuple(table["name"] for table in tables)
            self.context = {
                "tables": [
                    {
                        "name": table["name"],
                        "description": table["entity"].get("description", ""),
                        "row_count": counts[table["name"]],
                        "primary_key": table["primary_key"],
                        "columns": [
                            {
                                key: column[key]
                                for key in (
                                    "name",
                                    "type",
                                    "description",
                                    "constraints",
                                    "aggregation",
                                    "defaultAggregation",
                                )
                                if key in column
                            }
                            for column in table["entity"]["properties"]
                        ],
                    }
                    for table in tables
                ],
                "type_storage": {
                    kind: TYPE_STORAGE[kind]
                    for kind in SQL_TYPES
                    if any(
                        column["type"] == kind for table in tables for column in table["columns"]
                    )
                },
                "relationships": [
                    item for item in ontology.get("relationships", []) if isinstance(item, dict)
                ],
                "measures": [
                    {key: value for key, value in measure.items() if key != "dax"}
                    for measure in ontology.get("measures", [])
                    if isinstance(measure, dict)
                ],
                "business_rules": [
                    {key: value for key, value in rule.items() if key != "rule"}
                    for rule in ontology.get("businessRules", [])
                    if isinstance(rule, dict)
                ],
                "data_version": self.data_version,
                "warning": (
                    "Rows come only from the loaded CSV files. Do not assume business facts, "
                    "real-world causation or data quality beyond what the data shows."
                ),
            }
        except (
            OSError,
            ValueError,
            KeyError,
            TypeError,
            AttributeError,
            csv.Error,
            sqlite3.Error,
            InvalidOperation,
        ) as error:
            raise BackendError(
                503,
                "analysis_data_unavailable",
                "The analysis CSVs or ontology could not be loaded. Check their schema and values.",
            ) from error

    def _current_snapshot(self) -> bool:
        if not self.database_path.is_file():
            return False
        with closing(sqlite3.connect(self.database_path)) as connection:
            exists = connection.execute(
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name='_analysis_metadata'"
            ).fetchone()
            if not exists:
                return False
            row = connection.execute("SELECT version FROM _analysis_metadata").fetchone()
            return row is not None and row[0] == self.data_version

    @staticmethod
    def _create_table(table: dict) -> str:
        definitions = []
        single_key = len(table["primary_key"]) == 1
        for column in table["columns"]:
            name = column["name"]
            definition = f'"{name}" {SQL_TYPES[column["type"]]}'
            if column["primary_key"] and single_key:
                definition += " PRIMARY KEY"
            elif column["unique"]:
                definition += " UNIQUE"
            if column["required"]:
                definition += " NOT NULL"
            for check in column["checks"]:
                definition += f' CHECK ("{name}" {check})'
            if column["foreign_key"]:
                target_table, target_column = column["foreign_key"]
                definition += (
                    f' REFERENCES "{target_table}"("{target_column}") DEFERRABLE INITIALLY DEFERRED'
                )
            definitions.append(definition)
        if len(table["primary_key"]) > 1:
            keys = ", ".join(f'"{name}"' for name in table["primary_key"])
            definitions.append(f"PRIMARY KEY ({keys})")
        return f'CREATE TABLE "{table["name"]}" ({", ".join(definitions)})'

    @staticmethod
    def _rows(table: dict, source: Path):
        expected = [column["name"] for column in table["columns"]]
        with source.open(encoding="utf-8-sig", newline="") as handle:
            reader = csv.reader(handle)
            header = next(reader, None)
            if header is None:
                raise ValueError(f"{source.name} is empty; a header row is required.")
            missing = [name for name in expected if name not in header]
            unexpected = [name for name in header if name not in expected]
            if missing or unexpected or len(header) != len(set(header)):
                raise ValueError(
                    f"{source.name} header does not match table {table['name']}: "
                    f"missing={missing}, unexpected={unexpected}, duplicates="
                    f"{sorted({name for name in header if header.count(name) > 1})}"
                )
            positions = [header.index(name) for name in expected]
            for row in reader:
                if not row:
                    continue
                if len(row) != len(header):
                    raise ValueError(
                        f"{source.name} line {reader.line_num}: expected {len(header)} fields, "
                        f"found {len(row)}."
                    )
                try:
                    yield tuple(
                        _cell(row[position], column)
                        for position, column in zip(positions, table["columns"], strict=True)
                    )
                except ValueError as error:
                    raise ValueError(f"{source.name} line {reader.line_num}: {error}") from None

    @staticmethod
    def _batch(rows, source: Path) -> list[tuple]:
        try:
            return list(islice(rows, BATCH_ROWS))
        except UnicodeDecodeError:
            raise ValueError(f"{source.name} is not valid UTF-8.") from None

    def _build(self, tables: list[dict], sources: dict[str, Path]) -> None:
        descriptor, filename = tempfile.mkstemp(
            prefix="sales-", suffix=".db", dir=self.database_path.parent
        )
        os.close(descriptor)
        temporary = Path(filename)
        try:
            with closing(sqlite3.connect(temporary)) as connection, connection:
                connection.execute("PRAGMA foreign_keys=ON")
                for table in tables:
                    connection.execute(self._create_table(table))
                for table in tables:
                    names = ", ".join(f'"{column["name"]}"' for column in table["columns"])
                    placeholders = ", ".join("?" for _ in table["columns"])
                    statement = f'INSERT INTO "{table["name"]}" ({names}) VALUES ({placeholders})'
                    rows = self._rows(table, sources[table["name"]])
                    while batch := self._batch(rows, sources[table["name"]]):
                        try:
                            connection.executemany(statement, batch)
                        except sqlite3.IntegrityError as error:
                            raise sqlite3.IntegrityError(
                                f"{sources[table['name']].name}: {error}"
                            ) from None
                violation = connection.execute("PRAGMA foreign_key_check").fetchone()
                if violation:
                    child, rowid, parent, _ = violation
                    raise sqlite3.IntegrityError(
                        f"Foreign key violation: a row in {child} (SQLite rowid {rowid}) "
                        f"references a value missing from {parent}."
                    )
                connection.execute("CREATE TABLE _analysis_metadata (version TEXT NOT NULL)")
                connection.execute(
                    "INSERT INTO _analysis_metadata VALUES (?)", (self.data_version,)
                )
            os.replace(temporary, self.database_path)
        finally:
            temporary.unlink(missing_ok=True)

    def require_ready(self) -> None:
        try:
            with closing(
                sqlite3.connect(self.database_path.as_uri() + "?mode=ro", uri=True)
            ) as connection:
                if (
                    connection.execute("SELECT version FROM _analysis_metadata").fetchone()[0]
                    != self.data_version
                ):
                    raise ValueError("Analysis snapshot changed")
        except (OSError, ValueError, TypeError, sqlite3.Error) as error:
            raise BackendError(
                503, "analysis_data_unavailable", "The analysis database is not ready."
            ) from error


def validate(data_directory: str) -> int:
    """Build a throwaway snapshot and print a summary; return a process exit code."""
    with tempfile.TemporaryDirectory(prefix="analysis-validate-") as workspace:
        try:
            catalog = AnalysisCatalog(data_directory, str(Path(workspace) / "validate.db"))
        except BackendError as error:
            cause = error.__cause__ or error
            print(f"Analysis data is invalid: {type(cause).__name__}: {cause}", file=sys.stderr)
            return 1
    for table in catalog.context["tables"]:
        print(f"{table['name']}: {table['row_count']} rows, {len(table['columns'])} columns")
    return 0


if __name__ == "__main__":
    raise SystemExit(validate(sys.argv[1] if len(sys.argv) > 1 else ""))
