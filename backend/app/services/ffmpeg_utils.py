"""Thin wrappers around ffmpeg/ffprobe subprocess calls."""
import json
import re
import subprocess
from pathlib import Path
from typing import Optional


class FFmpegError(RuntimeError):
    pass


# Every intermediate/final encode is capped to this height (never upscaled).
# Phone footage is often 4K; encoding at full resolution through several
# cut/transition/grade passes is the single biggest processing-time cost on
# constrained hardware, and nothing in these modes needs more than 1080p for
# social/web delivery.
MAX_PROCESSING_HEIGHT = 1080
_SCALE_CAP_FILTER = f"scale=-2:'min(ih\\,{MAX_PROCESSING_HEIGHT})'"


def run(cmd: list[str], timeout: Optional[int] = None) -> subprocess.CompletedProcess:
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    if proc.returncode != 0:
        raise FFmpegError(f"Command failed ({' '.join(cmd)}):\n{proc.stderr[-4000:]}")
    return proc


def probe(path: Path) -> dict:
    proc = run([
        "ffprobe", "-v", "quiet", "-print_format", "json",
        "-show_format", "-show_streams", str(path),
    ])
    return json.loads(proc.stdout)


def get_duration(path: Path) -> float:
    info = probe(path)
    return float(info["format"]["duration"])


def get_video_dimensions(path: Path) -> tuple[int, int]:
    info = probe(path)
    for stream in info["streams"]:
        if stream.get("codec_type") == "video":
            return int(stream["width"]), int(stream["height"])
    raise FFmpegError(f"No video stream found in {path}")


def has_audio(path: Path) -> bool:
    info = probe(path)
    return any(s.get("codec_type") == "audio" for s in info["streams"])


def detect_silences(path: Path, noise_db: float = -30.0, min_silence: float = 0.3) -> list[tuple[float, float]]:
    """Returns list of (start, end) silence windows using ffmpeg's silencedetect filter."""
    cmd = [
        "ffmpeg", "-i", str(path),
        "-af", f"silencedetect=noise={noise_db}dB:d={min_silence}",
        "-f", "null", "-",
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    lines = proc.stderr.splitlines()
    silences = []
    start = None
    for line in lines:
        m_start = re.search(r"silence_start:\s*([\d.]+)", line)
        m_end = re.search(r"silence_end:\s*([\d.]+)", line)
        if m_start:
            start = float(m_start.group(1))
        elif m_end and start is not None:
            silences.append((start, float(m_end.group(1))))
            start = None
    return silences


def detect_scene_cuts(path: Path, threshold: float = 0.35) -> list[float]:
    """Returns list of timestamps (seconds) where a hard scene/cut change is detected."""
    cmd = [
        "ffmpeg", "-i", str(path),
        "-filter:v", f"select='gt(scene,{threshold})',showinfo",
        "-f", "null", "-",
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    timestamps = []
    for line in proc.stderr.splitlines():
        m = re.search(r"pts_time:([\d.]+)", line)
        if m:
            timestamps.append(float(m.group(1)))
    return timestamps


def extract_audio(path: Path, out_path: Path, sample_rate: int = 16000):
    run([
        "ffmpeg", "-y", "-i", str(path),
        "-ac", "1", "-ar", str(sample_rate), "-vn",
        str(out_path),
    ])


def trim(src: Path, out_path: Path, start: float, end: float, reencode: bool = True):
    duration = end - start
    if reencode:
        cmd = [
            "ffmpeg", "-y", "-ss", f"{start:.3f}", "-i", str(src),
            "-t", f"{duration:.3f}",
            "-vf", _SCALE_CAP_FILTER,
            "-c:v", "libx264", "-preset", "ultrafast", "-crf", "20",
            "-c:a", "aac", "-b:a", "160k",
            str(out_path),
        ]
    else:
        cmd = [
            "ffmpeg", "-y", "-ss", f"{start:.3f}", "-i", str(src),
            "-t", f"{duration:.3f}", "-c", "copy",
            str(out_path),
        ]
    run(cmd)


def concat_segments(segment_paths: list[Path], out_path: Path, work_dir: Path):
    list_file = work_dir / "concat_list.txt"
    with open(list_file, "w") as f:
        for p in segment_paths:
            f.write(f"file '{p.resolve()}'\n")
    run([
        "ffmpeg", "-y", "-f", "concat", "-safe", "0", "-i", str(list_file),
        "-vf", _SCALE_CAP_FILTER,
        "-c:v", "libx264", "-preset", "veryfast", "-crf", "20",
        "-c:a", "aac", "-b:a", "160k",
        str(out_path),
    ])


def scale_and_crop_to_aspect(src: Path, out_path: Path, aspect: str, video_filters: str = "", audio_filters: str = ""):
    """aspect: '1:1' or '9:16' or '16:9' (passthrough)."""
    if aspect == "1:1":
        vf = "crop='min(iw,ih)':'min(iw,ih)',scale=1080:1080"
    elif aspect == "9:16":
        vf = "crop='min(iw,ih*9/16)':'min(ih,iw*16/9)',scale=1080:1920"
    else:
        vf = "scale=1920:-2"
    if video_filters:
        vf = f"{vf},{video_filters}"
    cmd = [
        "ffmpeg", "-y", "-i", str(src),
        "-vf", vf,
        "-c:v", "libx264", "-preset", "veryfast", "-crf", "20",
    ]
    if audio_filters:
        cmd += ["-af", audio_filters]
    cmd += ["-c:a", "aac", "-b:a", "160k", str(out_path)]
    run(cmd)
