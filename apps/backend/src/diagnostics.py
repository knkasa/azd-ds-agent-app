"""Request-scoped failure metadata; never retains request bodies or exception text."""

from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass

from .errors import BackendError


@dataclass
class Diagnostics:
    stage: str = "request"
    exception_type: str = ""
    upstream_status_code: int | None = None
    code_location: str = ""
    logged: bool = False
    account_id: str = ""


current_diagnostics: ContextVar[Diagnostics | None] = ContextVar("diagnostics", default=None)


def capture_failure(error: Exception, stage: str) -> None:
    state = current_diagnostics.get()
    if state is None or state.exception_type:
        return
    if isinstance(error, BackendError):
        original = error.__cause__ if error.__cause__ is not None else error.__context__
        if isinstance(original, Exception):
            error = original
    state.stage = stage
    state.exception_type = type(error).__name__
    status = getattr(error, "status_code", None)
    if type(status) is int and not isinstance(error, BackendError):
        state.upstream_status_code = status
    traceback = error.__traceback__
    while traceback is not None:
        module = traceback.tb_frame.f_globals.get("__name__", "")
        if module.startswith("src."):
            state.code_location = f"{module}:{traceback.tb_lineno}"
        traceback = traceback.tb_next


@contextmanager
def failure_stage(stage: str):
    try:
        yield
    except Exception as error:
        capture_failure(error, stage)
        raise
