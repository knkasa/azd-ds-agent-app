"""Trusted subprocess entry point. This is a demo worker, NOT a security sandbox."""

import json
import math
import sqlite3
import sys
from datetime import date, datetime
from decimal import Decimal
from pathlib import Path
from time import monotonic

import numpy as np
import pandas as pd

MAX_FILE_BYTES = 2 * 1024 * 1024


def main() -> None:
    script, database, tables_json, deadline_text = sys.argv[1:]
    workspace = Path(script).parent
    tables = set(json.loads(tables_json))
    deadline = float(deadline_text)
    chart_count = 0

    def authorize(action, table, column, database_name, trigger):
        if action == sqlite3.SQLITE_READ:
            return sqlite3.SQLITE_OK if table in tables else sqlite3.SQLITE_DENY
        if action == sqlite3.SQLITE_FUNCTION:
            return sqlite3.SQLITE_DENY if column == "load_extension" else sqlite3.SQLITE_OK
        return (
            sqlite3.SQLITE_OK
            if action in (sqlite3.SQLITE_SELECT, sqlite3.SQLITE_RECURSIVE)
            else sqlite3.SQLITE_DENY
        )

    def read_sql(sql: str, params: tuple | list | dict = ()) -> pd.DataFrame:
        """Execute one read-only query, with explicit time and row limits."""
        query_deadline = min(deadline, monotonic() + 30)
        connection = sqlite3.connect(Path(database).as_uri() + "?mode=ro", uri=True)
        try:
            connection.set_authorizer(authorize)
            connection.set_progress_handler(lambda: monotonic() >= query_deadline, 1000)
            cursor = connection.execute(sql, params)
            if cursor.description is None:
                raise ValueError("SQL must return rows")
            records = cursor.fetchmany(100001)
            if len(records) > 100000:
                raise ValueError("SQL exceeded 100,000 rows; aggregate or filter the query")
            return pd.DataFrame.from_records(
                records, columns=[column[0] for column in cursor.description]
            )
        finally:
            connection.close()

    def scalar(value):
        if isinstance(value, np.generic):
            value = value.item()
        if isinstance(value, (datetime, date)):
            return value.isoformat()
        if isinstance(value, Decimal):
            value = float(value)
        if isinstance(value, float) and not math.isfinite(value):
            raise ValueError("Output contains NaN or infinity; explain or handle it explicitly")
        if value is None or isinstance(value, (str, int, float, bool)):
            return value
        raise ValueError(f"Unsupported output value: {type(value).__name__}")

    def make_table(frame: pd.DataFrame, title: str) -> dict:
        if not isinstance(frame, pd.DataFrame):
            raise TypeError("make_table expects a Pandas DataFrame")
        preview = frame.head(100).astype(object).where(pd.notna(frame.head(100)), None)
        return {
            "title": title,
            "columns": [str(column) for column in frame.columns],
            "rows": [
                [scalar(value) for value in row]
                for row in preview.itertuples(index=False, name=None)
            ],
            "total_rows": len(frame),
        }

    def chart_path(extension: str) -> Path:
        nonlocal chart_count
        chart_count += 1
        if chart_count > 5:
            raise ValueError("At most five charts can be returned")
        return workspace / f"chart-{chart_count}.{extension}"

    def check_size(path: Path) -> None:
        if path.stat().st_size > MAX_FILE_BYTES:
            raise ValueError("An output file exceeded 2 MiB; reduce the result size")

    def emit_plotly(figure, title: str) -> dict:
        from plotly.graph_objects import Figure
        from plotly.utils import PlotlyJSONEncoder

        if not isinstance(figure, Figure):
            raise TypeError("emit_plotly expects a Plotly Figure")
        path = chart_path("plotly.json")
        # Figure.to_json() emits typed arrays rejected by Plotly.js validation.
        specification = {
            "data": [trace.to_plotly_json() for trace in figure.data],
            "layout": figure.layout.to_plotly_json(),
        }
        if figure.frames:
            specification["frames"] = [frame.to_plotly_json() for frame in figure.frames]
        path.write_text(json.dumps(specification, cls=PlotlyJSONEncoder), encoding="utf-8")
        check_size(path)
        return {"title": title, "kind": "plotly", "filename": path.name}

    def emit_image(figure, title: str) -> dict:
        from matplotlib import font_manager, rcParams
        from matplotlib.figure import Figure

        if not isinstance(figure, Figure):
            raise TypeError("emit_image expects a Matplotlib Figure")
        if any(font.name == "Noto Sans CJK JP" for font in font_manager.fontManager.ttflist):
            rcParams["font.sans-serif"] = ["Noto Sans CJK JP", "DejaVu Sans"]
        path = chart_path("png")
        figure.savefig(path, format="png", dpi=120, bbox_inches="tight")
        check_size(path)
        return {"title": title, "kind": "image", "filename": path.name}

    def emit_result(*, metrics=None, tables=None, charts=None, notes=None) -> None:
        output = {
            "metrics": {
                str(key): scalar(value)
                for key, value in (metrics if metrics is not None else {}).items()
            },
            "tables": tables if tables is not None else [],
            "charts": charts if charts is not None else [],
            "notes": notes if notes is not None else [],
        }
        path = workspace / "result.json"
        path.write_text(json.dumps(output, ensure_ascii=False, allow_nan=False), encoding="utf-8")
        check_size(path)

    namespace = {
        "__name__": "__main__",
        "np": np,
        "pd": pd,
        "read_sql": read_sql,
        "make_table": make_table,
        "emit_plotly": emit_plotly,
        "emit_image": emit_image,
        "emit_result": emit_result,
    }
    script_path = Path(script)
    source = script_path.read_text(encoding="utf-8")
    code = compile(source, str(script_path), "exec")
    exec(code, namespace)


if __name__ == "__main__":
    main()
