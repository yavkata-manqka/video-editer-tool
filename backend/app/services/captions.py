"""Caption (SRT) generation and burn-in styling per age profile."""
from pathlib import Path

from app.services.age_profiles import AgeProfile
from app.services.transcribe import Segment, segments_to_srt

CAPTION_STYLES = {
    "bold_bright": "FontName=Arial,FontSize=16,PrimaryColour=&H0000FFFF,OutlineColour=&H00000000,BorderStyle=1,Outline=3,Bold=1,Alignment=2,MarginV=60",
    "modern": "FontName=Arial,FontSize=14,PrimaryColour=&H00FFFFFF,OutlineColour=&H00000000,BorderStyle=1,Outline=2,Bold=1,Alignment=2,MarginV=50",
    "clean": "FontName=Arial,FontSize=13,PrimaryColour=&H00FFFFFF,OutlineColour=&H00202020,BorderStyle=1,Outline=2,Bold=0,Alignment=2,MarginV=45",
}


def write_srt(segments: list[Segment], out_path: Path, filter_words: set[str] | None = None):
    srt_text = segments_to_srt(segments, filter_words=filter_words)
    out_path.write_text(srt_text, encoding="utf-8")


def burn_in_filter(srt_path: Path, profile: AgeProfile) -> str:
    style = CAPTION_STYLES.get(profile.caption_style, CAPTION_STYLES["clean"])
    escaped = str(srt_path).replace("\\", "/").replace(":", "\\:")
    return f"subtitles='{escaped}':force_style='{style}'"
