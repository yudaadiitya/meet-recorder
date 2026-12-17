"""Laptop speakers leak participants' voices into the mic track. The system track is the clean
reference: a mic segment whose words mostly appear in system-track speech at the same moment is echo."""

import re

from meetworker.segments import Segment

_WORD = re.compile(r"\w+", re.UNICODE)


def _words(text: str) -> list[str]:
    return [w.lower() for w in _WORD.findall(text)]


def containment(text: str, reference: str) -> float:
    """Share of `text`'s words that also occur in `reference`."""
    words = _words(text)
    if not words:
        return 0.0
    ref = set(_words(reference))
    return sum(1 for w in words if w in ref) / len(words)


def _words_between(seg: Segment, start: float, end: float) -> list[str]:
    """Words of `seg` spoken within [start, end], assuming an even speaking rate inside the segment."""
    words = seg.text.split()
    duration = max(seg.end - seg.start, 1e-6)
    a = max(0, int((max(start, seg.start) - seg.start) / duration * len(words)))
    b = min(len(words), int(-(-(min(end, seg.end) - seg.start) / duration * len(words) // 1)))
    return words[a:b]


def drop_echo(mic: list[Segment], system: list[Segment], window: float = 2.0,
              threshold: float = 0.6) -> list[Segment]:
    kept = []
    for seg in mic:
        lo, hi = seg.start - window, seg.end + window
        nearby = " ".join(w for s in system if s.start <= hi and s.end >= lo for w in _words_between(s, lo, hi))
        if nearby and containment(seg.text, nearby) >= threshold:
            continue
        kept.append(seg)
    return kept
