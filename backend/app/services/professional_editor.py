"""Mode 2: Professional Videos -> cinematic-feeling edit from raw footage.

Pipeline:
 1. If multiple clips were uploaded, treat them as the shot sequence in
    upload order. If a single clip was uploaded, split it at detected hard
    scene-cuts so we have real edit points to add transitions at.
 2. Chain clips together with crossfade video/audio transitions (xfade +
    acrossfade), transition length tuned by the age profile's cut pace.
 3. Apply a color-grade filter chain (contrast/saturation/gamma + a subtle
    vignette) for a more polished, filmic look, intensity tuned by age
    profile.
 4. Mix in background music: a user-uploaded track if provided, otherwise
    one of the bundled royalty-free instrumental beds chosen from prompt
    keywords / age category, looped and faded to the final duration.
"""
from pathlib import Path

from app.config import MUSIC_DIR
from app.services import captions, ffmpeg_utils
from app.services.age_profiles import PROFANITY_WORDS, AgeProfile, get_profile
from app.services.ffmpeg_utils import FFmpegError, extract_audio, run
from app.services.transcribe import transcribe

MIN_SEGMENT_SECONDS = 2.0
MAX_SEGMENTS_FROM_SPLIT = 8

UPBEAT_KEYWORDS = {"upbeat", "energetic", "fun", "exciting", "fast", "hype", "party", "vibrant"}
CALM_KEYWORDS = {"calm", "relaxed", "gentle", "soft", "slow", "peaceful", "mellow", "emotional"}


def _split_single_clip(src: Path, work_dir: Path, duration: float) -> list[Path]:
    cuts = ffmpeg_utils.detect_scene_cuts(src)
    cuts = [c for c in cuts if MIN_SEGMENT_SECONDS < c < duration - MIN_SEGMENT_SECONDS]
    cuts = sorted(set(round(c, 2) for c in cuts))[: MAX_SEGMENTS_FROM_SPLIT - 1]

    if not cuts:
        return [src]

    bounds = [0.0] + cuts + [duration]
    paths = []
    for i in range(len(bounds) - 1):
        s, e = bounds[i], bounds[i + 1]
        if e - s < MIN_SEGMENT_SECONDS:
            continue
        seg_path = work_dir / f"raw_seg_{i:02d}.mp4"
        ffmpeg_utils.trim(src, seg_path, s, e, reencode=True)
        paths.append(seg_path)
    return paths or [src]


def _normalize_segments(paths: list[Path], work_dir: Path) -> list[Path]:
    """Ensures every segment has gone through the same capped-resolution, fast-preset
    re-encode (raw uploads skip this otherwise), so xfade sees consistent, small frames."""
    normalized = []
    for i, p in enumerate(paths):
        duration = ffmpeg_utils.get_duration(p)
        out = work_dir / f"norm_{i:02d}.mp4"
        ffmpeg_utils.trim(p, out, 0.0, duration, reencode=True)
        normalized.append(out)
    return normalized


def _pairwise_xfade(a: Path, b: Path, out_path: Path, transition_duration: float, transition_type: str = "fade"):
    dur_a = ffmpeg_utils.get_duration(a)
    offset = max(0.0, dur_a - transition_duration)
    cmd = [
        "ffmpeg", "-y", "-i", str(a), "-i", str(b),
        "-filter_complex",
        f"[0:v][1:v]xfade=transition={transition_type}:duration={transition_duration}:offset={offset:.3f}[v];"
        f"[0:a][1:a]acrossfade=d={transition_duration}[a]",
        "-map", "[v]", "-map", "[a]",
        "-c:v", "libx264", "-preset", "veryfast", "-crf", "20",
        "-c:a", "aac", "-b:a", "160k",
        str(out_path),
    ]
    run(cmd)


def merge_with_transitions(segments: list[Path], work_dir: Path, transition_duration: float) -> Path:
    if len(segments) == 1:
        return segments[0]
    current = segments[0]
    for i, seg in enumerate(segments[1:], start=1):
        merged = work_dir / f"merged_{i:02d}.mp4"
        try:
            _pairwise_xfade(current, seg, merged, transition_duration)
        except FFmpegError:
            merged = work_dir / f"merged_concat_{i:02d}.mp4"
            ffmpeg_utils.concat_segments([current, seg], merged, work_dir)
        current = merged
    return current


def color_grade_filter(profile: AgeProfile) -> str:
    intensity = profile.grade_intensity
    contrast = 1.0 + 0.25 * intensity
    saturation = 1.0 + 0.35 * intensity
    gamma = 1.0 - 0.08 * intensity
    vignette_strength = 0.15 + 0.15 * intensity
    return (
        f"eq=contrast={contrast:.3f}:saturation={saturation:.3f}:gamma={gamma:.3f},"
        f"vignette=PI/{(4 - 1.5 * intensity):.3f}"
    )


def pick_bundled_track(prompt_text: str, age_key: str) -> Path:
    text = prompt_text.lower()
    words = set(text.split())
    if words & UPBEAT_KEYWORDS:
        return MUSIC_DIR / "upbeat_pulse.mp3"
    if words & CALM_KEYWORDS:
        return MUSIC_DIR / "calm_pad.mp3"
    if age_key in ("kids", "teens"):
        return MUSIC_DIR / "upbeat_pulse.mp3"
    return MUSIC_DIR / "calm_pad.mp3"


def mix_music(video_path: Path, music_path: Path, out_path: Path, video_duration: float, music_gain_db: float = -20.0):
    cmd = [
        "ffmpeg", "-y",
        "-i", str(video_path),
        "-stream_loop", "-1", "-i", str(music_path),
        "-filter_complex",
        f"[1:a]volume={music_gain_db}dB,afade=t=in:d=1.5,"
        f"afade=t=out:st={max(0, video_duration - 2):.2f}:d=2,atrim=0:{video_duration:.2f}[music];"
        f"[0:a][music]amix=inputs=2:duration=first:weights=1 1[a]",
        "-map", "0:v", "-map", "[a]",
        "-c:v", "copy",
        "-c:a", "aac", "-b:a", "160k",
        "-t", f"{video_duration:.2f}",
        str(out_path),
    ]
    run(cmd)


def run_professional_edit(
    job_id: str,
    src_paths: list[Path],
    work_dir: Path,
    out_path: Path,
    age_key: str,
    music_path: Path | None,
    prompt_text: str,
    burn_captions: bool,
    progress_cb,
):
    profile = get_profile(age_key)

    progress_cb("Analyzing footage")
    if len(src_paths) == 1:
        duration = ffmpeg_utils.get_duration(src_paths[0])
        segments = _split_single_clip(src_paths[0], work_dir, duration)
    else:
        segments = _normalize_segments(src_paths, work_dir)

    transition_duration = max(0.3, min(1.0, 0.6 / profile.cut_pace_multiplier))

    progress_cb("Cutting and blending transitions")
    merged = merge_with_transitions(segments, work_dir, transition_duration)

    video_filters = color_grade_filter(profile)
    if burn_captions and ffmpeg_utils.has_audio(merged):
        progress_cb("Generating captions")
        cap_audio = work_dir / "prof_audio.wav"
        extract_audio(merged, cap_audio)
        cap_segments = transcribe(cap_audio)
        srt_path = work_dir / "prof_captions.srt"
        filter_words = PROFANITY_WORDS if profile.filter_profanity else None
        captions.write_srt(cap_segments, srt_path, filter_words=filter_words)
        video_filters = f"{video_filters},{captions.burn_in_filter(srt_path, profile)}"

    progress_cb("Applying cinematic color grade")
    graded = work_dir / "graded.mp4"
    run([
        "ffmpeg", "-y", "-i", str(merged),
        "-vf", video_filters,
        "-c:v", "libx264", "-preset", "veryfast", "-crf", "19",
        "-c:a", "copy",
        str(graded),
    ])

    progress_cb("Mixing background music")
    track = music_path if music_path else pick_bundled_track(prompt_text, age_key)
    final_duration = ffmpeg_utils.get_duration(graded)
    if track and track.exists() and ffmpeg_utils.has_audio(graded):
        mix_music(graded, track, out_path, final_duration)
    elif track and track.exists():
        run([
            "ffmpeg", "-y", "-i", str(graded), "-stream_loop", "-1", "-i", str(track),
            "-filter_complex", f"[1:a]afade=t=in:d=1.5,afade=t=out:st={max(0, final_duration-2):.2f}:d=2,atrim=0:{final_duration:.2f}[a]",
            "-map", "0:v", "-map", "[a]", "-c:v", "copy", "-c:a", "aac", "-b:a", "160k",
            "-t", f"{final_duration:.2f}", str(out_path),
        ])
    else:
        run(["ffmpeg", "-y", "-i", str(graded), "-c", "copy", str(out_path)])

    return {
        "segments_used": len(segments),
        "transition_duration": transition_duration,
        "output_duration": final_duration,
        "music_track": track.name if track else None,
    }
