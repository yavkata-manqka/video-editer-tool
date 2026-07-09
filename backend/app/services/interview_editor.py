"""Mode 1: Interviews -> short, engaging social clips.

Heuristic pipeline (no paid APIs):
 1. Transcribe with local Whisper to get word-level timestamps.
 2. Build "keep" intervals by removing long pauses (dead air) and filler words.
 3. Score each Whisper sentence as an engaging-moment candidate (question/exclamation
    marks, speech pace, and how well its length matches the age profile's ideal clip
    length), then greedily pick the best non-overlapping candidates up to a target
    total output duration, keeping selection in chronological order.
 4. Cut + concatenate the kept audio/video for those moments (dead air/fillers
    stripped out within each moment too).
 5. Crop/scale to the requested aspect ratio and optionally burn in captions
    (re-transcribed on the final short clip for simplicity and accuracy).
"""
import re
from pathlib import Path

from app.services.age_profiles import FILLER_WORDS, PROFANITY_WORDS, AgeProfile
from app.services import captions, ffmpeg_utils
from app.services.ffmpeg_utils import extract_audio
from app.services.interval_utils import intersect_interval, subtract_intervals
from app.services.transcribe import Segment, transcribe

WORD_RE = re.compile(r"[a-zA-Z']+")


def _clean_word(w: str) -> str:
    m = WORD_RE.findall(w.lower())
    return m[0] if m else ""


def _build_cut_intervals(words, duration: float, profile: AgeProfile, buffer: float = 0.08) -> list[tuple[float, float]]:
    cuts = []
    if words:
        if words[0].start > profile.max_pause_seconds:
            cuts.append((0.0, max(0.0, words[0].start - buffer)))
        for a, b in zip(words, words[1:]):
            gap = b.start - a.end
            if gap > profile.max_pause_seconds:
                cuts.append((a.end + buffer, max(a.end + buffer, b.start - buffer)))
        if duration - words[-1].end > profile.max_pause_seconds:
            cuts.append((words[-1].end + buffer, duration))
    for w in words:
        cw = _clean_word(w.word)
        if cw in FILLER_WORDS:
            cuts.append((max(0, w.start - 0.03), w.end + 0.03))
    return cuts


def _contains_profanity(text: str) -> bool:
    words = {_clean_word(w) for w in text.split()}
    return bool(words & PROFANITY_WORDS)


def _score_segment(seg: Segment, keep_intervals, profile: AgeProfile) -> float | None:
    overlap = intersect_interval((seg.start, seg.end), keep_intervals)
    kept_duration = sum(e - s for s, e in overlap)
    raw_duration = seg.end - seg.start
    if raw_duration <= 0 or kept_duration / raw_duration < 0.3:
        return None
    if kept_duration < 0.6:
        return None
    if profile.filter_profanity and _contains_profanity(seg.text):
        return None

    score = 0.0
    if "?" in seg.text:
        score += 2.0
    if "!" in seg.text:
        score += 1.5
    word_count = len(seg.words) or len(seg.text.split())
    speech_rate = word_count / max(raw_duration, 0.1)
    score += min(speech_rate / 3.0, 1.5)

    target_mid = (profile.min_clip_seconds + profile.max_clip_seconds) / 2
    length_fit = max(0.0, 1 - abs(kept_duration - target_mid) / target_mid)
    score += length_fit

    return score


def select_moments(segments: list[Segment], keep_intervals, profile: AgeProfile, source_duration: float) -> list[tuple[float, float]]:
    candidates = []
    for seg in segments:
        score = _score_segment(seg, keep_intervals, profile)
        if score is not None:
            candidates.append((score, seg.start, seg.end))

    total_budget = min(max(source_duration * 0.6, 15.0), 90.0)
    if source_duration <= total_budget:
        selected = [(s, e) for _, s, e in candidates]
    else:
        candidates.sort(key=lambda c: c[0], reverse=True)
        selected = []
        used = 0.0
        for _score, s, e in candidates:
            length = min(e - s, profile.max_clip_seconds)
            if used + length > total_budget and selected:
                continue
            selected.append((s, e))
            used += length
            if used >= total_budget:
                break

    selected.sort(key=lambda x: x[0])
    return selected


def build_moment_pieces(moments: list[tuple[float, float]], keep_intervals, profile: AgeProfile) -> list[tuple[float, float]]:
    """Intersect each selected moment with keep_intervals and cap length to max_clip_seconds."""
    pieces = []
    for m_start, m_end in moments:
        overlap = intersect_interval((m_start, m_end), keep_intervals)
        overlap.sort()
        used = 0.0
        for s, e in overlap:
            if used >= profile.max_clip_seconds:
                break
            remaining = profile.max_clip_seconds - used
            e_capped = min(e, s + remaining)
            if e_capped - s >= 0.15:
                pieces.append((s, e_capped))
                used += e_capped - s
    return pieces


def run_interview_edit(
    job_id: str,
    src_path: Path,
    work_dir: Path,
    out_path: Path,
    age_key: str,
    aspect: str,
    burn_captions: bool,
    prompt_text: str,
    progress_cb,
):
    from app.services.age_profiles import get_profile

    profile = get_profile(age_key)

    progress_cb("Extracting audio")
    audio_path = work_dir / "audio.wav"
    extract_audio(src_path, audio_path)

    progress_cb("Transcribing speech (this can take a minute)")
    segments = transcribe(audio_path)
    all_words = [w for seg in segments for w in seg.words]
    duration = ffmpeg_utils.get_duration(src_path)

    progress_cb("Detecting dead air and filler words")
    cuts = _build_cut_intervals(all_words, duration, profile)
    keep_intervals = subtract_intervals(0.0, duration, cuts)

    progress_cb("Selecting the most engaging moments")
    moments = select_moments(segments, keep_intervals, profile, duration)
    if not moments:
        moments = [(0.0, duration)]
    pieces = build_moment_pieces(moments, keep_intervals, profile)
    if not pieces:
        pieces = [(0.0, min(duration, profile.max_clip_seconds))]

    progress_cb("Cutting selected clips")
    piece_files = []
    for i, (s, e) in enumerate(pieces):
        piece_out = work_dir / f"piece_{i:03d}.mp4"
        ffmpeg_utils.trim(src_path, piece_out, s, e, reencode=True)
        piece_files.append(piece_out)

    concat_out = work_dir / "concatenated.mp4"
    if len(piece_files) == 1:
        concat_out = piece_files[0]
    else:
        progress_cb("Assembling highlight reel")
        ffmpeg_utils.concat_segments(piece_files, concat_out, work_dir)

    final_video_filters = ""
    if burn_captions:
        progress_cb("Generating captions for the final cut")
        cap_audio = work_dir / "final_audio.wav"
        extract_audio(concat_out, cap_audio)
        final_segments = transcribe(cap_audio)
        srt_path = work_dir / "captions.srt"
        filter_words = PROFANITY_WORDS if profile.filter_profanity else None
        captions.write_srt(final_segments, srt_path, filter_words=filter_words)
        final_video_filters = captions.burn_in_filter(srt_path, profile)

    progress_cb("Rendering final export")
    ffmpeg_utils.scale_and_crop_to_aspect(concat_out, out_path, aspect, video_filters=final_video_filters)

    return {
        "moments_selected": len(pieces),
        "output_duration": sum(e - s for s, e in pieces),
        "source_duration": duration,
    }
