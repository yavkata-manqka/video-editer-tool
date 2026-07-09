from pathlib import Path

from fastapi import APIRouter, Form, UploadFile

from app.config import OUTPUTS_DIR, UPLOADS_DIR
from app.services import interview_editor
from app.services.age_profiles import AGE_PROFILES, DEFAULT_AGE_KEY
from app.services.ffmpeg_utils import concat_segments
from app.services.jobs import create_job, submit, update_job
from app.services.uploads import ALLOWED_VIDEO_EXT, save_upload

router = APIRouter(prefix="/api/interviews", tags=["interviews"])


@router.post("/generate")
def generate(
    files: list[UploadFile],
    prompt: str = Form(""),
    age_category: str = Form(DEFAULT_AGE_KEY),
    aspect: str = Form("9:16"),
    burn_captions: bool = Form(True),
):
    if age_category not in AGE_PROFILES:
        age_category = DEFAULT_AGE_KEY
    if aspect not in {"1:1", "9:16"}:
        aspect = "9:16"

    job = create_job("interviews")
    work_dir = UPLOADS_DIR / job.id

    src_paths = []
    for i, f in enumerate(files):
        sub_dir = work_dir / f"clip_{i:02d}"
        src_paths.append(save_upload(f, sub_dir, ALLOWED_VIDEO_EXT))

    out_path = OUTPUTS_DIR / f"{job.id}.mp4"

    def progress_cb(msg: str):
        update_job(job.id, progress=msg)

    def task(job_id: str):
        if len(src_paths) == 1:
            src_path = src_paths[0]
        else:
            progress_cb("Combining uploaded clips")
            src_path = work_dir / "combined_input.mp4"
            concat_segments(src_paths, src_path, work_dir)

        meta = interview_editor.run_interview_edit(
            job_id=job_id,
            src_path=src_path,
            work_dir=work_dir,
            out_path=out_path,
            age_key=age_category,
            aspect=aspect,
            burn_captions=burn_captions,
            prompt_text=prompt,
            progress_cb=progress_cb,
        )
        update_job(job_id, status="done", progress="Done", result_path=str(out_path), meta=meta)

    submit(job.id, task)
    return {"job_id": job.id}
