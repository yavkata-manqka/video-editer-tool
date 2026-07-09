"""Speech-to-text via faster-whisper (local, no API key required)."""
import threading
from dataclasses import dataclass
from pathlib import Path

from app.config import WHISPER_COMPUTE_TYPE, WHISPER_DEVICE, WHISPER_MODEL_SIZE

_model = None
_model_lock = threading.Lock()


def get_model():
    global _model
    if _model is None:
        with _model_lock:
            if _model is None:
                from faster_whisper import WhisperModel
                _model = WhisperModel(
                    WHISPER_MODEL_SIZE, device=WHISPER_DEVICE, compute_type=WHISPER_COMPUTE_TYPE
                )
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
    words: list[Word]


def transcribe(audio_path: Path) -> list[Segment]:
    model = get_model()
    segments, _info = model.transcribe(
        str(audio_path), word_timestamps=True, vad_filter=True,
        vad_parameters={"min_silence_duration_ms": 300},
        beam_size=1, best_of=1,
    )
    result = []
    for seg in segments:
        words = [Word(w.word.strip(), w.start, w.end) for w in (seg.words or [])]
        result.append(Segment(text=seg.text.strip(), start=seg.start, end=seg.end, words=words))
    return result


def segments_to_srt(segments: list[Segment], filter_words: set[str] | None = None) -> str:
    def fmt_time(t: float) -> str:
        h = int(t // 3600)
        m = int((t % 3600) // 60)
        s = int(t % 60)
        ms = int((t - int(t)) * 1000)
        return f"{h:02d}:{m:02d}:{s:02d},{ms:03d}"

    lines = []
    for i, seg in enumerate(segments, start=1):
        text = seg.text
        if filter_words:
            for w in filter_words:
                text = _censor(text, w)
        lines.append(str(i))
        lines.append(f"{fmt_time(seg.start)} --> {fmt_time(seg.end)}")
        lines.append(text)
        lines.append("")
    return "\n".join(lines)


def _censor(text: str, word: str) -> str:
    import re
    pattern = re.compile(rf"\b{re.escape(word)}\w*\b", re.IGNORECASE)
    return pattern.sub(lambda m: m.group(0)[0] + "*" * (len(m.group(0)) - 1), text)
