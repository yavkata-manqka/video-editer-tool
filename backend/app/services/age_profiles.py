"""Age-category profiles that tune pacing, filtering, and tone across all modes."""
from dataclasses import dataclass


@dataclass(frozen=True)
class AgeProfile:
    key: str
    label: str
    # Interviews: max gap (seconds) kept between spoken words before it's trimmed as dead air.
    max_pause_seconds: float
    # Interviews: minimum length of a "moment" clip in seconds.
    min_clip_seconds: float
    # Interviews: maximum length of a "moment" clip in seconds.
    max_clip_seconds: float
    # Professional: cut frequency multiplier (lower = faster cuts).
    cut_pace_multiplier: float
    # Whether to filter profane/flagged words out of captions and block them from clip selection.
    filter_profanity: bool
    # Color grade intensity 0-1 (professional mode).
    grade_intensity: float
    # Caption style hint.
    caption_style: str


AGE_PROFILES = {
    "kids": AgeProfile(
        key="kids",
        label="Kids",
        max_pause_seconds=0.35,
        min_clip_seconds=3.0,
        max_clip_seconds=12.0,
        cut_pace_multiplier=1.25,
        filter_profanity=True,
        grade_intensity=0.35,
        caption_style="bold_bright",
    ),
    "teens": AgeProfile(
        key="teens",
        label="Teens",
        max_pause_seconds=0.45,
        min_clip_seconds=4.0,
        max_clip_seconds=20.0,
        cut_pace_multiplier=0.85,
        filter_profanity=True,
        grade_intensity=0.55,
        caption_style="bold_bright",
    ),
    "young_adult": AgeProfile(
        key="young_adult",
        label="Young Adult",
        max_pause_seconds=0.6,
        min_clip_seconds=5.0,
        max_clip_seconds=35.0,
        cut_pace_multiplier=0.7,
        filter_profanity=False,
        grade_intensity=0.75,
        caption_style="modern",
    ),
    "adult": AgeProfile(
        key="adult",
        label="Adult",
        max_pause_seconds=0.8,
        min_clip_seconds=6.0,
        max_clip_seconds=45.0,
        cut_pace_multiplier=1.0,
        filter_profanity=False,
        grade_intensity=0.85,
        caption_style="clean",
    ),
    "all_ages": AgeProfile(
        key="all_ages",
        label="All Ages",
        max_pause_seconds=0.5,
        min_clip_seconds=4.0,
        max_clip_seconds=25.0,
        cut_pace_multiplier=1.0,
        filter_profanity=True,
        grade_intensity=0.6,
        caption_style="clean",
    ),
}

DEFAULT_AGE_KEY = "all_ages"

# Small built-in filler/profanity list. Not exhaustive, just a practical baseline.
FILLER_WORDS = {"um", "uh", "erm", "hmm", "like", "you know", "sort of", "kind of", "basically", "actually"}

PROFANITY_WORDS = {
    "fuck", "shit", "bitch", "asshole", "damn", "bastard", "crap", "dick", "piss",
}


def get_profile(age_key: str) -> AgeProfile:
    return AGE_PROFILES.get(age_key, AGE_PROFILES[DEFAULT_AGE_KEY])
