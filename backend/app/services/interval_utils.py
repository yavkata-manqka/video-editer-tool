"""Interval arithmetic helpers shared by the editors."""


def merge_intervals(intervals: list[tuple[float, float]], gap_tolerance: float = 0.0) -> list[tuple[float, float]]:
    if not intervals:
        return []
    ivs = sorted(intervals)
    merged = [list(ivs[0])]
    for start, end in ivs[1:]:
        if start <= merged[-1][1] + gap_tolerance:
            merged[-1][1] = max(merged[-1][1], end)
        else:
            merged.append([start, end])
    return [(s, e) for s, e in merged]


def subtract_intervals(total_start: float, total_end: float, cuts: list[tuple[float, float]]) -> list[tuple[float, float]]:
    """Returns the intervals remaining in [total_start, total_end] after removing `cuts`."""
    cuts = merge_intervals(cuts)
    keep = []
    cursor = total_start
    for cs, ce in cuts:
        cs = max(cs, total_start)
        ce = min(ce, total_end)
        if cs >= ce:
            continue
        if cs > cursor:
            keep.append((cursor, cs))
        cursor = max(cursor, ce)
    if cursor < total_end:
        keep.append((cursor, total_end))
    return keep


def intersect_interval(a: tuple[float, float], intervals: list[tuple[float, float]]) -> list[tuple[float, float]]:
    """Portions of `intervals` that overlap with interval `a`."""
    a_start, a_end = a
    out = []
    for s, e in intervals:
        os_, oe = max(a_start, s), min(a_end, e)
        if os_ < oe:
            out.append((os_, oe))
    return out


def clamp_duration(intervals: list[tuple[float, float]], min_len: float) -> list[tuple[float, float]]:
    return [(s, e) for s, e in intervals if (e - s) >= min_len]
