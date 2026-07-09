import shutil
from pathlib import Path

from fastapi import HTTPException, UploadFile

from app.config import MAX_UPLOAD_BYTES

ALLOWED_VIDEO_EXT = {".mp4", ".mov", ".m4v", ".webm", ".mkv", ".avi"}
ALLOWED_AUDIO_EXT = {".mp3", ".wav", ".m4a", ".aac", ".ogg"}


def save_upload(upload: UploadFile, dest_dir: Path, allowed_ext: set[str]) -> Path:
    suffix = Path(upload.filename or "").suffix.lower()
    if suffix not in allowed_ext:
        raise HTTPException(400, f"Unsupported file type '{suffix}'. Allowed: {', '.join(sorted(allowed_ext))}")

    dest_dir.mkdir(parents=True, exist_ok=True)
    dest = dest_dir / f"input{suffix}"
    size = 0
    with open(dest, "wb") as f:
        while chunk := upload.file.read(1024 * 1024):
            size += len(chunk)
            if size > MAX_UPLOAD_BYTES:
                f.close()
                dest.unlink(missing_ok=True)
                raise HTTPException(400, f"File too large. Max {MAX_UPLOAD_BYTES // (1024 * 1024)}MB")
            f.write(chunk)
    return dest
