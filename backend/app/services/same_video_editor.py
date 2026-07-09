"""Mode 3 (experimental): Same Videos -> match a reference edit's cut pacing/style.

Scope, deliberately kept simple per the initial build target:
 - Detects the reference video's cut points (scene-change detection) and
   derives its rhythm: how long each shot stays on screen before cutting.
 - Classifies the reference's transition style as roughly "hard cuts" or
   "crossfades" by comparing scene-detection at a strict vs. a loose
   threshold around each cut (a hard cut spikes at one frame; a crossfade
   shows elevated scene-change scores across several frames).
 - Re-cuts the user's raw footage into segments following the same shot-length
   rhythm (looping the pattern if the raw footage is longer than the
   reference), and joins them with the same transition style.
 - Deliberately does NOT attempt color-grade matching or music-timing
   matching yet — those are explicitly out of scope for this first version.

This is a heuristic, not a learned model, and its output quality depends a
lot on how clean the reference video's cuts are. It is surfaced to the user
as "experimental" in the UI for that reason.
"""
import statistics
from pathlib import Path

from app.services import captions, ffmpeg_utils
from app.services.age_profiles import PROFANITY_WORDS, get_profile
from app.services.ffmpeg_utils import concat_segments, extract_audio, get_duration, trim
from app.services.professional_editor import merge_with_transitions
from app.services.transcribe import transcribe

HARD_THRESHOLD = 0.4
SOFT_THRESHOLD = 0.12
MIN_SEGMENT_SECONDS = 0.4
MAX_PATTERN_SEGMENTS = 40
MAX_OUTPUT_SEGMENTS = 60


def analyze_reference(path: Path) -> dict:
    duration = get_duration(path)
    hard_cuts = sorted(set(round(c, 2) for c in ffmpeg_utils.detect_scene_cuts(path, threshold=HARD_THRESHOLD)
                            if 0.25 < c < duration - 0.25))
    soft_cuts = sorted(set(round(c, 2) for c in ffmpeg_utils.detect_scene_cuts(path, threshold=SOFT_THRESHOLD)))

    bounds = [0.0] + hard_cuts + [duration]
    segment_durations = [
        round(bounds[i + 1] - bounds[i], 3)
        for i in range(len(bounds) - 1)
        if bounds[i + 1] - bounds[i] > MIN_SEGMENT_SECONDS
    ][:MAX_PATTERN_SEGMENTS]

    near_counts, fade_spans = [], []
    for c in hard_cuts:
        nearby = [s for s in soft_cuts if abs(s - c) <= 0.4]
        near_counts.append(len(nearby))
        if len(nearby) >= 2:
            fade_spans.append(max(nearby) - min(nearby))

    avg_near = statistics.mean(near_counts) if near_counts else 1.0
    style = "crossfade" if avg_near >= 1.8 else "hard_cut"
    transition_duration = max(0.15, min(1.0, statistics.mean(fade_spans))) if fade_spans else 0.3

    confidence = "low"
    if len(hard_cuts) >= 3:
        confidence = "medium"
    if len(hard_cuts) >= 6 and (statistics.pstdev(segment_durations) if len(segment_durations) > 1 else 0) < statistics.mean(segment_durations):
        confidence = "high"

    return {
        "reference_duration": duration,
        "cut_count": len(hard_cuts),
        "segment_durations": segment_durations,
        "style": style,
        "transition_duration": transition_duration,
        "confidence": confidence,
    }


def build_matched_windows(raw_total_duration: float, pattern_durations: list[float]) -> list[tuple[float, float]]:
    pattern = pattern_durations or [min(4.0, raw_total_duration)]
    windows = []
    cursor = 0.0
    i = 0
    while cursor < raw_total_duration - MIN_SEGMENT_SECONDS and len(windows) < MAX_OUTPUT_SEGMENTS:
        d = pattern[i % len(pattern)]
        end = min(cursor + d, raw_total_duration)
        if end - cursor >= MIN_SEGMENT_SECONDS:
            windows.append((cursor, end))
        cursor = end
        i += 1
    return windows or [(0.0, raw_total_duration)]


def run_same_video_edit(
    job_id: str,
    reference_path: Path,
    raw_paths: list[Path],
    work_dir: Path,
    out_path: Path,
    age_key: str,
    burn_captions: bool,
    progress_cb,
):
    progress_cb("Analyzing reference video's cut pacing")
    analysis = analyze_reference(reference_path)

    progress_cb("Preparing your raw footage")
    if len(raw_paths) == 1:
        raw_source = raw_paths[0]
    else:
        raw_source = work_dir / "raw_concat.mp4"
        concat_segments(raw_paths, raw_source, work_dir)
    raw_duration = get_duration(raw_source)

    progress_cb("Matching cut rhythm to your footage")
    windows = build_matched_windows(raw_duration, analysis["segment_durations"])

    progress_cb("Cutting segments")
    piece_paths = []
    for i, (s, e) in enumerate(windows):
        p = work_dir / f"matched_{i:03d}.mp4"
        trim(raw_source, p, s, e, reencode=True)
        piece_paths.append(p)

    progress_cb(f"Assembling with {analysis['style'].replace('_', ' ')} transitions")
    if analysis["style"] == "crossfade" and len(piece_paths) > 1:
        merged = merge_with_transitions(piece_paths, work_dir, analysis["transition_duration"])
    elif len(piece_paths) > 1:
        merged = work_dir / "matched_concat.mp4"
        concat_segments(piece_paths, merged, work_dir)
    else:
        merged = piece_paths[0]

    if burn_captions and ffmpeg_utils.has_audio(merged):
        progress_cb("Generating captions")
        profile = get_profile(age_key)
        cap_audio = work_dir / "sv_audio.wav"
        extract_audio(merged, cap_audio)
        cap_segments = transcribe(cap_audio)
        srt_path = work_dir / "sv_captions.srt"
        filter_words = PROFANITY_WORDS if profile.filter_profanity else None
        captions.write_srt(cap_segments, srt_path, filter_words=filter_words)
        video_filters = captions.burn_in_filter(srt_path, profile)
        progress_cb("Rendering final export")
        ffmpeg_utils.run([
            "ffmpeg", "-y", "-i", str(merged),
            "-vf", video_filters,
            "-c:v", "libx264", "-preset", "veryfast", "-crf", "20",
            "-c:a", "copy",
            str(out_path),
        ])
    else:
        progress_cb("Rendering final export")
        ffmpeg_utils.run(["ffmpeg", "-y", "-i", str(merged), "-c", "copy", str(out_path)])

    return {
        "reference_cut_count": analysis["cut_count"],
        "reference_style": analysis["style"],
        "reference_confidence": analysis["confidence"],
        "segments_applied": len(windows),
        "output_duration": get_duration(out_path),
    }
