from fastapi import APIRouter, Form, UploadFile

from app.config import OUTPUTS_DIR, UPLOADS_DIR
from app.services import same_video_editor
from app.services.age_profiles import AGE_PROFILES, DEFAULT_AGE_KEY
from app.services.jobs import create_job, submit, update_job
from app.services.uploads import ALLOWED_VIDEO_EXT, save_upload

router = APIRouter(prefix="/api/same-video", tags=["same-video"])


@router.post("/generate")
def generate(
    reference: UploadFile,
    files: list[UploadFile],
    prompt: str = Form(""),
    age_category: str = Form(DEFAULT_AGE_KEY),
    burn_captions: bool = Form(False),
):
    if age_category not in AGE_PROFILES:
        age_category = DEFAULT_AGE_KEY

    job = create_job("same-video")
    work_dir = UPLOADS_DIR / job.id
    work_dir.mkdir(parents=True, exist_ok=True)

    reference_path = save_upload(reference, work_dir / "reference", ALLOWED_VIDEO_EXT)
    raw_paths = []
    for i, f in enumerate(files):
        sub_dir = work_dir / f"raw_{i:02d}"
        raw_paths.append(save_upload(f, sub_dir, ALLOWED_VIDEO_EXT))

    out_path = OUTPUTS_DIR / f"{job.id}.mp4"

    def progress_cb(msg: str):
        update_job(job.id, progress=msg)

    def task(job_id: str):
        meta = same_video_editor.run_same_video_edit(
            job_id=job_id,
            reference_path=reference_path,
            raw_paths=raw_paths,
            work_dir=work_dir,
            out_path=out_path,
            age_key=age_category,
            burn_captions=burn_captions,
            progress_cb=progress_cb,
        )
        meta["note"] = "Experimental mode: matches cut length/pacing and transition style only (no color grade or music matching yet)."
        update_job(job_id, status="done", progress="Done", result_path=str(out_path), meta=meta)

    submit(job.id, task)
    return {"job_id": job.id}
