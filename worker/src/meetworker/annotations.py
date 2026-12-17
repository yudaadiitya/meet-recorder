"""User corrections made in the MeetRecorder window: `<session>/annotations.json`.

The UI writes speaker names and per-line edits; the worker applies them when rendering and, after a
reprocess, re-anchors them onto the new segments so corrections survive. Nothing is silently dropped:
an edit that no longer matches any segment is kept with `orphaned: true`.
"""

import difflib
import json
import os
from dataclasses import asdict, dataclass, field
from pathlib import Path

from meetworker.segments import Segment

FILENAME = "annotations.json"


@dataclass(frozen=True)
class Anchor:
    start: float
    end: float
    text: str


@dataclass(frozen=True)
class Edit:
    segment_id: int
    anchor: Anchor
    text: str
    speaker: str | None = None
    orphaned: bool = False


@dataclass(frozen=True)
class Annotations:
    speakers: dict[str, str] = field(default_factory=dict)
    edits: list[Edit] = field(default_factory=list)
    # Lines marked "off the record": never sent to the summary engine. Anchored by time, so they survive reprocess.
    off_record: list[Anchor] = field(default_factory=list)


def is_off_record(segment: Segment, off_record: list[Anchor]) -> bool:
    """Shared with the window (Annotations.swift): the marked span covers most of the line, or most of the mark
    falls on this line."""
    for mark in off_record:
        shared = min(segment.end, mark.end) - max(segment.start, mark.start)
        if shared > 0 and shared >= 0.5 * max(min(segment.end - segment.start, mark.end - mark.start), 1e-6):
            return True
    return False


def load_annotations(session_dir: Path) -> Annotations:
    path = session_dir / FILENAME
    if not path.exists():
        return Annotations()
    raw = json.loads(path.read_text(encoding="utf-8"))
    edits = [Edit(e["segment_id"], Anchor(**e["anchor"]), e["text"], e.get("speaker"), e.get("orphaned", False))
             for e in raw.get("edits", [])]
    off = [Anchor(**a) for a in raw.get("off_record", [])]
    return Annotations(dict(raw.get("speakers", {})), edits, off)


def save_annotations(session_dir: Path, annotations: Annotations) -> None:
    data = {"schema": 1, "speakers": annotations.speakers, "edits": [asdict(e) for e in annotations.edits],
            "off_record": [asdict(a) for a in annotations.off_record]}
    path = session_dir / FILENAME
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, path)


def apply(segments: list[Segment], annotations: Annotations) -> list[Segment]:
    """Edits first (by segment id), then speaker names."""
    edits = {e.segment_id: e for e in annotations.edits if not e.orphaned}
    out = []
    for i, seg in enumerate(segments):
        edit = edits.get(i)
        text = edit.text if edit else seg.text
        label = edit.speaker if edit and edit.speaker else seg.speaker
        out.append(Segment(seg.start, seg.end, text, annotations.speakers.get(label, label)))
    return out


def _similarity(a: str, b: str) -> float:
    return difflib.SequenceMatcher(None, a.lower(), b.lower()).ratio()


def reanchor(annotations: Annotations, segments: list[Segment], min_similarity: float = 0.6) -> Annotations:
    edits = []
    for edit in annotations.edits:
        span = max(edit.anchor.end - edit.anchor.start, 1e-6)
        best, best_score = None, 0.0
        for i, seg in enumerate(segments):
            overlap = min(seg.end, edit.anchor.end) - max(seg.start, edit.anchor.start)
            if overlap <= 0:
                continue
            similarity = _similarity(seg.text, edit.anchor.text)
            score = min(overlap / span, 1.0) * similarity
            if similarity >= min_similarity and score > best_score:
                best, best_score = i, score
        if best is None:
            edits.append(Edit(edit.segment_id, edit.anchor, edit.text, edit.speaker, orphaned=True))
        else:
            seg = segments[best]
            edits.append(Edit(best, Anchor(seg.start, seg.end, seg.text), edit.text, edit.speaker, orphaned=False))
    return Annotations(dict(annotations.speakers), edits, list(annotations.off_record))


def remap_speakers(old: list[Segment], new: list[Segment], speakers: dict[str, str]) -> dict[str, str]:
    """Diarization labels can be renumbered on reprocess; move each name to the new label it overlaps most."""
    best: dict[str, tuple[float, str]] = {}  # new label -> (overlap seconds, name)
    for old_label, name in speakers.items():
        overlaps: dict[str, float] = {}
        for o in (s for s in old if s.speaker == old_label):
            for n in new:
                shared = min(o.end, n.end) - max(o.start, n.start)
                if shared > 0:
                    overlaps[n.speaker] = overlaps.get(n.speaker, 0.0) + shared
        if not overlaps:
            continue
        label, seconds = max(overlaps.items(), key=lambda kv: kv[1])
        if seconds > best.get(label, (0.0, ""))[0]:
            best[label] = (seconds, name)
    return {label: name for label, (_, name) in sorted(best.items())}
