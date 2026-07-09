from fastapi import APIRouter, HTTPException
from fastapi.responses import FileResponse

from app.services.jobs import get_job

router = APIRouter(prefix="/api/jobs", tags=["jobs"])


@router.get("/{job_id}")
def job_status(job_id: str):
    job = get_job(job_id)
    if not job:
        raise HTTPException(404, "Job not found")
    return {
        "id": job.id,
        "mode": job.mode,
        "status": job.status,
        "progress": job.progress,
        "error": job.error,
        "meta": job.meta,
        "download_url": f"/api/jobs/{job.id}/download" if job.status == "done" else None,
    }


@router.get("/{job_id}/download")
def job_download(job_id: str):
    job = get_job(job_id)
    if not job or job.status != "done" or not job.result_path:
        raise HTTPException(404, "Result not available")
    return FileResponse(job.result_path, media_type="video/mp4", filename=f"{job.mode}_{job_id}.mp4")
