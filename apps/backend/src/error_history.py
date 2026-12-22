"""Bounded local error history and a local-only inspection command."""

import argparse
import json
import os
import sqlite3
from contextlib import closing
from datetime import UTC, datetime, timedelta
from pathlib import Path


class ErrorHistory:
    def __init__(self, path: Path, *, max_rows: int = 10000, retention_days: int = 30):
        self.path = path.resolve()
        self.max_rows = max_rows
        self.retention_days = retention_days

    def initialize(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        with closing(sqlite3.connect(self.path, timeout=1)) as db, db:
            db.execute(
                "CREATE TABLE IF NOT EXISTS errors ("
                "id INTEGER PRIMARY KEY, timestamp TEXT NOT NULL, event TEXT NOT NULL, "
                "operation TEXT NOT NULL, error_code TEXT NOT NULL, payload TEXT NOT NULL)"
            )
            db.execute("CREATE INDEX IF NOT EXISTS errors_timestamp ON errors(timestamp)")
            self._prune(db)

    def _prune(self, db: sqlite3.Connection) -> None:
        cutoff = (datetime.now(UTC) - timedelta(days=self.retention_days)).isoformat()
        db.execute("DELETE FROM errors WHERE timestamp < ?", (cutoff,))
        db.execute(
            "DELETE FROM errors WHERE id NOT IN (SELECT id FROM errors ORDER BY id DESC LIMIT ?)",
            (self.max_rows,),
        )

    def append(self, payload: dict) -> None:
        with closing(sqlite3.connect(self.path, timeout=1)) as db, db:
            db.execute(
                "INSERT INTO errors(timestamp,event,operation,error_code,payload) "
                "VALUES (?,?,?,?,?)",
                (
                    payload["timestamp"],
                    payload["event"],
                    payload.get("operation", "unknown"),
                    payload.get("error_code", ""),
                    json.dumps(payload, ensure_ascii=True),
                ),
            )
            self._prune(db)

    def read(self, *, limit: int = 20, summary: bool = False) -> list[dict]:
        # Inspection never creates an empty database or changes existing history.
        with closing(sqlite3.connect(self.path.as_uri() + "?mode=ro", uri=True)) as db:
            db.row_factory = sqlite3.Row
            if summary:
                return [
                    dict(row)
                    for row in db.execute(
                        "SELECT event, operation, error_code, COUNT(*) AS count FROM errors "
                        "GROUP BY event,operation,error_code ORDER BY count DESC LIMIT ?",
                        (limit,),
                    )
                ]
            return [
                json.loads(row["payload"])
                for row in db.execute(
                    "SELECT payload FROM errors ORDER BY id DESC LIMIT ?", (limit,)
                )
            ]


def main() -> None:
    from dotenv import dotenv_values

    from .settings import Settings

    parser = argparse.ArgumentParser(description="Inspect local error history (no network calls).")
    parser.add_argument("--summary", action="store_true")
    parser.add_argument(
        "--env-file", type=Path, help="Read LOG_DIRECTORY from this environment file."
    )
    parser.add_argument("--directory", type=Path, help="Override the configured log directory.")
    parser.add_argument("--limit", type=int, default=20, choices=range(1, 1001), metavar="1..1000")
    args = parser.parse_args()
    file_directory = None
    if args.env_file:
        try:
            with args.env_file.open(encoding="utf-8-sig") as stream:
                file_directory = dotenv_values(stream=stream, interpolate=False).get(
                    "LOG_DIRECTORY"
                )
        except OSError:
            parser.exit(1, "The selected environment file could not be read.\n")
    directory = args.directory or Path(
        os.environ.get("LOG_DIRECTORY") or file_directory or Settings().log_directory
    )
    history = ErrorHistory(directory / "errors.sqlite3")
    try:
        rows = history.read(limit=args.limit, summary=args.summary)
    except (OSError, sqlite3.Error):
        parser.exit(1, "Error history is unavailable; check the log directory and permissions.\n")
    print(json.dumps(rows, indent=2))


if __name__ == "__main__":
    main()
