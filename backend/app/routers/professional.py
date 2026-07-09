from pathlib import Path

from fastapi import APIRouter, Form, UploadFile

from app.config import OUTPUTS_DIR, UPLOADS_DIR
from app.services import professional_editor
from app.services.age_profiles import AGE_PROFILES, DEFAULT_AGE_KEY
from app.services.jobs import create_job, submit, update_job
from app.services.uploads import ALLOWED_AUDIO_EXT, ALLOWED_VIDEO_EXT, save_upload

router = APIRouter(prefix="/api/professional", tags=["professional"])


@router.post("/generate")
def generate(
    files: list[UploadFile],
    music: UploadFile | None = None,
    prompt: str = Form(""),
    age_category: str = Form(DEFAULT_AGE_KEY),
    burn_captions: bool = Form(False),
):
    if age_category not in AGE_PROFILES:
        age_category = DEFAULT_AGE_KEY

    job = create_job("professional")
    work_dir = UPLOADS_DIR / job.id
    work_dir.mkdir(parents=True, exist_ok=True)

    src_paths = []
    for i, f in enumerate(files):
        sub_dir = work_dir / f"clip_{i:02d}"
        src_paths.append(save_upload(f, sub_dir, ALLOWED_VIDEO_EXT))

    music_path = None
    if music is not None and music.filename:
        music_path = save_upload(music, work_dir / "music", ALLOWED_AUDIO_EXT)

    out_path = OUTPUTS_DIR / f"{job.id}.mp4"

    def progress_cb(msg: str):
        update_job(job.id, progress=msg)

    def task(job_id: str):
        meta = professional_editor.run_professional_edit(
            job_id=job_id,
            src_paths=src_paths,
            work_dir=work_dir,
            out_path=out_path,
            age_key=age_category,
            music_path=music_path,
            prompt_text=prompt,
            burn_captions=burn_captions,
            progress_cb=progress_cb,
        )
        update_job(job_id, status="done", progress="Done", result_path=str(out_path), meta=meta)

    submit(job.id, task)
    return {"job_id": job.id}
