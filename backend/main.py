import json
import re
import shutil
import subprocess
import sys
import time
import uuid
from pathlib import Path
from typing import Literal, Optional

from fastapi import FastAPI, File, HTTPException, Request, UploadFile
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ai_edit
import render
from transcribe import DEFAULT_WHISPER_MODEL, transcribe_video

BASE_DIR = Path(__file__).resolve().parent.parent
STORAGE_DIR = BASE_DIR / "storage"
UPLOADS_DIR = STORAGE_DIR / "uploads"
CLIPS_DIR = STORAGE_DIR / "clips"
OUTPUT_DIR = STORAGE_DIR / "output"
FRONTEND_DIR = BASE_DIR / "frontend"
METADATA_FILE = STORAGE_DIR / "metadata.json"
CONFIG_FILE = STORAGE_DIR / "config.json"

for d in (UPLOADS_DIR, CLIPS_DIR, OUTPUT_DIR):
    d.mkdir(parents=True, exist_ok=True)

app = FastAPI(title="Video Editor Tool")

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)


# ---------------------------------------------------------------------------
# Tiny on-disk metadata store, so restarts don't lose track of file labels.
# ---------------------------------------------------------------------------
def _load_metadata() -> dict:
    if METADATA_FILE.exists():
        try:
            return json.loads(METADATA_FILE.read_text())
        except json.JSONDecodeError:
            return {}
    return {}


def _save_metadata(data: dict) -> None:
    METADATA_FILE.write_text(json.dumps(data, indent=2))


def _remember(kind: str, item_id: str, info: dict) -> None:
    data = _load_metadata()
    data.setdefault(kind, {})[item_id] = info
    _save_metadata(data)


# ---------------------------------------------------------------------------
# ffmpeg/ffprobe helpers
# ---------------------------------------------------------------------------
def run_ffprobe(path: Path) -> dict:
    cmd = [
        "ffprobe",
        "-v", "error",
        "-select_streams", "v:0",
        "-show_entries", "stream=width,height,r_frame_rate",
        "-show_entries", "format=duration",
        "-of", "json",
        str(path),
    ]
    result = subprocess.run(cmd, capture_output=True, text=True)
    if result.returncode != 0:
        raise HTTPException(status_code=400, detail=f"ffprobe failed: {result.stderr.strip()}")
    data = json.loads(result.stdout)
    fmt = data.get("format", {})
    streams = data.get("streams", [])
    stream = streams[0] if streams else {}
    duration = float(fmt.get("duration", 0.0))
    width = stream.get("width")
    height = stream.get("height")
    fps = 30.0
    rate = stream.get("r_frame_rate")
    if rate and "/" in rate:
        num, _, den = rate.partition("/")
        try:
            den_f = float(den)
            fps = float(num) / den_f if den_f else 30.0
        except ValueError:
            fps = 30.0
    return {"duration": duration, "width": width, "height": height, "fps": fps}


def run_ffmpeg(args: list[str]) -> None:
    cmd = ["ffmpeg", "-y", *args]
    result = subprocess.run(cmd, capture_output=True, text=True)
    if result.returncode != 0:
        # Keep only the tail of stderr; ffmpeg logs can be huge.
        tail = "\n".join(result.stderr.strip().splitlines()[-25:])
        raise HTTPException(status_code=500, detail=f"ffmpeg failed: {tail}")


def new_id() -> str:
    return uuid.uuid4().hex[:12]


# ---------------------------------------------------------------------------
# Upload
# ---------------------------------------------------------------------------
ALLOWED_EXTENSIONS = {".mp4", ".mov", ".mkv", ".avi", ".webm", ".m4v", ".flv"}


@app.post("/api/upload")
async def upload_video(file: UploadFile = File(...)):
    original_name = file.filename or "upload"
    ext = Path(original_name).suffix.lower()
    if ext not in ALLOWED_EXTENSIONS:
        raise HTTPException(
            status_code=400,
            detail=f"Unsupported file type '{ext}'. Allowed: {', '.join(sorted(ALLOWED_EXTENSIONS))}",
        )

    upload_id = new_id()
    dest = UPLOADS_DIR / f"{upload_id}{ext}"
    with dest.open("wb") as out:
        shutil.copyfileobj(file.file, out)

    try:
        probe = run_ffprobe(dest)
    except HTTPException:
        dest.unlink(missing_ok=True)
        raise

    if not probe["duration"] or probe["duration"] <= 0:
        dest.unlink(missing_ok=True)
        raise HTTPException(status_code=400, detail="Could not read a valid video from that file.")

    info = {
        "filename": dest.name,
        "original_name": original_name,
        "duration": probe["duration"],
        "width": probe["width"],
        "height": probe["height"],
        "created_at": time.time(),
    }
    _remember("uploads", upload_id, info)

    return {"upload_id": upload_id, **info, "url": f"/api/media/uploads/{upload_id}"}


# ---------------------------------------------------------------------------
# Trim
# ---------------------------------------------------------------------------
class TrimRequest(BaseModel):
    upload_id: str
    start: float
    end: float


@app.post("/api/trim")
def trim_video(req: TrimRequest):
    data = _load_metadata()
    upload_info = data.get("uploads", {}).get(req.upload_id)
    if not upload_info:
        raise HTTPException(status_code=404, detail="Upload not found.")

    src = UPLOADS_DIR / upload_info["filename"]
    if not src.exists():
        raise HTTPException(status_code=404, detail="Uploaded file is missing on disk.")

    duration = upload_info["duration"]
    start = max(0.0, req.start)
    end = min(duration, req.end)
    if end <= start:
        raise HTTPException(status_code=400, detail="End time must be after start time.")
    if start >= duration:
        raise HTTPException(status_code=400, detail="Start time is beyond the video's duration.")

    clip_id = new_id()
    dest = CLIPS_DIR / f"{clip_id}.mp4"
    clip_duration = end - start

    run_ffmpeg([
        "-ss", f"{start:.3f}",
        "-i", str(src),
        "-t", f"{clip_duration:.3f}",
        "-c:v", "libx264",
        "-preset", "veryfast",
        "-crf", "23",
        "-c:a", "aac",
        "-b:a", "192k",
        "-movflags", "+faststart",
        str(dest),
    ])

    info = {
        "filename": dest.name,
        "source_upload_id": req.upload_id,
        "source_name": upload_info.get("original_name"),
        "start": start,
        "end": end,
        "duration": clip_duration,
        "created_at": time.time(),
    }
    _remember("clips", clip_id, info)

    return {"clip_id": clip_id, **info, "url": f"/api/media/clips/{clip_id}"}


# ---------------------------------------------------------------------------
# Join
# ---------------------------------------------------------------------------
class JoinRequest(BaseModel):
    clip_ids: list[str]


@app.post("/api/join")
def join_clips(req: JoinRequest):
    if len(req.clip_ids) < 1:
        raise HTTPException(status_code=400, detail="Provide at least one clip to export.")

    data = _load_metadata()
    clips_meta = data.get("clips", {})

    clip_paths: list[Path] = []
    for clip_id in req.clip_ids:
        info = clips_meta.get(clip_id)
        if not info:
            raise HTTPException(status_code=404, detail=f"Clip '{clip_id}' not found.")
        path = CLIPS_DIR / info["filename"]
        if not path.exists():
            raise HTTPException(status_code=404, detail=f"Clip '{clip_id}' file missing on disk.")
        clip_paths.append(path)

    output_id = new_id()
    dest = OUTPUT_DIR / f"{output_id}.mp4"

    if len(clip_paths) == 1:
        # Nothing to join, just copy the single clip through as the export.
        shutil.copyfile(clip_paths[0], dest)
    else:
        # All clips were re-encoded to the same codec/format during trim,
        # but resolutions may differ across source videos. Normalize each
        # input to a common canvas (the largest clip's size) with the
        # concat filter so joining never fails on mismatched dimensions.
        probes = [run_ffprobe(p) for p in clip_paths]
        target_w = max((p["width"] or 0) for p in probes) or 1280
        target_h = max((p["height"] or 0) for p in probes) or 720
        # Even dimensions are required by libx264.
        target_w += target_w % 2
        target_h += target_h % 2

        inputs: list[str] = []
        filter_parts = []
        for i, path in enumerate(clip_paths):
            inputs += ["-i", str(path)]
            filter_parts.append(
                f"[{i}:v]scale={target_w}:{target_h}:force_original_aspect_ratio=decrease,"
                f"pad={target_w}:{target_h}:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30[v{i}];"
            )
        concat_inputs = "".join(f"[v{i}][{i}:a:0]" for i in range(len(clip_paths)))
        filter_complex = "".join(filter_parts) + f"{concat_inputs}concat=n={len(clip_paths)}:v=1:a=1[outv][outa]"

        run_ffmpeg([
            *inputs,
            "-filter_complex", filter_complex,
            "-map", "[outv]",
            "-map", "[outa]",
            "-c:v", "libx264",
            "-preset", "veryfast",
            "-crf", "23",
            "-c:a", "aac",
            "-b:a", "192k",
            "-movflags", "+faststart",
            str(dest),
        ])

    probe = run_ffprobe(dest)
    info = {
        "filename": dest.name,
        "clip_ids": req.clip_ids,
        "duration": probe["duration"],
        "created_at": time.time(),
    }
    _remember("outputs", output_id, info)

    return {"output_id": output_id, **info, "url": f"/api/media/output/{output_id}"}


# ---------------------------------------------------------------------------
# Settings (Anthropic API key, whisper model) - stored locally, never committed
# ---------------------------------------------------------------------------
def _load_config() -> dict:
    if CONFIG_FILE.exists():
        try:
            return json.loads(CONFIG_FILE.read_text())
        except json.JSONDecodeError:
            return {}
    return {}


def _save_config(data: dict) -> None:
    CONFIG_FILE.write_text(json.dumps(data, indent=2))


class SettingsRequest(BaseModel):
    anthropic_api_key: Optional[str] = None
    whisper_model: Optional[str] = None


@app.get("/api/settings")
def get_settings():
    config = _load_config()
    return {
        "has_api_key": bool(config.get("anthropic_api_key")),
        "whisper_model": config.get("whisper_model", DEFAULT_WHISPER_MODEL),
    }


@app.post("/api/settings")
def update_settings(req: SettingsRequest):
    config = _load_config()
    if req.anthropic_api_key is not None and req.anthropic_api_key.strip():
        config["anthropic_api_key"] = req.anthropic_api_key.strip()
    if req.whisper_model is not None and req.whisper_model.strip():
        config["whisper_model"] = req.whisper_model.strip()
    _save_config(config)
    return {"has_api_key": bool(config.get("anthropic_api_key")), "whisper_model": config.get("whisper_model", DEFAULT_WHISPER_MODEL)}


# ---------------------------------------------------------------------------
# Smart Edit (AI-assisted): transcribe -> (optional reference analysis) ->
# Claude-generated edit plan -> ffmpeg render.
# ---------------------------------------------------------------------------
class SmartEditRequest(BaseModel):
    upload_id: str
    category: Literal["interview_social", "professional", "match_reference"]
    style_param: str = ""
    captions_choice: str = "auto"
    user_prompt: str = ""
    reference_upload_id: Optional[str] = None


@app.post("/api/smart-edit")
def smart_edit(req: SmartEditRequest):
    config = _load_config()
    api_key = config.get("anthropic_api_key")
    if not api_key:
        raise HTTPException(status_code=400, detail="No Anthropic API key configured yet. Add one in Settings first.")

    data = _load_metadata()
    upload_info = data.get("uploads", {}).get(req.upload_id)
    if not upload_info:
        raise HTTPException(status_code=404, detail="Upload not found.")
    src = UPLOADS_DIR / upload_info["filename"]
    if not src.exists():
        raise HTTPException(status_code=404, detail="Uploaded file is missing on disk.")

    if req.category == "match_reference" and not req.reference_upload_id:
        raise HTTPException(status_code=400, detail="A reference video is required for 'match_reference'.")

    probe = run_ffprobe(src)
    whisper_model = config.get("whisper_model", DEFAULT_WHISPER_MODEL)

    try:
        transcript = transcribe_video(src, model_size=whisper_model, video_duration=probe["duration"])
    except Exception as e:
        raise HTTPException(status_code=500, detail=f"Transcription failed: {e}")

    reference_profile = None
    if req.category == "match_reference":
        ref_info = data.get("uploads", {}).get(req.reference_upload_id)
        if not ref_info:
            raise HTTPException(status_code=404, detail="Reference upload not found.")
        ref_path = UPLOADS_DIR / ref_info["filename"]
        if not ref_path.exists():
            raise HTTPException(status_code=404, detail="Reference file is missing on disk.")
        ref_probe = run_ffprobe(ref_path)
        try:
            ref_transcript = transcribe_video(ref_path, model_size=whisper_model, video_duration=ref_probe["duration"])
            reference_profile = ai_edit.analyze_reference_style(ref_transcript, ref_path, ref_probe["duration"], api_key)
        except Exception as e:
            raise HTTPException(status_code=500, detail=f"Reference video analysis failed: {e}")

    try:
        plan = ai_edit.generate_edit_plan(
            transcript,
            probe["duration"],
            req.category,
            req.style_param,
            req.captions_choice,
            req.user_prompt,
            reference_profile,
            api_key,
        )
    except Exception as e:
        raise HTTPException(status_code=500, detail=f"AI edit planning failed: {e}")

    output_id = new_id()
    dest = OUTPUT_DIR / f"{output_id}.mp4"
    try:
        render.render_smart_edit(src, transcript, plan, dest, probe["width"], probe["height"], probe["fps"])
    except Exception as e:
        raise HTTPException(status_code=500, detail=f"Rendering the edit failed: {e}")

    out_probe = run_ffprobe(dest)
    info = {
        "filename": dest.name,
        "source_upload_id": req.upload_id,
        "category": req.category,
        "plan": plan,
        "duration": out_probe["duration"],
        "created_at": time.time(),
    }
    _remember("outputs", output_id, info)

    return {
        "output_id": output_id,
        "duration": out_probe["duration"],
        "url": f"/api/media/output/{output_id}",
        "editor_notes": plan.get("editor_notes", ""),
        "plan": plan,
    }


# ---------------------------------------------------------------------------
# Media serving / download
# ---------------------------------------------------------------------------
KIND_DIRS = {"uploads": UPLOADS_DIR, "clips": CLIPS_DIR, "output": OUTPUT_DIR}


def _resolve_media(kind: str, item_id: str) -> Path:
    if kind not in KIND_DIRS:
        raise HTTPException(status_code=404, detail="Unknown media kind.")
    meta_key = "outputs" if kind == "output" else kind
    data = _load_metadata()
    info = data.get(meta_key, {}).get(item_id)
    if not info:
        raise HTTPException(status_code=404, detail="Not found.")
    path = KIND_DIRS[kind] / info["filename"]
    if not path.exists():
        raise HTTPException(status_code=404, detail="File missing on disk.")
    return path


RANGE_RE = re.compile(r"bytes=(\d*)-(\d*)")
CHUNK_SIZE = 1024 * 1024


@app.get("/api/media/{kind}/{item_id}")
def get_media(kind: Literal["uploads", "clips", "output"], item_id: str, request: Request):
    path = _resolve_media(kind, item_id)
    file_size = path.stat().st_size
    range_header = request.headers.get("range")

    if not range_header:
        return FileResponse(path, media_type="video/mp4")

    match = RANGE_RE.match(range_header)
    if not match:
        raise HTTPException(status_code=416, detail="Invalid Range header.")

    start_str, end_str = match.groups()
    start = int(start_str) if start_str else 0
    end = int(end_str) if end_str else file_size - 1
    end = min(end, file_size - 1)
    if start > end or start >= file_size:
        raise HTTPException(status_code=416, detail="Requested range not satisfiable.")

    def iter_range():
        with path.open("rb") as f:
            f.seek(start)
            remaining = end - start + 1
            while remaining > 0:
                chunk = f.read(min(CHUNK_SIZE, remaining))
                if not chunk:
                    break
                remaining -= len(chunk)
                yield chunk

    headers = {
        "Content-Range": f"bytes {start}-{end}/{file_size}",
        "Accept-Ranges": "bytes",
        "Content-Length": str(end - start + 1),
    }
    return StreamingResponse(iter_range(), status_code=206, media_type="video/mp4", headers=headers)


@app.get("/api/download/{output_id}")
def download_output(output_id: str):
    path = _resolve_media("output", output_id)
    return FileResponse(
        path,
        media_type="video/mp4",
        filename=f"edited_video_{output_id}.mp4",
    )


@app.get("/api/health")
def health():
    return {"status": "ok"}


# ---------------------------------------------------------------------------
# Frontend (static files)
# ---------------------------------------------------------------------------
app.mount("/", StaticFiles(directory=str(FRONTEND_DIR), html=True), name="frontend")
