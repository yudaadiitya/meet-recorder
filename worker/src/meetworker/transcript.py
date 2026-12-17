import json
from dataclasses import asdict
from pathlib import Path

from meetworker.calendar_context import MeetingContext
from meetworker.segments import Segment
from meetworker.session import SessionMeta


def merge(*tracks: list[Segment]) -> list[Segment]:
    return sorted((s for track in tracks for s in track), key=lambda s: (s.start, s.speaker))


def coalesce(segments: list[Segment], max_gap: float = 2.0) -> list[Segment]:
    """Join consecutive segments of the same speaker into one paragraph."""
    blocks: list[Segment] = []
    for seg in segments:
        last = blocks[-1] if blocks else None
        if last and last.speaker == seg.speaker and seg.start - last.end <= max_gap:
            blocks[-1] = Segment(last.start, max(last.end, seg.end), f"{last.text} {seg.text}", seg.speaker)
        else:
            blocks.append(seg)
    return blocks


def fmt_ts(seconds: float) -> str:
    total = int(seconds)
    return f"{total // 3600:02d}:{total % 3600 // 60:02d}:{total % 60:02d}"


def render_markdown(meta: SessionMeta, segments: list[Segment], context: MeetingContext | None = None) -> str:
    lines = [
        f"# {context.title}" if context and context.title else f"# Transkrip {meta.id}",
        "",
        f"- Sesi: {meta.id}",
        f"- Mulai: {meta.started_at.isoformat()}",
        f"- Selesai: {meta.ended_at.isoformat() if meta.ended_at else '-'}",
        f"- Aplikasi: {meta.app}",
        f"- Visibilitas: {meta.visibility or '-'}",
    ]
    if context and context.attendees:
        lines.append(f"- Peserta (undangan): {', '.join(context.attendees)}")
    lines.append("")
    for block in coalesce(segments):
        lines.append(f"**[{fmt_ts(block.start)}] {block.speaker}:** {block.text}")
        lines.append("")
    return "\n".join(lines)


def to_json(meta: SessionMeta, segments: list[Segment], context: MeetingContext | None = None) -> dict:
    return {
        "schema": "meetrec.transcript.v1",
        "session_id": meta.id,
        "title": context.title if context else None,
        "attendees": list(context.attendees) if context else [],
        "calendar_source": context.source if context else None,
        "app": meta.app,
        "visibility": meta.visibility,
        "started_at": meta.started_at.isoformat(),
        "ended_at": meta.ended_at.isoformat() if meta.ended_at else None,
        "segments": [{"id": i, **asdict(s)} for i, s in enumerate(segments)],
    }


def load_segments(transcript_json: Path) -> list[Segment]:
    raw = json.loads(transcript_json.read_text(encoding="utf-8"))
    return [Segment(s["start"], s["end"], s["text"], s["speaker"]) for s in raw.get("segments", [])]
