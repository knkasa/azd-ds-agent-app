"""Single-replica demo jobs with private workspaces and local result persistence."""

import asyncio
import json
import shutil
import sqlite3
from contextlib import closing
from pathlib import Path
from time import monotonic, time
from typing import Protocol
from uuid import UUID, uuid4

from .analysis_data import AnalysisCatalog
from .analysis_models import AnalysisError, AnalysisJob, AnalysisPlan, AnalysisResult
from .analysis_runner import AnalysisAttemptError, PythonRunner, artifact_path
from .errors import BackendError
from .logging_config import log_event
from .settings import Settings

TERMINAL = {"completed", "failed", "timed_out", "cancelled"}
# Each running job's subprocess may use ANALYSIS_MEMORY_MB; size the container to match.
MAX_RUNNING_JOBS = 4
MAX_OUTSTANDING_JOBS = 10


class AnalysisProvider(Protocol):
    async def plan(self, question: str, code: str, error: AnalysisError | None) -> AnalysisPlan: ...
    async def summarize(self, question: str, result: AnalysisResult) -> str: ...


class AnalysisJobs:
    def __init__(self, settings: Settings, catalog: AnalysisCatalog, generator: AnalysisProvider):
        self.settings = settings
        self.catalog = catalog
        self.generator = generator
        self.root = (
            Path(settings.analysis_work_dir).resolve()
            if settings.analysis_work_dir
            else catalog.database_path.parent / "jobs"
        )
        self.root.mkdir(parents=True, exist_ok=True)
        self.database = self.root / "jobs.sqlite3"
        self.runner = PythonRunner(catalog, settings.analysis_memory_mb)
        self.slot = asyncio.Semaphore(MAX_RUNNING_JOBS)
        self.tasks: dict[str, asyncio.Task] = {}
        self.started: dict[str, float] = {}
        with closing(sqlite3.connect(self.database)) as connection, connection:
            connection.execute(
                "CREATE TABLE IF NOT EXISTS jobs "
                "(id TEXT PRIMARY KEY, owner TEXT NOT NULL, created REAL NOT NULL,"
                " payload TEXT NOT NULL)"
            )
            records = connection.execute("SELECT id, payload FROM jobs").fetchall()
            for identifier, payload in records:
                job = AnalysisJob.model_validate_json(payload)
                if job.status not in TERMINAL:
                    job.status = "failed"
                    job.phase = "interrupted"
                    job.error = AnalysisError(
                        code="analysis_interrupted",
                        message=(
                            "The backend restarted while this job was running."
                            " Start a new analysis."
                        ),
                    )
                    connection.execute(
                        "UPDATE jobs SET payload=? WHERE id=?",
                        (job.model_dump_json(), identifier),
                    )
        self._prune()

    def _prune(self) -> None:
        with closing(sqlite3.connect(self.database)) as connection, connection:
            records = connection.execute(
                "SELECT id, created FROM jobs ORDER BY created DESC"
            ).fetchall()
            for index, (identifier, created) in enumerate(records):
                if identifier in self.tasks or (created >= time() - 3600 and index < 128):
                    continue
                try:
                    if str(UUID(identifier)) != identifier:
                        raise ValueError("Invalid stored job identifier")
                except ValueError as error:
                    raise BackendError(
                        503, "analysis_state_unavailable", "Analysis storage needs repair."
                    ) from error
                directory = self.root / identifier
                if directory.is_symlink():
                    directory.unlink()
                elif directory.exists():
                    if not directory.resolve().is_relative_to(self.root.resolve()):
                        raise BackendError(
                            503, "analysis_state_unavailable", "Analysis storage needs cleanup."
                        )
                    shutil.rmtree(directory)
                connection.execute("DELETE FROM jobs WHERE id=?", (identifier,))

    def _save(self, job: AnalysisJob) -> None:
        if job.id in self.started:
            job.elapsed_seconds = max(0.0, monotonic() - self.started[job.id])
        with closing(sqlite3.connect(self.database)) as connection, connection:
            connection.execute(
                "UPDATE jobs SET payload=? WHERE id=?", (job.model_dump_json(), job.id)
            )

    def get(self, identifier: str, owner: str) -> AnalysisJob:
        with closing(sqlite3.connect(self.database)) as connection:
            row = connection.execute(
                "SELECT payload FROM jobs WHERE id=? AND owner=? AND created>=?",
                (identifier, owner, time() - 3600),
            ).fetchone()
        if row is None:
            raise BackendError(
                404, "analysis_not_found", "This analysis does not exist or has expired."
            )
        job = AnalysisJob.model_validate_json(row[0])
        if job.status not in TERMINAL and identifier in self.started:
            job.elapsed_seconds = max(0.0, monotonic() - self.started[identifier])
        return job

    def start(self, question: str, owner: str) -> AnalysisJob:
        if len(self.tasks) >= MAX_OUTSTANDING_JOBS:
            raise BackendError(429, "analysis_busy", "The analysis queue is full. Try again later.")
        self._prune()
        job = AnalysisJob(
            id=str(uuid4()),
            question=question,
            status="queued",
            phase="queued",
            attempt=0,
            max_attempts=self.settings.analysis_max_attempts,
            timeout_seconds=self.settings.analysis_timeout_seconds,
            created_at=time(),
            elapsed_seconds=0.0,
            data_version=self.catalog.data_version,
        )
        self.started[job.id] = monotonic()
        (self.root / job.id).mkdir()
        with closing(sqlite3.connect(self.database)) as connection, connection:
            connection.execute(
                "INSERT INTO jobs VALUES (?, ?, ?, ?)",
                (job.id, owner, job.created_at, job.model_dump_json()),
            )
        task = asyncio.create_task(self._run(job))
        self.tasks[job.id] = task

        def finished(completed: asyncio.Task) -> None:
            self.tasks.pop(job.id, None)
            self.started.pop(job.id, None)
            if not completed.cancelled() and completed.exception() is not None:
                log_event(
                    "analysis_job_failed",
                    request_id=job.id,
                    operation="analysis",
                    stage="job",
                    error_code="analysis_state_unavailable",
                    exception_type=type(completed.exception()).__name__,
                )

        task.add_done_callback(finished)
        return job

    async def _run(self, job: AnalysisJob) -> None:
        errors: dict[str, int] = {}
        work = self.root / job.id / "work"
        deadline = self.started[job.id] + job.timeout_seconds
        try:
            async with asyncio.timeout_at(deadline):
                async with self.slot:
                    for attempt in range(1, job.max_attempts + 1):
                        job.status = "running"
                        job.phase = "repairing" if job.error else "generating"
                        job.attempt = attempt
                        self._save(job)
                        try:
                            plan = await self.generator.plan(job.question, job.code, job.error)
                            if plan.kind == "explanation":
                                job.reply = plan.reply
                                if job.error:
                                    job.status = "failed"
                                    job.phase = "not_completed"
                                else:
                                    job.status = "completed"
                                    job.phase = "done"
                                self._save(job)
                                return
                            job.code = plan.code
                            job.phase = "executing"
                            self._save(job)
                            workspace = work / f"attempt-{attempt}"
                            result = await self.runner.run(plan.code, workspace, deadline)
                            artifacts = self.root / job.id / "artifacts"
                            artifacts.mkdir(exist_ok=True)
                            for chart in result.charts:
                                shutil.copyfile(
                                    artifact_path(workspace, chart.filename),
                                    artifacts / chart.filename,
                                )
                            job.result = result
                            job.phase = "summarizing"
                            self._save(job)
                            job.reply = await self.generator.summarize(job.question, result)
                            job.status = "completed"
                            job.phase = "done"
                            job.error = None
                            self._save(job)
                            return
                        except AnalysisAttemptError as error:
                            if job.phase == "summarizing":
                                raise BackendError(
                                    502,
                                    "analysis_summary_failed",
                                    "Analysis outputs were produced,"
                                    " but their summary could not be generated.",
                                ) from error
                            job.error = error.detail
                            self._save(job)
                            log_event(
                                "analysis_attempt_failed",
                                request_id=job.id,
                                operation="analysis",
                                stage=job.phase,
                                attempt=attempt,
                                error_code=error.detail.code,
                            )
                            fingerprint = json.dumps(
                                [error.detail.code, error.detail.message.strip().splitlines()[-1]]
                            )
                            errors[fingerprint] = errors.get(fingerprint, 0) + 1
                            if errors[fingerprint] >= 3:
                                job.error = AnalysisError(
                                    code="analysis_repeated_error",
                                    message="Stopped after the same error occurred three times "
                                    "without progress. "
                                    + error.detail.message[-3000:],
                                )
                                break
                    job.status = "failed"
                    job.phase = "failed"
                    self._save(job)
        except TimeoutError:
            job.status = "timed_out"
            job.phase = "timed_out"
            job.error = AnalysisError(
                code="analysis_timeout",
                message="The overall analysis deadline was reached,"
                " including queueing, generation and repairs.",
            )
            self._save(job)
        except asyncio.CancelledError:
            job.status = "cancelled"
            job.phase = "cancelled"
            job.error = AnalysisError(code="analysis_cancelled", message="Analysis was cancelled.")
            self._save(job)
        except Exception as error:
            detail = (
                error
                if isinstance(error, BackendError)
                else BackendError(500, "analysis_failed", "The analysis could not be completed.")
            )
            job.status = "failed"
            job.phase = "failed"
            job.error = AnalysisError(code=detail.code, message=detail.message)
            self._save(job)
            log_event(
                "analysis_job_failed",
                request_id=job.id,
                operation="analysis",
                stage=job.phase,
                error_code=detail.code,
                exception_type=type(error).__name__,
            )
        finally:
            if work.exists():
                try:
                    if work.is_symlink():
                        work.unlink()
                    elif not work.resolve().is_relative_to(self.root.resolve()):
                        raise OSError("Analysis workspace is outside the job directory")
                    else:
                        await asyncio.to_thread(shutil.rmtree, work)
                except OSError as error:
                    log_event(
                        "analysis_cleanup_failed",
                        request_id=job.id,
                        operation="analysis",
                        stage="cleanup",
                        error_code="analysis_cleanup_failed",
                        exception_type=type(error).__name__,
                    )
                    job.status = "failed"
                    job.error = AnalysisError(
                        code="analysis_cleanup_failed", message="Analysis workspace cleanup failed."
                    )
                    self._save(job)

    async def cancel(self, identifier: str, owner: str) -> AnalysisJob:
        job = self.get(identifier, owner)
        task = self.tasks.get(identifier)
        if task is not None and job.status not in TERMINAL:
            if not task.cancelling():
                task.cancel()
            try:
                await task
            except asyncio.CancelledError:
                job.status = "cancelled"
                job.phase = "cancelled"
                job.error = AnalysisError(
                    code="analysis_cancelled", message="Analysis was cancelled."
                )
                self._save(job)
            job = self.get(identifier, owner)
        return job

    def artifact(self, identifier: str, owner: str, filename: str) -> tuple[Path, str]:
        job = self.get(identifier, owner)
        if job.result is not None:
            for chart in job.result.charts:
                if chart.filename == filename:
                    try:
                        path = artifact_path(self.root / identifier / "artifacts", filename)
                    except AnalysisAttemptError as error:
                        raise BackendError(
                            404,
                            "analysis_artifact_unavailable",
                            "The chart is no longer available.",
                        ) from error
                    return path, "application/json" if chart.kind == "plotly" else "image/png"
        raise BackendError(404, "analysis_artifact_not_found", "This chart does not exist.")

    async def close(self) -> None:
        tasks = list(self.tasks.values())
        for task in tasks:
            if not task.cancelling():
                task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
