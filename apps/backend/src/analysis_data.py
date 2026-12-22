"""Validated, versioned CSV snapshots for the analysis demo."""

import csv
import hashlib
import json
import os
import re
import sqlite3
import tempfile
from contextlib import closing
from datetime import date
from decimal import Decimal, InvalidOperation
from pathlib import Path

from .errors import BackendError

REPOSITORY = Path(__file__).resolve().parent.parent.parent.parent
ONTOLOGY_FILE = "powerbi_test_ontology_filled.json"
IDENTIFIER = re.compile(r"\A[A-Za-z][A-Za-z0-9_]{0,63}\Z")
SQL_TYPES = {"Integer": "INTEGER", "Decimal": "REAL", "Date": "TEXT", "String": "TEXT"}


def _identifier(value: object) -> str:
    if not isinstance(value, str) or not IDENTIFIER.fullmatch(value):
        raise ValueError("Invalid ontology identifier")
    return value


def _cell(value: str, column: dict) -> str | int | float | None:
    if value == "":
        if column.get("required"):
            raise ValueError(f"Missing required value: {column['name']}")
        return None
    kind = column["type"]
    if kind == "Integer":
        if not re.fullmatch(r"-?(?:0|[1-9][0-9]*)", value):
            raise ValueError(f"Invalid integer: {column['name']}")
        return int(value)
    if kind == "Decimal":
        number = Decimal(value)
        if not number.is_finite() or not float("-inf") < float(number) < float("inf"):
            raise ValueError(f"Invalid decimal: {column['name']}")
        return float(number)
    if kind == "Date" and date.fromisoformat(value).isoformat() != value:
        raise ValueError(f"Invalid ISO date: {column['name']}")
    return value


class AnalysisCatalog:
    def __init__(self, data_directory: str = "", database_path: str = ""):
        directory = Path(data_directory).resolve() if data_directory else REPOSITORY / "sample-data"
        self.database_path = (
            Path(database_path).resolve()
            if database_path
            else REPOSITORY / ".analysis" / "sales.db"
        )
        try:
            ontology = json.loads((directory / ONTOLOGY_FILE).read_text(encoding="utf-8-sig"))
            entities = ontology["entities"]
            if not isinstance(entities, list) or not entities:
                raise ValueError("The ontology has no tables")
            names = [_identifier(entity["name"]) for entity in entities]
            if len(names) != len(set(names)):
                raise ValueError("Duplicate ontology tables")
            digest = hashlib.sha256((directory / ONTOLOGY_FILE).read_bytes())
            sources = {}
            for entity in entities:
                source = directory / (_identifier(entity.get("source", entity["name"])) + ".csv")
                digest.update(source.read_bytes())
                sources[entity["name"]] = source
            self.data_version = digest.hexdigest()
            self.database_path.parent.mkdir(parents=True, exist_ok=True)
            if not self._current_snapshot():
                self._build(entities, sources)
            with closing(sqlite3.connect(self.database_path)) as connection:
                counts = {
                    name: connection.execute(f'SELECT COUNT(*) FROM "{name}"').fetchone()[0]
                    for name in names
                }
            self.table_names = tuple(names)
            self.context = {
                "tables": [
                    {
                        "name": entity["name"],
                        "description": entity.get("description", ""),
                        "row_count": counts[entity["name"]],
                        "columns": [
                            {
                                key: column[key]
                                for key in (
                                    "name",
                                    "type",
                                    "description",
                                    "constraints",
                                    "aggregation",
                                )
                                if key in column
                            }
                            for column in entity["properties"]
                        ],
                    }
                    for entity in entities
                ],
                "relationships": ontology.get("relationships", []),
                "measures": [
                    {key: value for key, value in measure.items() if key != "dax"}
                    for measure in ontology.get("measures", [])
                ],
                "business_rules": [
                    {key: value for key, value in rule.items() if key != "rule"}
                    for rule in ontology.get("businessRules", [])
                ],
                "data_version": self.data_version,
                "warning": (
                    "These CSVs are synthetic demonstration data, not real business records."
                ),
            }
        except (
            OSError,
            ValueError,
            KeyError,
            TypeError,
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

    def _build(self, entities: list[dict], sources: dict[str, Path]) -> None:
        descriptor, filename = tempfile.mkstemp(
            prefix="sales-", suffix=".db", dir=self.database_path.parent
        )
        os.close(descriptor)
        temporary = Path(filename)
        try:
            with closing(sqlite3.connect(temporary)) as connection, connection:
                connection.execute("PRAGMA foreign_keys=ON")
                for entity in entities:
                    columns = []
                    for column in entity["properties"]:
                        name = _identifier(column["name"])
                        definition = f'"{name}" {SQL_TYPES[column["type"]]}'
                        constraints = column.get("constraints", [])
                        if "PRIMARY_KEY" in constraints:
                            definition += " PRIMARY KEY"
                        elif column.get("unique"):
                            definition += " UNIQUE"
                        if column.get("required"):
                            definition += " NOT NULL"
                        for constraint in constraints:
                            if constraint.startswith("MIN:"):
                                minimum = Decimal(constraint[4:])
                                if not minimum.is_finite():
                                    raise ValueError("Invalid minimum")
                                definition += f' CHECK ("{name}" >= {minimum})'
                            elif constraint.startswith("RANGE:"):
                                lower, upper = map(int, constraint[6:].split("-"))
                                definition += f' CHECK ("{name}" BETWEEN {lower} AND {upper})'
                            elif constraint.startswith("FOREIGN_KEY:"):
                                table, target = map(_identifier, constraint[12:].split("."))
                                definition += (
                                    f' REFERENCES "{table}"("{target}")'
                                    " DEFERRABLE INITIALLY DEFERRED"
                                )
                        columns.append(definition)
                    connection.execute(f'CREATE TABLE "{entity["name"]}" ({", ".join(columns)})')
                for entity in entities:
                    columns = entity["properties"]
                    with sources[entity["name"]].open(encoding="utf-8-sig", newline="") as source:
                        reader = csv.DictReader(source)
                        if reader.fieldnames != [column["name"] for column in columns]:
                            raise ValueError(f"CSV columns do not match ontology: {entity['name']}")
                        rows = []
                        for row in reader:
                            if None in row or any(value is None for value in row.values()):
                                raise ValueError(f"Invalid CSV row: {entity['name']}")
                            rows.append(
                                tuple(_cell(row[column["name"]], column) for column in columns)
                            )
                        placeholders = ", ".join("?" for _ in columns)
                        connection.executemany(
                            f'INSERT INTO "{entity["name"]}" VALUES ({placeholders})', rows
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
