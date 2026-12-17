"""Recognising meeting participants by voice: suggestions only, the user confirms.

At transcription a voice fingerprint (one speaker embedding, the same model the diarizer uses) is kept for every
"Peserta N" label in `<session>/voices.json`, so it survives the audio being deleted by retention. A person's voiceprint
is simply the fingerprints of the labels the user gave that name in other meetings; nothing else is stored about them.
For an open meeting, `suggest` proposes a name for unnamed labels when the voice clearly matches one person.

Rules, from the accuracy test on 230 voices in 60 meetings (docs/plans/2026-11-16-voice-suggestions.md):
- labels of one meeting that sound like the same person (the diarizer splits people) are grouped first, average
  linkage >= MERGE, and get one suggestion together;
- a suggestion needs a score >= THRESHOLD and a lead >= MARGIN over the best *other* person in the whole bank (the
  lead is measured before anyone is filtered out, so a voice that matches a person already named in this meeting is
  never handed the runner-up's name); with only one person in the bank there is no lead, so SOLO is required:
  wrong matches score as high as right ones, only the lead separates them;
- one person per meeting, only people on the calendar invite when the invite lists others, never a name the user
  already used in this meeting or turned down for this label, never someone the user asked to forget;
- too little speech (MIN_TALK, MIN_SEGMENTS) gives no fingerprint: short and quiet labels match everyone.

Everything stays on this Mac. Turning the feature off stops new fingerprints; `forget_all` deletes them.
"""

import json
import os
import re
from collections.abc import Callable
from datetime import datetime, timezone
from pathlib import Path

import numpy as np

from meetworker.segments import Segment

FILENAME = "voices.json"
FEEDBACK = "voice-feedback.json"
STATE = "voiceprints.json"          # <state>: names the user asked to forget
SCHEMA = 1
MERGE, THRESHOLD, MARGIN = 0.85, 0.78, 0.06
SOLO = 0.90                         # score needed when the bank holds a single person
MIN_TALK, MIN_SEGMENTS, MIN_SEG = 20.0, 3, 1.5
MAX_SEGS, MAX_PIECE = 25, 12.0
SELF = "Saya"

Embed = Callable[[np.ndarray, int], np.ndarray]


class VoiceEmbedder:
    """One L2-normalised embedding per piece of audio (sherpa-onnx speaker embedding extractor)."""

    def __init__(self, model: Path, num_threads: int = 4):
        import sherpa_onnx

        config = sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=str(model), num_threads=num_threads)
        if not config.validate():
            raise ValueError("invalid speaker embedding config (model path?)")
        self._extractor = sherpa_onnx.SpeakerEmbeddingExtractor(config)

    def __call__(self, samples: np.ndarray, sample_rate: int) -> np.ndarray:
        stream = self._extractor.create_stream()
        stream.accept_waveform(sample_rate, samples)
        stream.input_finished()
        return _unit(np.array(self._extractor.compute(stream), dtype=np.float32))


def _unit(v: np.ndarray) -> np.ndarray:
    return v / (np.linalg.norm(v) + 1e-9)


# MARK: fingerprints per meeting

def compute(samples: np.ndarray, sample_rate: int, segments: list[Segment], embed: Embed) -> dict:
    """{label: {vec, talk, segments}} for every diarized label with enough clear speech."""
    spans: dict[str, list[tuple[float, float]]] = {}
    for s in segments:
        if s.speaker.startswith("Peserta ") and s.end - s.start >= MIN_SEG:
            spans.setdefault(s.speaker, []).append((s.start, s.end))
    out = {}
    for label, items in spans.items():
        talk = sum(e - b for b, e in items)
        if talk < MIN_TALK:
            continue
        longest = sorted(items, key=lambda x: x[1] - x[0], reverse=True)[:MAX_SEGS]
        pieces = [samples[int(b * sample_rate):int(min(e, b + MAX_PIECE) * sample_rate)] for b, e in longest]
        vecs = [embed(p, sample_rate) for p in pieces if len(p) >= sample_rate]
        if len(vecs) < MIN_SEGMENTS:
            continue
        out[label] = {"vec": [round(float(x), 5) for x in _unit(np.mean(vecs, axis=0))],
                      "talk": round(talk, 1), "segments": len(vecs)}
    return out


def write_voices(session_dir: Path, labels: dict) -> None:
    _write(session_dir / FILENAME, {"schema": SCHEMA, "labels": labels,
                                    "made_at": datetime.now(timezone.utc).isoformat(timespec="seconds")})


def load_voices(session_dir: Path) -> dict[str, np.ndarray]:
    data = _read(session_dir / FILENAME) or {}
    return {label: _unit(np.array(v["vec"], dtype=np.float32)) for label, v in (data.get("labels") or {}).items()
            if isinstance(v, dict) and v.get("vec")}


def _read(path: Path) -> dict | None:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def _write(path: Path, data: dict) -> None:
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, path)


# MARK: grouping and matching

def groups(voices: dict[str, np.ndarray]) -> list[list[str]]:
    """Labels of one meeting that sound like one person (average linkage >= MERGE), in label order."""
    clusters = [[label] for label in sorted(voices)]

    def link(a: list[str], b: list[str]) -> float:
        return float(np.mean([voices[x] @ voices[y] for x in a for y in b]))

    while len(clusters) > 1:
        best, pair = -1.0, None
        for i in range(len(clusters)):
            for j in range(i + 1, len(clusters)):
                score = link(clusters[i], clusters[j])
                if score > best:
                    best, pair = score, (i, j)
        if best < MERGE or pair is None:
            break
        i, j = pair
        clusters[i] = sorted(clusters[i] + clusters.pop(j))
    return clusters


def _key(name: str) -> str:
    return re.sub(r"\s+", " ", name).strip().casefold()


def load_forgotten(state_dir: Path) -> set[str]:
    return {_key(n) for n in (_read(state_dir / STATE) or {}).get("forgotten", [])}


def _named_labels(session_dir: Path) -> dict[str, str]:
    """label -> name the user gave (annotations.json), "Saya" left out."""
    speakers = (_read(session_dir / "annotations.json") or {}).get("speakers") or {}
    return {label: name.strip() for label, name in speakers.items()
            if isinstance(name, str) and name.strip() and _key(name) != _key(SELF) and label != SELF}


def bank(sessions: list[Path], forgotten: set[str] | None = None, skip: Path | None = None) -> dict[str, dict]:
    """People with a voiceprint: {key: {name, vecs: [(vec, session id)], meetings}} built from every meeting where the
    user named a label that has a fingerprint. The latest spelling of a name is shown."""
    people: dict[str, dict] = {}
    for session_dir in sorted(sessions):
        if skip is not None and session_dir == skip:
            continue
        named = _named_labels(session_dir)
        if not named:
            continue
        voices = load_voices(session_dir)
        for label, name in named.items():
            key = _key(name)
            if label not in voices or key in (forgotten or set()):
                continue
            entry = people.setdefault(key, {"name": name, "vecs": [], "meetings": set()})
            entry["name"] = name
            entry["vecs"].append((voices[label], session_dir.name))
            entry["meetings"].add(session_dir.name)
    return people


def _invited(name: str, attendees: list[str]) -> bool:
    """Loose: a word of the name appears in the invite list (3+ letters, or the whole name when it is shorter, e.g.
    "Ed" or "Bo Li")."""
    joined = " ".join(attendees).casefold()
    invitee_words = set(re.findall(r"[^\W\d_]+", joined))
    words = set(re.findall(r"[^\W\d_]{3,}", name.casefold()))
    if not words:
        return all(w in invitee_words for w in re.findall(r"[^\W\d_]+", name.casefold())) and bool(name.strip())
    return bool(words & {w for w in invitee_words if len(w) >= 3})


def suggest(session_dir: Path, sessions: list[Path], forgotten: set[str] | None = None) -> dict:
    """{"suggestions": [{labels, name, score, lead}]} for the unnamed voices of one meeting."""
    voices = load_voices(session_dir)
    if not voices:
        return {"suggestions": []}
    named = _named_labels(session_dir)
    used = {_key(n) for n in named.values()}
    rejected = {(r.get("label"), _key(r.get("name", ""))) for r in (_read(session_dir / FEEDBACK) or {}).get("rejected", [])}
    transcript = _read(session_dir / "transcript.json") or {}
    attendees = [a for a in transcript.get("attendees") or [] if isinstance(a, str)]
    people = bank(sessions, forgotten, skip=session_dir)
    if not people:
        return {"suggestions": []}
    keys = list(people)
    candidates = []
    for group in groups(voices):
        if any(label in named for label in group):
            continue
        centroid = _unit(np.mean([voices[label] for label in group], axis=0))
        # Rank everyone first: the best match must stand out from every other person, eligible or not.
        ranked = sorted(((key, max(float(centroid @ v) for v, _ in people[key]["vecs"])) for key in keys),
                        key=lambda kv: kv[1], reverse=True)
        top_key, top = ranked[0]
        if len(ranked) > 1:
            lead, enough = top - ranked[1][1], top >= THRESHOLD and top - ranked[1][1] >= MARGIN
        else:
            lead, enough = top - THRESHOLD, top >= SOLO
        if not enough:
            continue
        # Then only drop it, never promote the runner-up: used here, turned down for this voice, or not invited.
        if top_key in used or any((label, top_key) in rejected for label in group):
            continue
        if len(attendees) >= 2 and not _invited(people[top_key]["name"], attendees):
            continue
        candidates.append((top, top_key, group, lead))
    out, taken = [], set()
    for top, key, group, lead in sorted(candidates, key=lambda c: c[0], reverse=True):
        if key in taken:     # one person per meeting: the best-matching group keeps the name
            continue
        taken.add(key)
        out.append({"labels": group, "name": people[key]["name"], "score": round(top, 3), "lead": round(lead, 3)})
    return {"suggestions": sorted(out, key=lambda s: s["labels"][0])}


def reject(session_dir: Path, label: str, name: str) -> None:
    """"Bukan dia": never suggest this name for this label again."""
    data = _read(session_dir / FEEDBACK) or {"schema": SCHEMA, "rejected": []}
    entry = {"label": label, "name": name}
    if entry not in data["rejected"]:
        data["rejected"].append(entry)
    _write(session_dir / FEEDBACK, data)


# MARK: the people list and forgetting (Settings)

def people_list(sessions: list[Path], state_dir: Path) -> dict:
    forgotten = load_forgotten(state_dir)
    people = bank(sessions, None)
    rows = [{"name": p["name"], "meetings": len(p["meetings"]), "forgotten": key in forgotten}
            for key, p in sorted(people.items(), key=lambda kv: kv[1]["name"].casefold())]
    with_voices = sum(1 for s in sessions if (s / FILENAME).exists())
    return {"people": rows, "meetings_with_voices": with_voices}


def set_forgotten(state_dir: Path, name: str, forget: bool) -> None:
    data = _read(state_dir / STATE) or {"schema": SCHEMA, "forgotten": []}
    names = [n for n in data.get("forgotten", []) if _key(n) != _key(name)]
    if forget:
        names.append(name)
    data["forgotten"] = names
    state_dir.mkdir(parents=True, exist_ok=True)
    _write(state_dir / STATE, data)


def forget_all(sessions: list[Path]) -> int:
    """Delete every fingerprint and every "bukan dia" note. Names in transcripts stay."""
    removed = 0
    for session_dir in sessions:
        for name in (FILENAME, FEEDBACK, FILENAME + ".tmp", FEEDBACK + ".tmp"):
            path = session_dir / name
            if path.exists():
                path.unlink()
                removed += name == FILENAME
    return removed
