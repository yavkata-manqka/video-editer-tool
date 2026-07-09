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
