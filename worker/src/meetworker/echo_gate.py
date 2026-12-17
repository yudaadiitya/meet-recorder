"""Acoustic echo gate for speaker (not headphone) meetings.

The system track is the clean reference of what the speakers played. In the mic track, that audio
reappears as echo at a roughly constant level offset. Whole mic *utterances* (runs of mic activity)
are kept when the participants were mostly silent at the time, or when a fair share of the utterance
is clearly louder than the predicted echo. Everything else is silenced before Whisper hears it.
Keeping whole utterances matters: frame-by-frame gating chopped a quiet USB mic's syllables apart.
"""

import wave
from pathlib import Path

import numpy as np

FRAME_SECONDS = 0.1


def read_wav(path: Path) -> tuple[np.ndarray, int]:
    with wave.open(str(path)) as w:
        if w.getsampwidth() != 2 or w.getnchannels() != 1:
            raise ValueError(f"{path}: expected 16-bit mono WAV")
        data = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16)
        return data.astype(np.float32) / 32768, w.getframerate()


def write_wav(path: Path, samples: np.ndarray, sample_rate: int) -> None:
    pcm = (np.clip(samples, -1, 1) * 32767).astype(np.int16)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(sample_rate)
        w.writeframes(pcm.tobytes())


def envelope_db(samples: np.ndarray, sample_rate: int, frame: float = FRAME_SECONDS) -> np.ndarray:
    n = int(sample_rate * frame)
    usable = len(samples) // n * n
    frames = samples[:usable].reshape(-1, n)
    return 20 * np.log10(np.sqrt((frames ** 2).mean(axis=1)) + 1e-9)


def own_voice_mask(mic_db: np.ndarray, sys_db: np.ndarray, margin_db: float = 8.0,
                   active_db: float = -40.0) -> np.ndarray:
    k = min(len(mic_db), len(sys_db))
    mic_db, sys_db = mic_db[:k], sys_db[:k]
    floor = np.percentile(mic_db, 20)
    active = sys_db > active_db
    # Echo level relative to the system track, estimated from this meeting itself.
    echo_gain = np.median(mic_db[active] - sys_db[active]) if active.sum() >= 10 else -np.inf
    predicted_echo = np.where(active, sys_db + echo_gain, -np.inf)
    return (mic_db > floor + margin_db) & (mic_db > predicted_echo + margin_db)


def dilate(mask: np.ndarray, frames: int) -> np.ndarray:
    if frames <= 0:
        return mask.copy()
    kernel = np.ones(2 * frames + 1, dtype=int)
    return np.convolve(mask.astype(int), kernel, mode="same") > 0


def speech_regions(active: np.ndarray, max_gap: int) -> list[tuple[int, int]]:
    """[start, end) runs of `active` frames, merging runs separated by <= max_gap inactive frames."""
    runs: list[list[int]] = []
    start = None
    for i, value in enumerate(active):
        if value and start is None:
            start = i
        elif not value and start is not None:
            runs.append([start, i])
            start = None
    if start is not None:
        runs.append([start, len(active)])
    merged: list[list[int]] = []
    for a, b in runs:
        if merged and a - merged[-1][1] <= max_gap:
            merged[-1][1] = b
        else:
            merged.append([a, b])
    return [(a, b) for a, b in merged]


def keep_mask(mic_db: np.ndarray, sys_db: np.ndarray, rise_db: float = 4.0, min_frames: int = 3,
              max_gap: int = 6, pad: int = 2, own_share: float = 0.2, quiet_share: float = 0.3,
              active_db: float = -40.0) -> np.ndarray:
    k = min(len(mic_db), len(sys_db))
    mic_db, sys_db = mic_db[:k], sys_db[:k]
    floor = np.percentile(mic_db, 20)
    own = own_voice_mask(mic_db, sys_db, active_db=active_db)
    participants = sys_db > active_db
    keep = np.zeros(k, dtype=bool)
    for a, b in speech_regions(mic_db > floor + rise_db, max_gap):
        if b - a < min_frames:
            continue
        if participants[a:b].mean() < quiet_share or own[a:b].mean() >= own_share:
            keep[max(a - pad, 0):min(b + pad, k)] = True
    return keep


TimeMap = list[tuple[float, float, float]]  # (start in gated audio, start in original, duration), seconds


def gate_mic(mic_wav: Path, system_wav: Path, out_wav: Path, gap: float = 1.5) -> TimeMap:
    """Write only my own utterances, back to back with `gap` s of silence, and return the time map.

    Concatenating (instead of silencing in place) keeps Whisper's timestamps exact: no VAD is needed,
    and every word maps back to the original timeline via `map_time`. The gap must be generous:
    Whisper token times drift ±0.5 s, and a short gap let word halves land in the next piece.
    """
    mic, sr = read_wav(mic_wav)
    system, sys_sr = read_wav(system_wav)
    if sr != sys_sr:
        raise ValueError("mic and system WAV sample rates differ")
    keep = keep_mask(envelope_db(mic, sr), envelope_db(system, sr))
    n = int(sr * FRAME_SECONDS)
    silence = np.zeros(int(sr * gap), dtype=np.float32)
    pieces, mapping, cursor = [], [], 0.0
    for a, b in speech_regions(keep, max_gap=0):
        chunk = mic[a * n: b * n]
        if pieces:
            pieces.append(silence)
            cursor += gap
        pieces.append(chunk)
        mapping.append((round(cursor, 3), a * FRAME_SECONDS, len(chunk) / sr))
        cursor += len(chunk) / sr
    write_wav(out_wav, np.concatenate(pieces) if pieces else silence, sr)
    return mapping


def map_time(t: float, mapping: TimeMap) -> float:
    """Gated-audio time -> original time. Times inside a gap snap to the nearest piece edge."""
    best, best_dist = None, float("inf")
    for comp_start, orig_start, duration in mapping:
        if comp_start <= t <= comp_start + duration:
            return round(orig_start + (t - comp_start), 3)
        for edge_comp, edge_orig in ((comp_start, orig_start), (comp_start + duration, orig_start + duration)):
            if abs(t - edge_comp) < best_dist:
                best, best_dist = edge_orig, abs(t - edge_comp)
    return round(best, 3) if best is not None else t


def map_span(start: float, end: float, mapping: TimeMap) -> tuple[float, float]:
    """Map a token's [start, end] using the piece its *start* belongs to (or snaps to).

    Mapping the end independently let a word's end slip across a gap into the next piece, which
    erased the real pause between my utterances (seconds or minutes apart in the meeting).
    """
    if not mapping:
        return start, end
    piece = min(mapping, key=lambda p: 0.0 if p[0] <= start <= p[0] + p[2]
                else min(abs(start - p[0]), abs(start - p[0] - p[2])))
    comp_start, orig_start, duration = piece
    s = min(max(start - comp_start, 0.0), duration)
    e = min(max(end - comp_start, s), duration)
    return round(orig_start + s, 3), round(orig_start + e, 3)
