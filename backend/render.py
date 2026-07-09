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
