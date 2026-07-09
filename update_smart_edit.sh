set -e

mkdir -p backend
cat > backend/main.py <<'UPDATEEOF0'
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
UPDATEEOF0

mkdir -p backend
cat > backend/requirements.txt <<'UPDATEEOF1'
fastapi==0.115.0
uvicorn[standard]==0.30.6
python-multipart==0.0.9
faster-whisper==1.2.1
anthropic==0.116.0
UPDATEEOF1

mkdir -p backend
cat > backend/ai_edit.py <<'UPDATEEOF2'
"""Claude-powered editorial decision making: turns a transcript (+ optional
reference-video style profile) into a structured edit plan that render.py
can execute with ffmpeg.
"""
import base64
import json
import subprocess
import tempfile
from pathlib import Path
from typing import Optional

from transcribe import Transcript

MODEL = "claude-sonnet-5"

CAPTION_STYLES = ["bold_center", "minimal_bottom", "karaoke_highlight", "cinematic_subtitle", "none"]
COLOR_GRADES = ["none", "warm_professional", "cool_cinematic", "vibrant_social", "teal_orange"]
ASPECT_RATIOS = ["original", "9:16", "1:1", "16:9"]
OVERLAY_TYPES = ["text", "lower_third", "tag"]

EDIT_PLAN_TOOL = {
    "name": "submit_edit_plan",
    "description": "Submit the structured editing plan for the video.",
    "input_schema": {
        "type": "object",
        "properties": {
            "trim_start": {"type": "number", "description": "Seconds to cut from the start (the hook should begin right where the video gets interesting)."},
            "trim_end": {"type": "number", "description": "Timestamp (seconds from original start) where the video should end."},
            "captions": {
                "type": "object",
                "properties": {
                    "enabled": {"type": "boolean"},
                    "style": {"type": "string", "enum": CAPTION_STYLES},
                    "font_color": {"type": "string", "description": "Hex color e.g. #FFFFFF"},
                    "highlight_color": {"type": "string", "description": "Hex color used for the active/emphasized word"},
                    "position": {"type": "string", "enum": ["top", "center", "bottom"]},
                },
                "required": ["enabled", "style", "font_color", "highlight_color", "position"],
            },
            "color_grade": {"type": "string", "enum": COLOR_GRADES},
            "aspect_ratio": {"type": "string", "enum": ASPECT_RATIOS},
            "zoom": {
                "type": "object",
                "properties": {
                    "enabled": {"type": "boolean"},
                    "intensity": {"type": "string", "enum": ["subtle", "moderate"]},
                },
                "required": ["enabled", "intensity"],
            },
            "overlays": {
                "type": "array",
                "description": "Short on-screen text/graphics that pop in at key moments to keep the viewer engaged.",
                "items": {
                    "type": "object",
                    "properties": {
                        "time": {"type": "number", "description": "Seconds from the (already trimmed) start of the final video."},
                        "duration": {"type": "number"},
                        "type": {"type": "string", "enum": OVERLAY_TYPES},
                        "content": {"type": "string", "description": "Short text, a few words max."},
                    },
                    "required": ["time", "duration", "type", "content"],
                },
            },
            "editor_notes": {"type": "string", "description": "2-4 sentences explaining the editorial choices made, written for the non-technical creator."},
        },
        "required": ["trim_start", "trim_end", "captions", "color_grade", "aspect_ratio", "zoom", "overlays", "editor_notes"],
    },
}

STYLE_PROFILE_TOOL = {
    "name": "submit_style_profile",
    "description": "Submit the observed editing style of the reference video.",
    "input_schema": {
        "type": "object",
        "properties": {
            "caption_style": {"type": "string", "enum": CAPTION_STYLES},
            "caption_position": {"type": "string", "enum": ["top", "center", "bottom"]},
            "color_grade": {"type": "string", "enum": COLOR_GRADES},
            "aspect_ratio": {"type": "string", "enum": ASPECT_RATIOS},
            "cut_pace": {"type": "string", "enum": ["slow", "medium", "fast"]},
            "zoom_usage": {"type": "string", "enum": ["none", "subtle", "moderate"]},
            "style_summary": {"type": "string", "description": "2-3 sentences describing the reference video's visual/editorial style."},
        },
        "required": ["caption_style", "caption_position", "color_grade", "aspect_ratio", "cut_pace", "zoom_usage", "style_summary"],
    },
}


def _client(api_key: str):
    import anthropic
    return anthropic.Anthropic(api_key=api_key)


def _transcript_summary(transcript: Transcript, max_chars: int = 6000) -> str:
    lines = [f"[{s.start:.1f}-{s.end:.1f}] {s.text}" for s in transcript.segments]
    text = "\n".join(lines)
    return text[:max_chars]


def extract_sample_frames(video_path: Path, duration: float, count: int = 6) -> list[Path]:
    """Grab `count` evenly-spaced JPEG frames from a video for vision analysis."""
    tmpdir = Path(tempfile.mkdtemp(prefix="ref_frames_"))
    paths = []
    step = max(duration / (count + 1), 0.5)
    for i in range(1, count + 1):
        ts = step * i
        out = tmpdir / f"frame_{i:02d}.jpg"
        subprocess.run(
            ["ffmpeg", "-y", "-ss", f"{ts:.2f}", "-i", str(video_path), "-frames:v", "1", "-q:v", "3", str(out)],
            capture_output=True,
        )
        if out.exists():
            paths.append(out)
    return paths


def analyze_reference_style(transcript: Transcript, video_path: Path, duration: float, api_key: str) -> dict:
    frames = extract_sample_frames(video_path, duration)
    content = [
        {
            "type": "text",
            "text": (
                "Here is the transcript of a reference video (timestamps in seconds), followed by "
                f"{len(frames)} frames sampled evenly across it:\n\n{_transcript_summary(transcript)}"
            ),
        }
    ]
    for f in frames:
        b64 = base64.b64encode(f.read_bytes()).decode()
        content.append({"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": b64}})
        f.unlink(missing_ok=True)

    client = _client(api_key)
    resp = client.messages.create(
        model=MODEL,
        max_tokens=1024,
        system=(
            "You are a professional video editor analyzing the visual editing style of a reference video "
            "(captions, color grade, pacing, camera movement) so it can be replicated on a different video. "
            "Look closely at the sampled frames for caption presence/style/position and color tone. "
            "Use only the allowed enum values. Call submit_style_profile with your analysis."
        ),
        tools=[STYLE_PROFILE_TOOL],
        tool_choice={"type": "tool", "name": "submit_style_profile"},
        messages=[{"role": "user", "content": content}],
    )
    for block in resp.content:
        if block.type == "tool_use":
            return block.input
    raise RuntimeError("Claude did not return a style profile.")


def generate_edit_plan(
    transcript: Transcript,
    duration: float,
    category: str,
    style_param: str,
    captions_choice: str,
    user_prompt: str,
    reference_profile: Optional[dict],
    api_key: str,
) -> dict:
    context_lines = [
        f"Video duration: {duration:.1f} seconds.",
        f"Editing category: {category}.",
    ]
    if category == "interview_social":
        context_lines.append(f"Target age group for the audience: {style_param}. Adapt pacing, wording tone, and caption energy accordingly.")
        context_lines.append(
            "This is for social media (e.g. Reels/TikTok/Shorts). It must open with a strong hook (trim any slow "
            "preamble), and something new must appear on screen regularly (captions, overlay text/graphics) so "
            "viewers stay engaged the whole time."
        )
    elif category == "professional":
        context_lines.append(f"Desired professional video style: {style_param}.")
        context_lines.append(
            "This must feel like a high-quality, professional production that tells a story to the audience — "
            "not a cheap/funny social clip. Favor subtler captions, deliberate pacing, and a cinematic color grade."
        )
    elif category == "match_reference" and reference_profile:
        context_lines.append(
            "Replicate the following observed style from a reference video as closely as possible:\n"
            + json.dumps(reference_profile, indent=2)
        )

    if captions_choice == "none":
        context_lines.append("The user explicitly does NOT want captions. Set captions.enabled to false.")
    elif captions_choice != "auto":
        context_lines.append(f"The user explicitly chose the caption style: {captions_choice}. Use it.")

    if user_prompt.strip():
        context_lines.append(f"Additional instructions from the creator: {user_prompt.strip()}")

    context_lines.append(f"\nTranscript with timestamps:\n{_transcript_summary(transcript)}")

    client = _client(api_key)
    resp = client.messages.create(
        model=MODEL,
        max_tokens=2048,
        system=(
            "You are an expert video editor turning raw footage into a finished, engaging edit. Given a transcript "
            "and creative brief, decide: where to trim for a strong hook and clean ending, whether/how to caption "
            "it, what short on-screen text/graphic overlays to add and when (to keep the screen visually active), "
            "what color grade fits the mood, and the aspect ratio. Overlay timestamps are relative to the TRIMMED "
            "video (i.e. time 0 = trim_start). Keep overlay text very short (a few words). Use only the allowed "
            "enum values for style fields. Call submit_edit_plan with your decision."
        ),
        tools=[EDIT_PLAN_TOOL],
        tool_choice={"type": "tool", "name": "submit_edit_plan"},
        messages=[{"role": "user", "content": "\n".join(context_lines)}],
    )
    for block in resp.content:
        if block.type == "tool_use":
            return block.input
    raise RuntimeError("Claude did not return an edit plan.")
UPDATEEOF2

mkdir -p backend
cat > backend/render.py <<'UPDATEEOF3'
"""Executes an AI-generated edit plan with ffmpeg: captions (ASS), overlays
(drawtext), Ken Burns zoom, color grading, and aspect-ratio cropping.
"""
import subprocess
import tempfile
from pathlib import Path
from typing import Optional

from transcribe import Transcript, Word

ASS_FONT_FAMILY = "DejaVu Sans"
OVERLAY_FONT_FILE = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"

OUT_SIZES = {
    "9:16": (1080, 1920),
    "1:1": (1080, 1080),
    "16:9": (1920, 1080),
}

COLOR_GRADE_FILTERS = {
    "none": None,
    "warm_professional": "eq=contrast=1.05:saturation=1.05,curves=r='0/0 0.5/0.58 1/1':b='0/0 0.5/0.42 1/1'",
    "cool_cinematic": "eq=contrast=1.1:saturation=0.85:brightness=-0.02,curves=b='0/0.05 0.5/0.55 1/1'",
    "vibrant_social": "eq=contrast=1.12:saturation=1.35:brightness=0.02",
    "teal_orange": "eq=saturation=1.15,curves=r='0/0.05 0.5/0.5 1/0.95':b='0/0.1 0.5/0.45 1/0.85'",
}

ZOOM_PARAMS = {
    "subtle": dict(cap=1.15, speed=0.0006),
    "moderate": dict(cap=1.35, speed=0.0012),
}

CAPTION_PRESETS = {
    "bold_center": dict(size_frac=0.075, alignment=5, outline=4, shadow=0, box=False, bold=True, italic=False),
    "minimal_bottom": dict(size_frac=0.04, alignment=2, outline=1, shadow=0, box=True, bold=False, italic=False),
    "karaoke_highlight": dict(size_frac=0.06, alignment=2, outline=3, shadow=0, box=False, bold=True, italic=False),
    "cinematic_subtitle": dict(size_frac=0.035, alignment=2, outline=1, shadow=1, box=False, bold=False, italic=True),
}

POSITION_ALIGNMENT_OVERRIDE = {"top": 8, "center": 5, "bottom": 2}


# ---------------------------------------------------------------------------
# ASS captions
# ---------------------------------------------------------------------------
def _ass_time(seconds: float) -> str:
    seconds = max(0.0, seconds)
    h = int(seconds // 3600)
    m = int((seconds % 3600) // 60)
    s = int(seconds % 60)
    cs = int(round((seconds - int(seconds)) * 100))
    if cs >= 100:
        cs = 0
        s += 1
    return f"{h}:{m:02d}:{s:02d}.{cs:02d}"


def _hex_to_ass_style_color(hex_color: str) -> str:
    hex_color = (hex_color or "").lstrip("#")
    if len(hex_color) != 6:
        hex_color = "FFFFFF"
    r, g, b = hex_color[0:2], hex_color[2:4], hex_color[4:6]
    return f"&H00{b}{g}{r}".upper()


def _hex_to_ass_inline_color(hex_color: str) -> str:
    hex_color = (hex_color or "").lstrip("#")
    if len(hex_color) != 6:
        hex_color = "FFFFFF"
    r, g, b = hex_color[0:2], hex_color[2:4], hex_color[4:6]
    return f"&H{b}{g}{r}&".upper()


def _chunk_words(words: list[Word], max_words: int, max_gap: float, max_span: float) -> list[list[Word]]:
    chunks: list[list[Word]] = []
    current: list[Word] = []
    for w in words:
        if current:
            gap = w.start - current[-1].end
            span = w.end - current[0].start
            if gap > max_gap or len(current) >= max_words or span > max_span:
                chunks.append(current)
                current = []
        current.append(w)
    if current:
        chunks.append(current)
    return chunks


def _words_in_range(transcript: Transcript, start: float, end: float) -> list[Word]:
    out = []
    for seg in transcript.segments:
        for w in seg.words:
            if w.end <= start or w.start >= end:
                continue
            out.append(Word(word=w.word, start=max(w.start, start) - start, end=min(w.end, end) - start))
    return out


def build_ass_captions(
    transcript: Transcript,
    captions_plan: dict,
    trim_start: float,
    trim_end: float,
    out_w: int,
    out_h: int,
) -> Optional[Path]:
    if not captions_plan or not captions_plan.get("enabled"):
        return None
    style = captions_plan.get("style", "minimal_bottom")
    if style == "none" or style not in CAPTION_PRESETS:
        return None

    words = _words_in_range(transcript, trim_start, trim_end)
    if not words:
        return None

    preset = CAPTION_PRESETS[style]
    alignment = POSITION_ALIGNMENT_OVERRIDE.get(captions_plan.get("position"), preset["alignment"])
    font_color = _hex_to_ass_style_color(captions_plan.get("font_color", "#FFFFFF"))
    highlight_color = _hex_to_ass_inline_color(captions_plan.get("highlight_color", "#FFD700"))
    reset_color = _hex_to_ass_inline_color(captions_plan.get("font_color", "#FFFFFF"))
    font_size = max(14, int(out_h * preset["size_frac"]))
    # Bottom-anchored captions need enough clearance to not collide with a
    # lower-third overlay, which sits near the true bottom edge.
    margin_v = int(out_h * (0.16 if alignment == 2 else 0.08))
    border_style = 3 if preset["box"] else 1

    lines = [
        "[Script Info]",
        "ScriptType: v4.00+",
        f"PlayResX: {out_w}",
        f"PlayResY: {out_h}",
        "WrapStyle: 0",
        "",
        "[V4+ Styles]",
        "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, "
        "Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, "
        "MarginR, MarginV, Encoding",
        f"Style: Default,{ASS_FONT_FAMILY},{font_size},{font_color},&H000000FF,&H00000000,&H80000000,"
        f"{-1 if preset['bold'] else 0},{-1 if preset['italic'] else 0},0,0,100,100,0,0,{border_style},"
        f"{preset['outline']},{preset['shadow']},{alignment},30,30,{margin_v},1",
        "",
        "[Events]",
        "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
    ]

    if style == "cinematic_subtitle":
        chunks = _chunk_words(words, max_words=10, max_gap=0.8, max_span=5.0)
        for chunk in chunks:
            text = " ".join(w.word for w in chunk)
            lines.append(f"Dialogue: 0,{_ass_time(chunk[0].start)},{_ass_time(chunk[-1].end)},Default,,0,0,0,,{text}")
    elif style == "karaoke_highlight":
        line_chunks = _chunk_words(words, max_words=5, max_gap=0.8, max_span=3.0)
        for chunk in line_chunks:
            for i, active in enumerate(chunk):
                parts = []
                for j, w in enumerate(chunk):
                    if j == i:
                        parts.append(f"{{\\c{highlight_color}}}{w.word}{{\\c{reset_color}}}")
                    else:
                        parts.append(w.word)
                text = " ".join(parts)
                end_t = chunk[i + 1].start if i + 1 < len(chunk) else active.end
                end_t = max(end_t, active.start + 0.05)
                lines.append(f"Dialogue: 0,{_ass_time(active.start)},{_ass_time(end_t)},Default,,0,0,0,,{text}")
    else:
        chunks = _chunk_words(words, max_words=4, max_gap=0.6, max_span=2.2)
        for chunk in chunks:
            text = " ".join(w.word for w in chunk)
            lines.append(f"Dialogue: 0,{_ass_time(chunk[0].start)},{_ass_time(chunk[-1].end)},Default,,0,0,0,,{text}")

    fd, path = tempfile.mkstemp(suffix=".ass")
    tmp = Path(path)
    tmp.write_text("\n".join(lines), encoding="utf-8")
    import os
    os.close(fd)
    return tmp


# ---------------------------------------------------------------------------
# Overlays (drawtext, via textfile= to avoid filtergraph escaping issues)
# ---------------------------------------------------------------------------
def build_overlay_filters(overlays: list[dict], out_w: int, out_h: int) -> tuple[list[str], list[Path]]:
    filters = []
    temp_files = []
    for ov in overlays or []:
        start = float(ov.get("time", 0) or 0)
        dur = float(ov.get("duration", 2.0) or 2.0)
        end = start + dur
        content = str(ov.get("content", "")).strip()[:80]
        if not content:
            continue
        kind = ov.get("type", "text")

        fd, txt_path = tempfile.mkstemp(suffix=".txt")
        Path(txt_path).write_text(content, encoding="utf-8")
        import os
        os.close(fd)
        temp_files.append(Path(txt_path))
        textfile_arg = txt_path.replace("\\", "/").replace(":", "\\:")

        enable = f"between(t\\,{start:.2f}\\,{end:.2f})"
        if kind == "lower_third":
            f = (
                f"drawtext=fontfile='{OVERLAY_FONT_FILE}':textfile='{textfile_arg}':fontsize={int(out_h*0.045)}:"
                f"fontcolor=white:box=1:boxcolor=black@0.55:boxborderw=14:"
                f"x=40:y=h-{int(out_h*0.09)}:enable='{enable}'"
            )
        elif kind == "tag":
            f = (
                f"drawtext=fontfile='{OVERLAY_FONT_FILE}':textfile='{textfile_arg}':fontsize={int(out_h*0.03)}:"
                f"fontcolor=white:box=1:boxcolor=0x3A7BFD@0.85:boxborderw=10:"
                f"x=w-tw-40:y=40:enable='{enable}'"
            )
        else:
            f = (
                f"drawtext=fontfile='{OVERLAY_FONT_FILE}':textfile='{textfile_arg}':fontsize={int(out_h*0.06)}:"
                f"fontcolor=white:box=1:boxcolor=black@0.45:boxborderw=16:"
                f"x=(w-tw)/2:y=(h-th)/2:enable='{enable}'"
            )
        filters.append(f)
    return filters, temp_files


# ---------------------------------------------------------------------------
# Zoom (Ken Burns) and aspect ratio
# ---------------------------------------------------------------------------
def build_zoom_filter(intensity: str, out_w: int, out_h: int, fps: int) -> str:
    params = ZOOM_PARAMS.get(intensity, ZOOM_PARAMS["subtle"])
    upscale_w, upscale_h = out_w * 2, out_h * 2
    return (
        f"scale={upscale_w}:{upscale_h},"
        f"zoompan=z='min(zoom+{params['speed']},{params['cap']})':"
        f"x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)':d=1:s={out_w}x{out_h}:fps={fps}"
    )


def build_aspect_filter(aspect_ratio: str, out_w: int, out_h: int) -> Optional[str]:
    if aspect_ratio not in OUT_SIZES:
        return None
    tw, th = out_w, out_h
    # Commas inside the expression must be escaped: the -vf string is itself
    # comma-separated between chained filters.
    crop_w = f"if(gt(iw/ih\\,{tw}/{th})\\,ih*{tw}/{th}\\,iw)"
    crop_h = f"if(gt(iw/ih\\,{tw}/{th})\\,ih\\,iw*{th}/{tw})"
    return f"crop={crop_w}:{crop_h},scale={tw}:{th}"


# ---------------------------------------------------------------------------
# Orchestration
# ---------------------------------------------------------------------------
def render_smart_edit(
    source: Path,
    transcript: Transcript,
    plan: dict,
    dest: Path,
    source_w: int,
    source_h: int,
    source_fps: float = 30.0,
) -> None:
    trim_start = max(0.0, float(plan.get("trim_start", 0.0) or 0.0))
    trim_end = float(plan.get("trim_end", 0.0) or 0.0)
    duration = trim_end - trim_start
    if duration <= 0:
        raise ValueError("Invalid trim range in edit plan (trim_end must be after trim_start).")

    aspect = plan.get("aspect_ratio", "original")
    if aspect in OUT_SIZES:
        out_w, out_h = OUT_SIZES[aspect]
    else:
        out_w, out_h = source_w, source_h
        out_w += out_w % 2
        out_h += out_h % 2

    filters: list[str] = []
    temp_files: list[Path] = []

    aspect_f = build_aspect_filter(aspect, out_w, out_h)
    if aspect_f:
        filters.append(aspect_f)

    zoom_plan = plan.get("zoom") or {}
    if zoom_plan.get("enabled"):
        fps = int(round(source_fps)) if source_fps and source_fps > 0 else 30
        fps = max(15, min(fps, 60))
        filters.append(build_zoom_filter(zoom_plan.get("intensity", "subtle"), out_w, out_h, fps))

    grade_f = COLOR_GRADE_FILTERS.get(plan.get("color_grade", "none"))
    if grade_f:
        filters.append(grade_f)

    overlay_filters, overlay_tmp = build_overlay_filters(plan.get("overlays", []), out_w, out_h)
    filters.extend(overlay_filters)
    temp_files.extend(overlay_tmp)

    ass_path = build_ass_captions(transcript, plan.get("captions", {}), trim_start, trim_end, out_w, out_h)
    if ass_path:
        escaped = str(ass_path).replace("\\", "/").replace(":", "\\:")
        filters.append(f"ass='{escaped}'")
        temp_files.append(ass_path)

    cmd = ["ffmpeg", "-y", "-ss", f"{trim_start:.3f}", "-i", str(source), "-t", f"{duration:.3f}"]
    if filters:
        cmd += ["-vf", ",".join(filters)]
    cmd += [
        "-c:v", "libx264", "-preset", "veryfast", "-crf", "20",
        "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart",
        str(dest),
    ]

    try:
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=1800)
    finally:
        for f in temp_files:
            f.unlink(missing_ok=True)

    if result.returncode != 0:
        tail = "\n".join(result.stderr.strip().splitlines()[-30:])
        raise RuntimeError(f"ffmpeg render failed: {tail}")
UPDATEEOF3

mkdir -p backend
cat > backend/transcribe.py <<'UPDATEEOF4'
"""Local speech-to-text transcription using faster-whisper (no API key required)."""
from dataclasses import dataclass, field
from pathlib import Path
from typing import Optional

_model = None
_model_size = None

# "small" is a good CPU speed/accuracy tradeoff. Override via settings.
DEFAULT_WHISPER_MODEL = "small"


def _get_model(model_size: str = DEFAULT_WHISPER_MODEL):
    global _model, _model_size
    if _model is None or _model_size != model_size:
        from faster_whisper import WhisperModel
        _model = WhisperModel(model_size, device="cpu", compute_type="int8")
        _model_size = model_size
    return _model


@dataclass
class Word:
    word: str
    start: float
    end: float


@dataclass
class Segment:
    text: str
    start: float
    end: float
    words: list[Word] = field(default_factory=list)


@dataclass
class Transcript:
    language: str
    duration: float
    segments: list[Segment]

    @property
    def full_text(self) -> str:
        return " ".join(s.text.strip() for s in self.segments)

    def to_json(self) -> dict:
        return {
            "language": self.language,
            "duration": self.duration,
            "segments": [
                {
                    "text": s.text,
                    "start": s.start,
                    "end": s.end,
                    "words": [{"word": w.word, "start": w.start, "end": w.end} for w in s.words],
                }
                for s in self.segments
            ],
        }


def transcribe_video(path: Path, model_size: str = DEFAULT_WHISPER_MODEL, video_duration: Optional[float] = None) -> Transcript:
    model = _get_model(model_size)
    segments_iter, info = model.transcribe(str(path), word_timestamps=True, vad_filter=True)

    segments: list[Segment] = []
    for seg in segments_iter:
        words = [Word(word=w.word.strip(), start=w.start, end=w.end) for w in (seg.words or [])]
        segments.append(Segment(text=seg.text.strip(), start=seg.start, end=seg.end, words=words))

    return Transcript(
        language=info.language,
        duration=video_duration or (segments[-1].end if segments else 0.0),
        segments=segments,
    )
UPDATEEOF4

mkdir -p frontend
cat > frontend/index.html <<'UPDATEEOF5'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0" />
<title>Video Editor</title>
<link rel="icon" href="data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🎬</text></svg>" />
<link rel="stylesheet" href="/style.css" />
</head>
<body>
<div class="app">
  <header>
    <h1>Video Editor</h1>
    <p class="subtitle">Upload → Trim → Reorder → Join → Download</p>
  </header>

  <section class="panel" id="settings-panel">
    <h2 id="settings-toggle" class="collapsible">⚙ AI Settings <span class="chev">▸</span></h2>
    <div id="settings-body" hidden>
      <p class="hint">Smart Edit uses Claude to make editorial decisions. Paste your Anthropic API key below
        (from <span class="mono">console.anthropic.com</span>) — it's saved locally on this machine only, never
        uploaded anywhere else.</p>
      <div class="trim-controls">
        <label style="flex:1; min-width:260px;">
          Anthropic API key
          <input type="password" id="api-key-input" placeholder="sk-ant-..." style="width:100%;" />
        </label>
        <label>
          Whisper model
          <select id="whisper-model-select">
            <option value="tiny">tiny (fastest)</option>
            <option value="base">base</option>
            <option value="small" selected>small (recommended)</option>
            <option value="medium">medium (slower, more accurate)</option>
          </select>
        </label>
        <button id="save-settings-btn" class="primary">Save</button>
      </div>
      <div id="settings-status" class="status"></div>
    </div>
  </section>

  <section class="panel" id="upload-panel">
    <h2>1. Upload a video</h2>
    <input type="file" id="file-input" accept="video/*" />
    <div id="upload-status" class="status"></div>
  </section>

  <section class="panel" id="smart-edit-panel" hidden>
    <h2>✨ AI Smart Edit</h2>
    <p class="hint">Let Claude plan and render an edit of this video automatically.</p>

    <div class="trim-controls">
      <label>
        Style category
        <select id="se-category">
          <option value="interview_social">Interview / Social media</option>
          <option value="professional">Professional / High quality</option>
          <option value="match_reference">Match a reference video</option>
        </select>
      </label>

      <label id="se-age-group-wrap">
        Audience age group
        <select id="se-age-group">
          <option value="kids">Kids (6-9)</option>
          <option value="tweens">Tweens (10-12)</option>
          <option value="teens" selected>Teens (13-17)</option>
          <option value="adults">Adults</option>
        </select>
      </label>

      <label id="se-video-style-wrap" hidden>
        Professional style
        <select id="se-video-style">
          <option value="movie" selected>Movie-style</option>
          <option value="teaser">Teaser / Trailer</option>
          <option value="documentary">Documentary</option>
          <option value="corporate">Corporate</option>
        </select>
      </label>

      <label>
        Captions
        <select id="se-captions">
          <option value="auto" selected>Auto (let AI decide)</option>
          <option value="bold_center">Bold center</option>
          <option value="minimal_bottom">Minimal bottom</option>
          <option value="karaoke_highlight">Karaoke highlight</option>
          <option value="cinematic_subtitle">Cinematic subtitle</option>
          <option value="none">No captions</option>
        </select>
      </label>
    </div>

    <div id="se-reference-wrap" class="trim-controls" hidden style="margin-top:10px;">
      <label style="flex:1;">
        Reference video (edit mine to match this one's style)
        <input type="file" id="se-reference-input" accept="video/*" />
      </label>
      <div id="se-reference-status" class="status"></div>
    </div>

    <div style="margin-top:12px;">
      <label>
        Notes / prompt (optional)
        <textarea id="se-prompt" rows="3" style="width:100%; margin-top:4px; padding:8px; border-radius:6px; border:1px solid #3a3f47; background:#14161a; color:#e6e6e6; font-family:inherit;" placeholder="e.g. keep it under 30 seconds, emphasize the product reveal, upbeat tone..."></textarea>
      </label>
    </div>

    <div style="margin-top:12px;">
      <button id="se-generate-btn" class="primary">Generate Smart Edit</button>
    </div>
    <div id="se-status" class="status"></div>

    <div id="se-result" hidden style="margin-top:16px;">
      <video id="se-result-player" controls></video>
      <p id="se-editor-notes" class="hint"></p>
      <a id="se-download-link" class="primary button" download>Download smart edit</a>
    </div>
  </section>

  <section class="panel" id="trim-panel" hidden>
    <h2>2. Trim a clip</h2>
    <video id="preview-player" controls></video>
    <div class="trim-controls">
      <label>
        Start (s)
        <input type="number" id="start-input" min="0" step="0.1" value="0" />
      </label>
      <label>
        End (s)
        <input type="number" id="end-input" min="0" step="0.1" value="0" />
      </label>
      <button id="use-current-start">Use current time as start</button>
      <button id="use-current-end">Use current time as end</button>
      <button id="add-clip-btn" class="primary">Add trimmed clip</button>
    </div>
    <div id="trim-status" class="status"></div>
  </section>

  <section class="panel" id="clips-panel">
    <h2>3. Clip order</h2>
    <p class="hint">Clips are joined in this order. Use the arrows to reorder, or remove one you don't want.</p>
    <ul id="clip-list"></ul>
    <div class="join-controls">
      <button id="join-btn" class="primary" disabled>Join &amp; Export</button>
      <div id="join-status" class="status"></div>
    </div>
  </section>

  <section class="panel" id="result-panel" hidden>
    <h2>4. Download</h2>
    <video id="result-player" controls></video>
    <div>
      <a id="download-link" class="primary button" download>Download final video</a>
    </div>
  </section>
</div>

<script src="/app.js"></script>
</body>
</html>
UPDATEEOF5

mkdir -p frontend
cat > frontend/style.css <<'UPDATEEOF6'
* { box-sizing: border-box; }

[hidden] { display: none !important; }

body {
  font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
  background: #14161a;
  color: #e6e6e6;
  margin: 0;
  padding: 0;
}

.app {
  max-width: 780px;
  margin: 0 auto;
  padding: 24px 16px 80px;
}

header h1 {
  margin-bottom: 4px;
}

.subtitle {
  color: #9aa0a6;
  margin-top: 0;
}

.panel {
  background: #1e2126;
  border: 1px solid #2c3038;
  border-radius: 10px;
  padding: 18px 20px;
  margin-bottom: 20px;
}

.panel h2 {
  margin-top: 0;
  font-size: 1.05rem;
}

.hint {
  color: #9aa0a6;
  font-size: 0.9rem;
  margin-top: -6px;
}

video {
  width: 100%;
  max-height: 420px;
  background: #000;
  border-radius: 6px;
  display: block;
  margin-bottom: 12px;
}

.trim-controls {
  display: flex;
  flex-wrap: wrap;
  gap: 10px;
  align-items: center;
}

label {
  display: flex;
  flex-direction: column;
  font-size: 0.8rem;
  color: #9aa0a6;
  gap: 4px;
}

input[type="number"] {
  width: 100px;
  padding: 6px 8px;
  border-radius: 6px;
  border: 1px solid #3a3f47;
  background: #14161a;
  color: #e6e6e6;
}

input[type="file"] {
  color: #e6e6e6;
}

button {
  padding: 8px 14px;
  border-radius: 6px;
  border: 1px solid #3a3f47;
  background: #262a31;
  color: #e6e6e6;
  cursor: pointer;
  font-size: 0.9rem;
}

button:hover:not(:disabled) {
  background: #31353d;
}

button:disabled {
  opacity: 0.5;
  cursor: not-allowed;
}

button.primary, a.button {
  background: #3a7bfd;
  border-color: #3a7bfd;
  color: #fff;
  font-weight: 600;
  text-decoration: none;
  display: inline-block;
}

button.primary:hover:not(:disabled), a.button:hover {
  background: #5b8fff;
}

.status {
  margin-top: 10px;
  font-size: 0.88rem;
  min-height: 1.2em;
}

.status.error { color: #ff6b6b; }
.status.success { color: #4dd68c; }
.status.working { color: #f4c542; }

#clip-list {
  list-style: none;
  padding: 0;
  margin: 0 0 14px;
}

#clip-list li {
  display: flex;
  align-items: center;
  gap: 10px;
  background: #14161a;
  border: 1px solid #2c3038;
  border-radius: 6px;
  padding: 8px 10px;
  margin-bottom: 8px;
}

#clip-list .clip-info {
  flex: 1;
  font-size: 0.88rem;
}

#clip-list .clip-source {
  color: #9aa0a6;
  font-size: 0.78rem;
}

#clip-list .clip-actions {
  display: flex;
  gap: 4px;
}

.join-controls {
  display: flex;
  align-items: center;
  gap: 14px;
}

.collapsible {
  cursor: pointer;
  user-select: none;
  display: flex;
  align-items: center;
  gap: 8px;
}

.chev {
  font-size: 0.8em;
  color: #9aa0a6;
  transition: transform 0.15s ease;
}

.chev.open {
  transform: rotate(90deg);
}

.mono {
  font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  background: #14161a;
  padding: 1px 5px;
  border-radius: 4px;
}

select, textarea {
  padding: 6px 8px;
  border-radius: 6px;
  border: 1px solid #3a3f47;
  background: #14161a;
  color: #e6e6e6;
  font-size: 0.9rem;
}
UPDATEEOF6

mkdir -p frontend
cat > frontend/app.js <<'UPDATEEOF7'
const state = {
  uploadId: null,
  uploadDuration: 0,
  clips: [], // { clipId, sourceName, start, end, duration, url }
};

const el = (id) => document.getElementById(id);

const fileInput = el("file-input");
const uploadStatus = el("upload-status");
const trimPanel = el("trim-panel");
const previewPlayer = el("preview-player");
const startInput = el("start-input");
const endInput = el("end-input");
const trimStatus = el("trim-status");
const clipList = el("clip-list");
const joinBtn = el("join-btn");
const joinStatus = el("join-status");
const resultPanel = el("result-panel");
const resultPlayer = el("result-player");
const downloadLink = el("download-link");

function setStatus(node, message, kind) {
  node.textContent = message || "";
  node.className = "status" + (kind ? " " + kind : "");
}

function fmtTime(seconds) {
  const s = Math.max(0, seconds || 0);
  const m = Math.floor(s / 60);
  const rem = (s % 60).toFixed(1);
  return `${m}:${rem.padStart(4, "0")}`;
}

// ---------------------------------------------------------------------------
// Upload
// ---------------------------------------------------------------------------
fileInput.addEventListener("change", async () => {
  const file = fileInput.files[0];
  if (!file) return;

  setStatus(uploadStatus, `Uploading ${file.name}...`, "working");
  const formData = new FormData();
  formData.append("file", file);

  try {
    const res = await fetch("/api/upload", { method: "POST", body: formData });
    const data = await res.json();
    if (!res.ok) throw new Error(data.detail || "Upload failed");

    state.uploadId = data.upload_id;
    state.uploadDuration = data.duration;
    state.uploadName = data.original_name;

    previewPlayer.src = data.url;
    startInput.value = "0";
    startInput.max = data.duration.toFixed(1);
    endInput.value = data.duration.toFixed(1);
    endInput.max = data.duration.toFixed(1);

    trimPanel.hidden = false;
    el("smart-edit-panel").hidden = false;
    setStatus(
      uploadStatus,
      `Uploaded "${data.original_name}" — duration ${fmtTime(data.duration)}`,
      "success"
    );
  } catch (err) {
    setStatus(uploadStatus, err.message, "error");
  }
});

el("use-current-start").addEventListener("click", () => {
  startInput.value = previewPlayer.currentTime.toFixed(1);
});

el("use-current-end").addEventListener("click", () => {
  endInput.value = previewPlayer.currentTime.toFixed(1);
});

// ---------------------------------------------------------------------------
// Trim
// ---------------------------------------------------------------------------
el("add-clip-btn").addEventListener("click", async () => {
  if (!state.uploadId) return;
  const start = parseFloat(startInput.value);
  const end = parseFloat(endInput.value);

  if (isNaN(start) || isNaN(end) || end <= start) {
    setStatus(trimStatus, "End time must be greater than start time.", "error");
    return;
  }

  setStatus(trimStatus, "Trimming clip...", "working");
  try {
    const res = await fetch("/api/trim", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ upload_id: state.uploadId, start, end }),
    });
    const data = await res.json();
    if (!res.ok) throw new Error(data.detail || "Trim failed");

    state.clips.push({
      clipId: data.clip_id,
      sourceName: data.source_name,
      start: data.start,
      end: data.end,
      duration: data.duration,
      url: data.url,
    });
    renderClipList();
    setStatus(trimStatus, `Clip added (${fmtTime(data.duration)}).`, "success");
  } catch (err) {
    setStatus(trimStatus, err.message, "error");
  }
});

// ---------------------------------------------------------------------------
// Clip list (reorder / remove)
// ---------------------------------------------------------------------------
function renderClipList() {
  clipList.innerHTML = "";
  state.clips.forEach((clip, index) => {
    const li = document.createElement("li");

    const info = document.createElement("div");
    info.className = "clip-info";
    info.innerHTML = `${index + 1}. ${fmtTime(clip.start)} &ndash; ${fmtTime(clip.end)} (${fmtTime(clip.duration)})<br>
      <span class="clip-source">from ${clip.sourceName || "upload"}</span>`;

    const actions = document.createElement("div");
    actions.className = "clip-actions";

    const upBtn = document.createElement("button");
    upBtn.textContent = "↑";
    upBtn.disabled = index === 0;
    upBtn.onclick = () => moveClip(index, -1);

    const downBtn = document.createElement("button");
    downBtn.textContent = "↓";
    downBtn.disabled = index === state.clips.length - 1;
    downBtn.onclick = () => moveClip(index, 1);

    const removeBtn = document.createElement("button");
    removeBtn.textContent = "Remove";
    removeBtn.onclick = () => removeClip(index);

    actions.append(upBtn, downBtn, removeBtn);
    li.append(info, actions);
    clipList.appendChild(li);
  });

  joinBtn.disabled = state.clips.length === 0;
}

function moveClip(index, delta) {
  const target = index + delta;
  if (target < 0 || target >= state.clips.length) return;
  const [item] = state.clips.splice(index, 1);
  state.clips.splice(target, 0, item);
  renderClipList();
}

function removeClip(index) {
  state.clips.splice(index, 1);
  renderClipList();
}

// ---------------------------------------------------------------------------
// Join / export
// ---------------------------------------------------------------------------
joinBtn.addEventListener("click", async () => {
  if (state.clips.length === 0) return;

  setStatus(joinStatus, "Joining clips... this can take a moment.", "working");
  joinBtn.disabled = true;

  try {
    const res = await fetch("/api/join", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ clip_ids: state.clips.map((c) => c.clipId) }),
    });
    const data = await res.json();
    if (!res.ok) throw new Error(data.detail || "Join failed");

    resultPlayer.src = data.url;
    downloadLink.href = `/api/download/${data.output_id}`;
    resultPanel.hidden = false;
    resultPanel.scrollIntoView({ behavior: "smooth" });
    setStatus(joinStatus, `Export ready (${fmtTime(data.duration)}).`, "success");
  } catch (err) {
    setStatus(joinStatus, err.message, "error");
  } finally {
    joinBtn.disabled = state.clips.length === 0;
  }
});

renderClipList();

// ---------------------------------------------------------------------------
// Settings (Anthropic API key / whisper model)
// ---------------------------------------------------------------------------
const settingsToggle = el("settings-toggle");
const settingsBody = el("settings-body");
const settingsChev = settingsToggle.querySelector(".chev");
const apiKeyInput = el("api-key-input");
const whisperModelSelect = el("whisper-model-select");
const settingsStatus = el("settings-status");

settingsToggle.addEventListener("click", () => {
  settingsBody.hidden = !settingsBody.hidden;
  settingsChev.classList.toggle("open", !settingsBody.hidden);
});

async function loadSettings() {
  try {
    const res = await fetch("/api/settings");
    const data = await res.json();
    whisperModelSelect.value = data.whisper_model || "small";
    apiKeyInput.placeholder = data.has_api_key ? "•••••••••••••••• (saved — enter a new key to replace it)" : "sk-ant-...";
    if (!data.has_api_key) {
      settingsBody.hidden = false;
      settingsChev.classList.add("open");
    }
  } catch (err) {
    // Non-fatal; settings panel just stays with defaults.
  }
}

el("save-settings-btn").addEventListener("click", async () => {
  setStatus(settingsStatus, "Saving...", "working");
  try {
    const res = await fetch("/api/settings", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        anthropic_api_key: apiKeyInput.value,
        whisper_model: whisperModelSelect.value,
      }),
    });
    const data = await res.json();
    if (!res.ok) throw new Error(data.detail || "Failed to save settings");
    apiKeyInput.value = "";
    apiKeyInput.placeholder = data.has_api_key ? "•••••••••••••••• (saved — enter a new key to replace it)" : "sk-ant-...";
    setStatus(settingsStatus, "Settings saved.", "success");
  } catch (err) {
    setStatus(settingsStatus, err.message, "error");
  }
});

loadSettings();

// ---------------------------------------------------------------------------
// AI Smart Edit
// ---------------------------------------------------------------------------
const smartEditPanel = el("smart-edit-panel");
const seCategory = el("se-category");
const seAgeGroupWrap = el("se-age-group-wrap");
const seAgeGroup = el("se-age-group");
const seVideoStyleWrap = el("se-video-style-wrap");
const seVideoStyle = el("se-video-style");
const seReferenceWrap = el("se-reference-wrap");
const seReferenceInput = el("se-reference-input");
const seReferenceStatus = el("se-reference-status");
const seCaptions = el("se-captions");
const sePrompt = el("se-prompt");
const seGenerateBtn = el("se-generate-btn");
const seStatus = el("se-status");
const seResult = el("se-result");
const seResultPlayer = el("se-result-player");
const seEditorNotes = el("se-editor-notes");
const seDownloadLink = el("se-download-link");

let seReferenceUploadId = null;

function updateSmartEditVisibility() {
  const category = seCategory.value;
  seAgeGroupWrap.hidden = category !== "interview_social";
  seVideoStyleWrap.hidden = category !== "professional";
  seReferenceWrap.hidden = category !== "match_reference";
}

seCategory.addEventListener("change", updateSmartEditVisibility);
updateSmartEditVisibility();

seReferenceInput.addEventListener("change", async () => {
  const file = seReferenceInput.files[0];
  if (!file) return;
  setStatus(seReferenceStatus, `Uploading reference "${file.name}"...`, "working");
  const formData = new FormData();
  formData.append("file", file);
  try {
    const res = await fetch("/api/upload", { method: "POST", body: formData });
    const data = await res.json();
    if (!res.ok) throw new Error(data.detail || "Reference upload failed");
    seReferenceUploadId = data.upload_id;
    setStatus(seReferenceStatus, `Reference "${data.original_name}" ready.`, "success");
  } catch (err) {
    setStatus(seReferenceStatus, err.message, "error");
  }
});

seGenerateBtn.addEventListener("click", async () => {
  if (!state.uploadId) return;
  const category = seCategory.value;
  if (category === "match_reference" && !seReferenceUploadId) {
    setStatus(seStatus, "Upload a reference video first.", "error");
    return;
  }

  const styleParam = category === "interview_social" ? seAgeGroup.value
    : category === "professional" ? seVideoStyle.value
    : "";

  seGenerateBtn.disabled = true;
  setStatus(seStatus, "Working... transcribing audio, planning the edit, then rendering. This can take a few minutes.", "working");

  try {
    const res = await fetch("/api/smart-edit", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        upload_id: state.uploadId,
        category,
        style_param: styleParam,
        captions_choice: seCaptions.value,
        user_prompt: sePrompt.value,
        reference_upload_id: category === "match_reference" ? seReferenceUploadId : null,
      }),
    });
    const data = await res.json();
    if (!res.ok) throw new Error(data.detail || "Smart edit failed");

    seResultPlayer.src = data.url;
    seDownloadLink.href = `/api/download/${data.output_id}`;
    seEditorNotes.textContent = data.editor_notes || "";
    seResult.hidden = false;
    seResult.scrollIntoView({ behavior: "smooth" });
    setStatus(seStatus, `Smart edit ready (${fmtTime(data.duration)}).`, "success");
  } catch (err) {
    setStatus(seStatus, err.message, "error");
  } finally {
    seGenerateBtn.disabled = false;
  }
});
UPDATEEOF7

cat > README.md <<'UPDATEEOF8'
# Video Editor Tool

A simple local web app for trimming/joining video clips, plus an AI-assisted
"Smart Edit" mode.

## Requirements

- Python 3.9+
- FFmpeg (must be on your `PATH`)
- An Anthropic API key (only needed for the AI Smart Edit feature — get one
  at console.anthropic.com)

## Setup

```bash
pip install -r backend/requirements.txt
```

## Run

```bash
./run.sh
```

Then open **http://localhost:8000** in your browser.

## Manual editing

1. Upload a video file.
2. Set a start/end time and click "Add trimmed clip" (repeat for more clips,
   from the same or different uploads).
3. Reorder or remove clips in the list.
4. Click "Join & Export" to render the final video.
5. Click "Download final video".

## AI Smart Edit

Open the "AI Settings" panel at the top and paste your Anthropic API key
(saved locally, never sent anywhere else). Then, after uploading a video,
use the "AI Smart Edit" panel to:

- **Interview / Social media** — pick an audience age group; the edit gets a
  strong hook, engagement-focused captions/overlays, and pacing suited to
  that audience.
- **Professional / High quality** — pick a style (Movie, Teaser, Documentary,
  Corporate) for a more cinematic, subtler edit.
- **Match a reference video** — upload an example video and the tool
  analyzes its captions, color grade, and pacing, then applies a similar
  style to your footage (best-effort style match, not a literal clone).

You can also choose a caption style explicitly (or turn captions off) and
add free-text notes/instructions. The first run downloads a local speech
recognition model (Whisper) automatically — this needs internet access once.

Files are stored locally under `storage/` (uploads, trimmed clips, and
final exports). Your API key is stored locally in `storage/config.json`,
which is gitignored.
UPDATEEOF8

cat > .gitignore <<'UPDATEEOF9'
storage/uploads/*
storage/clips/*
storage/output/*
storage/metadata.json
storage/config.json
!storage/uploads/.gitkeep
!storage/clips/.gitkeep
!storage/output/.gitkeep

__pycache__/
*.pyc
.venv/
venv/
*.log
UPDATEEOF9

git add -A
git commit -m "Add AI Smart Edit: transcription, Claude-driven edit plans, and rendering"
git push -u origin claude/video-editor-webapp-f3eva7

python3 -m pip install --user -r backend/requirements.txt

echo ""
echo "Update complete. Restart the app: stop it (Ctrl+C in its terminal) and run ./run.sh again."