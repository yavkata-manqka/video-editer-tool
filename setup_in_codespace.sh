set -e
mkdir -p backend frontend storage/uploads storage/clips storage/output
touch storage/uploads/.gitkeep storage/clips/.gitkeep storage/output/.gitkeep

cat > .gitignore <<'GITIGNORE_EOF'
storage/uploads/*
storage/clips/*
storage/output/*
storage/metadata.json
!storage/uploads/.gitkeep
!storage/clips/.gitkeep
!storage/output/.gitkeep

__pycache__/
*.pyc
.venv/
venv/
*.log
GITIGNORE_EOF

cat > README.md <<'README_EOF'
# Video Editor Tool

A simple local web app for trimming and joining video clips.

## Requirements

- Python 3.9+
- FFmpeg (must be on your `PATH`)

## Setup

```bash
pip install -r backend/requirements.txt
```

## Run

```bash
./run.sh
```

Then open **http://localhost:8000** in your browser.

## Usage

1. Upload a video file.
2. Set a start/end time and click "Add trimmed clip" (repeat for more clips,
   from the same or different uploads).
3. Reorder or remove clips in the list.
4. Click "Join & Export" to render the final video.
5. Click "Download final video".

Files are stored locally under `storage/` (uploads, trimmed clips, and
final exports).
README_EOF

cat > run.sh <<'RUNEOF'
#!/usr/bin/env bash
# Starts the video editor web app.
set -e
cd "$(dirname "$0")"
python3 -m uvicorn backend.main:app --host 0.0.0.0 --port 8000
RUNEOF
chmod +x run.sh

cat > backend/requirements.txt <<'REQEOF'
fastapi==0.115.0
uvicorn[standard]==0.30.6
python-multipart==0.0.9
REQEOF

cat > backend/main.py <<'PYEOF'
import json
import re
import shutil
import subprocess
import time
import uuid
from pathlib import Path
from typing import Literal

from fastapi import FastAPI, File, HTTPException, Request, UploadFile
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

BASE_DIR = Path(__file__).resolve().parent.parent
STORAGE_DIR = BASE_DIR / "storage"
UPLOADS_DIR = STORAGE_DIR / "uploads"
CLIPS_DIR = STORAGE_DIR / "clips"
OUTPUT_DIR = STORAGE_DIR / "output"
FRONTEND_DIR = BASE_DIR / "frontend"
METADATA_FILE = STORAGE_DIR / "metadata.json"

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
    return {"duration": duration, "width": width, "height": height}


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
PYEOF

cat > frontend/index.html <<'HTMLEOF'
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

  <section class="panel" id="upload-panel">
    <h2>1. Upload a video</h2>
    <input type="file" id="file-input" accept="video/*" />
    <div id="upload-status" class="status"></div>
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
HTMLEOF

cat > frontend/style.css <<'CSSEOF'
* { box-sizing: border-box; }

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
CSSEOF

cat > frontend/app.js <<'JSEOF'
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
JSEOF

git checkout -B claude/video-editor-webapp-f3eva7
git add -A
git commit -m "Add local video editor web app (upload, trim, join, download)"
git push -u origin claude/video-editor-webapp-f3eva7

python3 -m pip install --user -r backend/requirements.txt
which ffmpeg || (sudo apt-get update && sudo apt-get install -y ffmpeg)

echo ""
echo "Setup complete. Start the app with: ./run.sh"
echo "Then open the forwarded port 8000 URL from the Codespace 'Ports' tab."
