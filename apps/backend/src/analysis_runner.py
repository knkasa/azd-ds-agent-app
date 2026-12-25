"""Bounded direct Python execution, artifact validation and normal process cleanup."""

import ast
import asyncio
import importlib.util
import json
import os
import re
import signal
import sys
from contextlib import suppress
from pathlib import Path
from time import monotonic

import psutil
from pydantic import ValidationError

from .analysis_data import AnalysisCatalog
from .analysis_models import AnalysisError, AnalysisResult

MAX_FILE_BYTES = 2 * 1024 * 1024
# Exact trace types: substring checks would also reject heatmap/densityheatmap.
EXTERNAL_MAP_TRACES = frozenset(
    {
        "scattergeo",
        "choropleth",
        "scattermap",
        "choroplethmap",
        "densitymap",
        "scattermapbox",
        "choroplethmapbox",
        "densitymapbox",
    }
)
ALLOWED_IMPORTS = {
    "numpy",
    "pandas",
    "polars",
    "scipy",
    "sklearn",
    "statsmodels",
    "matplotlib",
    "seaborn",
    "plotly",
    "lightgbm",
    "shap",
    "bnlearn",
    "dowhy",
    "networkx",
    "math",
    "statistics",
    "datetime",
    "calendar",
    "collections",
    "itertools",
    "functools",
    "decimal",
    "fractions",
    "json",
    "re",
    "typing",
    "dataclasses",
    "random",
    "operator",
    "string",
    "heapq",
    "bisect",
    "array",
    "copy",
    "enum",
}


class AnalysisAttemptError(Exception):
    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.detail = AnalysisError(code=code, message=message[-4000:])


def validate_code(code: str) -> None:
    try:
        tree = ast.parse(code)
    except SyntaxError as error:
        raise AnalysisAttemptError(
            "analysis_syntax_error", f"Line {error.lineno}: {error.msg}"
        ) from error
    for node in ast.walk(tree):
        imports = []
        if isinstance(node, ast.Import):
            imports = [alias.name.split(".")[0] for alias in node.names]
        elif isinstance(node, ast.ImportFrom):
            if node.level:
                raise AnalysisAttemptError(
                    "analysis_import_not_allowed", "Relative imports are not allowed"
                )
            imports = [(node.module or "").split(".")[0]]
        for name in imports:
            if name not in ALLOWED_IMPORTS:
                if not name or importlib.util.find_spec(name) is None:
                    raise AnalysisAttemptError(
                        "analysis_missing_library",
                        f"Python library '{name}' is not preinstalled."
                        " Runtime installation is disabled; "
                        "use a supported preinstalled library.",
                    )
                raise AnalysisAttemptError(
                    "analysis_import_not_allowed",
                    f"Import '{name}' is not allowed in analysis code.",
                )
        if isinstance(node, ast.Call):
            if isinstance(node.func, ast.Name) and node.func.id in {
                "eval",
                "exec",
                "compile",
                "__import__",
                "open",
                "input",
                "breakpoint",
            }:
                raise AnalysisAttemptError(
                    "analysis_operation_not_allowed",
                    f"Do not call {node.func.id} in analysis code.",
                )
            if isinstance(node.func, ast.Attribute) and node.func.attr in {
                "system",
                "popen",
                "show",
                "write_html",
            }:
                raise AnalysisAttemptError(
                    "analysis_operation_not_allowed",
                    f"Do not call {node.func.attr};"
                    " use the provided output helpers, without shell commands.",
                )


def artifact_path(workspace: Path, filename: str) -> Path:
    path = workspace / filename
    if (
        not re.fullmatch(r"chart-[0-9]+\.(?:plotly\.json|png)", filename)
        or path.is_symlink()
        or not path.resolve().is_relative_to(workspace.resolve())
        or not path.is_file()
    ):
        raise AnalysisAttemptError(
            "analysis_invalid_artifact", "The chart artifact is missing or invalid."
        )
    if not 0 < path.stat().st_size <= MAX_FILE_BYTES:
        raise AnalysisAttemptError(
            "analysis_invalid_artifact", "The chart exceeds the 2 MiB size limit."
        )
    return path


def validate_result(workspace: Path) -> AnalysisResult:
    path = workspace / "result.json"
    try:
        if path.is_symlink() or not path.is_file() or path.stat().st_size > MAX_FILE_BYTES:
            raise ValueError("Call emit_result once with nonempty, bounded analysis outputs")
        result = AnalysisResult.model_validate_json(path.read_bytes())
        if len({chart.filename for chart in result.charts}) != len(result.charts):
            raise ValueError("Duplicate chart filenames")
        for chart in result.charts:
            file = artifact_path(workspace, chart.filename)
            if chart.kind == "plotly":
                from plotly.io import from_json

                figure = json.loads(file.read_text(encoding="utf-8"))
                if not isinstance(figure, dict) or not figure.get("data"):
                    raise ValueError("The Plotly figure must contain data")
                for trace in figure["data"]:
                    if trace.get("type") in EXTERNAL_MAP_TRACES:
                        raise ValueError(
                            "Charts requiring external map resources are not supported"
                        )
                serialized = json.dumps(figure)
                if re.search(r'(?i)https?://|javascript:|"images"\s*:', serialized):
                    raise ValueError("Charts must not reference external resources")
                from_json(serialized, skip_invalid=False)
            else:
                from PIL import Image

                with Image.open(file) as image:
                    if image.format != "PNG" or image.width * image.height > 16000000:
                        raise ValueError("Invalid PNG chart")
                    image.verify()
        return result
    except AnalysisAttemptError:
        raise
    except (OSError, ValueError, TypeError, AttributeError, ValidationError) as error:
        raise AnalysisAttemptError("analysis_invalid_result", str(error)) from error


class PythonRunner:
    def __init__(self, catalog: AnalysisCatalog, memory_mb: int):
        self.catalog = catalog
        self.memory_bytes = memory_mb * 1024 * 1024

    async def run(self, code: str, workspace: Path, deadline: float) -> AnalysisResult:
        validate_code(code)
        workspace.mkdir(parents=True, exist_ok=False)
        (workspace / "code.py").write_text(code, encoding="utf-8")
        environment = {
            key: os.environ[key]
            for key in ("PATH", "SYSTEMROOT", "WINDIR", "LANG")
            if key in os.environ
        }
        environment.update(
            {
                "HOME": str(workspace),
                "TMPDIR": str(workspace),
                "TMP": str(workspace),
                "TEMP": str(workspace),
                "MPLCONFIGDIR": str(workspace / ".matplotlib"),
                "MPLBACKEND": "Agg",
                "OPENBLAS_NUM_THREADS": "1",
                "OMP_NUM_THREADS": "1",
                "MKL_NUM_THREADS": "1",
                "NUMEXPR_NUM_THREADS": "1",
                # joblib/scikit-learn worker processes would each count against the memory limit.
                "JOBLIB_MULTIPROCESSING": "0",
                "LOKY_MAX_CPU_COUNT": "1",
                "PYTHONIOENCODING": "utf-8",
            }
        )
        if os.name == "nt":
            environment["USERPROFILE"] = str(workspace)
        process = await asyncio.create_subprocess_exec(
            sys.executable,
            "-I",
            "-u",
            str(Path(__file__).with_name("analysis_worker.py")),
            str(workspace / "code.py"),
            str(self.catalog.database_path),
            json.dumps(self.catalog.table_names),
            str(deadline),
            cwd=workspace,
            env=environment,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            start_new_session=os.name != "nt",
        )
        descendants: dict[int, psutil.Process] = {}

        async def drain(stream: asyncio.StreamReader) -> bytes:
            chunks = []
            total = 0
            while chunk := await stream.read(16384):
                total += len(chunk)
                if total > 131072:
                    raise AnalysisAttemptError(
                        "analysis_output_limit", "Python stdout/stderr exceeded 128 KiB."
                    )
                chunks.append(chunk)
            return b"".join(chunks)

        assert process.stdout is not None and process.stderr is not None
        readers = [
            asyncio.create_task(drain(process.stdout)),
            asyncio.create_task(drain(process.stderr)),
        ]
        try:
            parent = psutil.Process(process.pid)
            while process.returncode is None:
                if monotonic() >= deadline:
                    raise TimeoutError("Analysis execution deadline exceeded")
                for reader in readers:
                    if reader.done():
                        reader.result()
                try:
                    children = parent.children(recursive=True)
                    descendants.update({child.pid: child for child in children})
                    memory = parent.memory_info().rss
                    for child in children:
                        with suppress(psutil.NoSuchProcess):
                            memory += child.memory_info().rss
                    if memory > self.memory_bytes:
                        raise AnalysisAttemptError(
                            "analysis_memory_limit",
                            "Python exceeded the configured memory limit. Reduce the data size.",
                        )
                except psutil.NoSuchProcess:
                    pass  # The subprocess exited before this measurement.
                await asyncio.sleep(0.05)
            stdout, stderr = await asyncio.gather(*readers)
            if process.returncode:
                message = stderr.decode("utf-8", errors="replace") or stdout.decode(
                    "utf-8", errors="replace"
                )
                for name, value in os.environ.items():
                    if value and re.search(
                        r"(?i)secret|password|token|key|connection_string|sas|identity_header", name
                    ):
                        message = message.replace(value, "[redacted]")
                missing = re.search(r"ModuleNotFoundError: No module named ['\"]([^'\"]+)", message)
                if missing:
                    raise AnalysisAttemptError(
                        "analysis_missing_library",
                        f"Python library '{missing[1]}' is not preinstalled."
                        " Runtime installation is disabled.",
                    )
                raise AnalysisAttemptError(
                    "analysis_execution_failed",
                    message or f"Python exited with code {process.returncode}",
                )
            return await asyncio.to_thread(validate_result, workspace)
        finally:
            if os.name != "nt":
                with suppress(ProcessLookupError):
                    os.killpg(process.pid, signal.SIGKILL)
            for child in descendants.values():
                with suppress(psutil.NoSuchProcess):
                    child.kill()
            if process.returncode is None:
                with suppress(ProcessLookupError):
                    process.kill()
            await process.wait()
            for reader in readers:
                if not reader.done():
                    reader.cancel()
            await asyncio.gather(*readers, return_exceptions=True)
