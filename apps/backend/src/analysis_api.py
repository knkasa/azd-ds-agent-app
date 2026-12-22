from typing import Annotated
from uuid import UUID

from fastapi import APIRouter, Header, Request
from fastapi.responses import FileResponse
from pydantic import BaseModel, ConfigDict, StringConstraints

from .analysis_jobs import AnalysisJobs
from .analysis_models import AnalysisJob
from .errors import BackendError

router = APIRouter(prefix="/api/analysis", tags=["analysis"])
Session = Annotated[UUID, Header(alias="X-Analysis-Session")]


class AnalysisRequest(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    question: Annotated[
        str, StringConstraints(strip_whitespace=True, min_length=1, max_length=4000)
    ]


def _jobs(request: Request, session: UUID) -> AnalysisJobs:
    if session.version != 4:
        raise BackendError(
            400, "invalid_analysis_session", "A random analysis session is required."
        )
    jobs = request.app.state.analysis_jobs
    if not isinstance(jobs, AnalysisJobs):
        raise BackendError(503, "analysis_not_ready", "The analysis service is not ready.")
    return jobs


@router.post("/jobs", response_model=AnalysisJob, status_code=202)
async def start(body: AnalysisRequest, request: Request, session: Session) -> AnalysisJob:
    return _jobs(request, session).start(body.question, str(session))


@router.get("/jobs/{identifier}", response_model=AnalysisJob)
async def get(identifier: UUID, request: Request, session: Session) -> AnalysisJob:
    return _jobs(request, session).get(str(identifier), str(session))


@router.post("/jobs/{identifier}/cancel", response_model=AnalysisJob)
async def cancel(identifier: UUID, request: Request, session: Session) -> AnalysisJob:
    return await _jobs(request, session).cancel(str(identifier), str(session))


@router.get("/jobs/{identifier}/artifacts/{filename}")
async def artifact(
    identifier: UUID, filename: str, request: Request, session: Session
) -> FileResponse:
    path, media_type = _jobs(request, session).artifact(str(identifier), str(session), filename)
    return FileResponse(path, media_type=media_type, headers={"X-Content-Type-Options": "nosniff"})
