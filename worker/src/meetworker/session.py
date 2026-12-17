"""Reads the recorder's contract: `<root>/<session id>/meta.json` (written by the Swift app)."""

import json
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path


@dataclass(frozen=True)
class SessionMeta:
    id: str
    app: str
    visibility: str | None  # "tim" | "privat"
    status: str  # "awaiting_consent" | "recording" | "recorded"
    started_at: datetime
    ended_at: datetime | None
    imported_at: datetime | None = None   # imports: when the file was added (it may be months old)


def load_meta(session_dir: Path) -> SessionMeta:
    raw = json.loads((session_dir / "meta.json").read_text(encoding="utf-8"))
    ended, imported = raw.get("ended_at"), raw.get("imported_at")
    return SessionMeta(
        id=raw["id"],
        app=raw["app"],
        visibility=raw.get("visibility"),
        status=raw["status"],
        started_at=datetime.fromisoformat(raw["started_at"]),
        ended_at=datetime.fromisoformat(ended) if ended else None,
        imported_at=datetime.fromisoformat(imported) if imported else None,
    )


def recorded_sessions(roots: tuple[Path, ...]) -> list[Path]:
    """Session folders the recorder has finished, oldest first."""
    found: list[Path] = []
    for root in roots:
        if not root.is_dir():
            continue
        for child in root.iterdir():
            try:
                if child.is_dir() and load_meta(child).status == "recorded":
                    found.append(child)
            except (FileNotFoundError, KeyError, ValueError):
                continue
    return sorted(found, key=lambda p: p.name)
