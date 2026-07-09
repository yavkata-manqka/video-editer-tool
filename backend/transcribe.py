"""Local speech-to-text transcription using faster-whisper (no API key required)."""
from dataclasses import dataclass, field
from pathlib import Path
from typing import Optional

_model = None
_model_size = None

# "small" is a good CPU speed/accuracy tradeoff. Override via settings.
DEFAULT_WHISPER_MODEL = "small"


def _get_model(model_size: str = DEFAULT_WHISPER_MODEL):
    global _model, _model_size
    if _model is None or _model_size != model_size:
        from faster_whisper import WhisperModel
        _model = WhisperModel(model_size, device="cpu", compute_type="int8")
        _model_size = model_size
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
    words: list[Word] = field(default_factory=list)


@dataclass
class Transcript:
    language: str
    duration: float
    segments: list[Segment]

    @property
    def full_text(self) -> str:
        return " ".join(s.text.strip() for s in self.segments)

    def to_json(self) -> dict:
        return {
            "language": self.language,
            "duration": self.duration,
            "segments": [
                {
                    "text": s.text,
                    "start": s.start,
                    "end": s.end,
                    "words": [{"word": w.word, "start": w.start, "end": w.end} for w in s.words],
                }
                for s in self.segments
            ],
        }


def transcribe_video(path: Path, model_size: str = DEFAULT_WHISPER_MODEL, video_duration: Optional[float] = None) -> Transcript:
    model = _get_model(model_size)
    segments_iter, info = model.transcribe(str(path), word_timestamps=True, vad_filter=True)

    segments: list[Segment] = []
    for seg in segments_iter:
        words = [Word(word=w.word.strip(), start=w.start, end=w.end) for w in (seg.words or [])]
        segments.append(Segment(text=seg.text.strip(), start=seg.start, end=seg.end, words=words))

    return Transcript(
        language=info.language,
        duration=video_duration or (segments[-1].end if segments else 0.0),
        segments=segments,
    )
