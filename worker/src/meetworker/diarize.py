"""Split the participants track into Peserta 1, 2, … using sherpa-onnx speaker diarization.

Whisper gives text with per-token timestamps; sherpa gives who-spoke-when turns. Each token is
assigned to the turn at its midpoint, then consecutive tokens of the same speaker become a segment.
"""

import re
from collections import Counter
from dataclasses import dataclass, replace
from pathlib import Path

from meetworker.segments import Segment
from meetworker.transcribe import is_noise


@dataclass(frozen=True)
class Token:
    start: float
    end: float
    text: str


@dataclass(frozen=True)
class Turn:
    start: float
    end: float
    speaker: int


def merge_minor_speakers(turns: list[Turn], min_share: float = 0.03, min_seconds: float = 10.0) -> list[Turn]:
    """Clustering leaves many tiny "speakers" (noise, one cough, a voice split in two). A voice that talks
    less than max(min_seconds, min_share of all speech) is folded into the nearest real speaker in time."""
    talk: Counter[int] = Counter()
    for t in turns:
        talk[t.speaker] += t.end - t.start
    floor = max(min_seconds, min_share * sum(talk.values()))
    major = {s for s, seconds in talk.items() if seconds >= floor}
    if not major or len(major) == len(talk):
        return turns
    anchors = [t for t in turns if t.speaker in major]

    def gap(a: Turn, b: Turn) -> float:
        return max(0.0, a.start - b.end, b.start - a.end)

    return [t if t.speaker in major else replace(t, speaker=min(anchors, key=lambda a: gap(a, t)).speaker)
            for t in turns]


def parse_whisper_tokens(data: dict) -> list[Token]:
    """Tokens from whisper.cpp `-ojf` output, without special tokens or noise segments."""
    tokens = []
    for seg in data.get("transcription", []):
        if is_noise(seg.get("text", "").strip()):
            continue
        for t in seg.get("tokens", []):
            if t["text"].startswith("[_"):
                continue
            tokens.append(Token(t["offsets"]["from"] / 1000, t["offsets"]["to"] / 1000, t["text"]))
    return tokens


def _speaker_at(t: float, turns: list[Turn], max_gap: float) -> int | None:
    best, best_dist = None, max_gap
    for turn in turns:
        if turn.start <= t <= turn.end:
            return turn.speaker
        dist = min(abs(t - turn.start), abs(t - turn.end))
        if dist <= best_dist:
            best, best_dist = turn.speaker, dist
    return best


def assign_speakers(tokens: list[Token], turns: list[Turn], max_gap: float = 1.0,
                    max_pause: float = 1.5) -> list[Segment]:
    """A new segment starts on a speaker change or a pause > max_pause, so segments stay local in time."""
    labels: dict[int, str] = {}
    segments: list[Segment] = []
    current: list[Token] = []
    current_label: str | None = None

    def flush():
        text = _join(current)
        if text:
            segments.append(Segment(current[0].start, current[-1].end, text, current_label or "Peserta"))

    for token in tokens:
        speaker = _speaker_at((token.start + token.end) / 2, turns, max_gap) if turns else None
        if speaker is None:
            label = current_label or "Peserta"
        else:
            label = labels.setdefault(speaker, f"Peserta {len(labels) + 1}")
        word_start = token.text[:1].isspace()
        if not word_start and current:
            label = current_label  # a subword continuation belongs to the word it continues
        if current and word_start and (label != current_label or token.start - current[-1].end > max_pause):
            flush()
            current = []
        current.append(token)
        current_label = label
    if current:
        flush()
    return segments


def _join(tokens: list[Token]) -> str:
    return re.sub(r"\s+", " ", "".join(t.text for t in tokens)).strip()


class SherpaDiarizer:
    def __init__(self, segmentation_model: Path, embedding_model: Path, threshold: float, num_threads: int = 4):
        self._models = (segmentation_model, embedding_model, threshold, num_threads)
        self._sd = self._build(num_clusters=-1)

    def _build(self, num_clusters: int):
        import sherpa_onnx

        segmentation_model, embedding_model, threshold, num_threads = self._models
        config = sherpa_onnx.OfflineSpeakerDiarizationConfig(
            segmentation=sherpa_onnx.OfflineSpeakerSegmentationModelConfig(
                pyannote=sherpa_onnx.OfflineSpeakerSegmentationPyannoteModelConfig(model=str(segmentation_model)),
                num_threads=num_threads,
            ),
            embedding=sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=str(embedding_model), num_threads=num_threads),
            clustering=sherpa_onnx.FastClusteringConfig(num_clusters=num_clusters, threshold=threshold),
            min_duration_on=0.3,
            min_duration_off=0.5,
        )
        if not config.validate():
            raise ValueError("invalid sherpa-onnx diarization config (model paths?)")
        return sherpa_onnx.OfflineSpeakerDiarization(config)

    def turns(self, wav: Path, max_speakers: int | None = None) -> list[Turn]:
        from meetworker.echo_gate import read_wav

        samples, sr = read_wav(wav)
        if sr != self._sd.sample_rate:
            raise ValueError(f"diarization expects {self._sd.sample_rate} Hz, got {sr}")
        turns = merge_minor_speakers(self._run(self._sd, samples))
        if max_speakers and len({t.speaker for t in turns}) > max_speakers:
            turns = merge_minor_speakers(self._run(self._build(num_clusters=max_speakers), samples))
        return turns

    @staticmethod
    def _run(sd, samples) -> list[Turn]:
        return [Turn(r.start, r.end, r.speaker) for r in sd.process(samples).sort_by_start_time()]
