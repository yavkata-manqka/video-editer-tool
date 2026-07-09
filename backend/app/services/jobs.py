"""In-process job store + worker pool for long-running video edits.

Single-instance in-memory store — sufficient for a small free-tier deployment
with one web process. If this ever needs to scale horizontally, swap this for
a real queue (Redis/RQ, Celery) backed store.
"""
import threading
import traceback
import uuid
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from typing import Callable, Optional

_executor = ThreadPoolExecutor(max_workers=2)
_lock = threading.Lock()
_jobs: dict[str, "Job"] = {}


@dataclass
class Job:
    id: str
    mode: str
    status: str = "queued"  # queued | processing | done | error
    progress: str = "Queued"
    result_path: Optional[str] = None
    error: Optional[str] = None
    meta: dict = field(default_factory=dict)


def create_job(mode: str) -> Job:
    job_id = uuid.uuid4().hex[:12]
    job = Job(id=job_id, mode=mode)
    with _lock:
        _jobs[job_id] = job
    return job


def get_job(job_id: str) -> Optional[Job]:
    with _lock:
        return _jobs.get(job_id)


def update_job(job_id: str, **kwargs):
    with _lock:
        job = _jobs.get(job_id)
        if job:
            for k, v in kwargs.items():
                setattr(job, k, v)


def submit(job_id: str, fn: Callable, *args, **kwargs):
    def _run():
        update_job(job_id, status="processing", progress="Starting...")
        try:
            fn(job_id, *args, **kwargs)
        except Exception as e:  # noqa: BLE001
            traceback.print_exc()
            update_job(job_id, status="error", error=str(e), progress="Failed")

    _executor.submit(_run)
