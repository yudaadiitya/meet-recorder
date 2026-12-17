from dataclasses import dataclass


@dataclass(frozen=True)
class Segment:
    start: float  # seconds since recording start
    end: float
    text: str
    speaker: str  # "Saya" (mic) | "Peserta" (system audio)
