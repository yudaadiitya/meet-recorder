import shutil
from datetime import datetime, timedelta
from pathlib import Path
from typing import Callable

from meetworker.session import load_meta


def relocate(internal_root: Path, ssd_root: Path, ssd_volume: Path) -> list[Path]:
    """Move finished sessions recorded while the SSD was unplugged onto the SSD."""
    if not ssd_volume.is_dir() or not internal_root.is_dir():
        return []
    moved = []
    ssd_root.mkdir(parents=True, exist_ok=True)
    for child in sorted(internal_root.iterdir()):
        try:
            if not child.is_dir() or load_meta(child).status != "recorded":
                continue
        except (FileNotFoundError, KeyError, ValueError):
            continue
        target = ssd_root / child.name
        if target.exists():
            continue
        shutil.move(str(child), str(target))
        moved.append(target)
    return moved


AUDIO_SUFFIXES = {".m4a", ".caf", ".wav"}


def expired_audio(roots: tuple[Path, ...], now: datetime, days: int, is_done: Callable[[str], bool]) -> list[Path]:
    """Audio files of processed sessions that ended (or, for imports, were imported) more than `days` ago.
    Transcripts and meta stay."""
    cutoff = now - timedelta(days=days)
    out = []
    for root in roots:
        if not root.is_dir():
            continue
        for child in sorted(root.iterdir()):
            try:
                meta = load_meta(child)
            except (FileNotFoundError, KeyError, ValueError, NotADirectoryError):
                continue
            ended = max(t for t in (meta.ended_at, meta.imported_at) if t) if meta.ended_at or meta.imported_at else None
            if ended and ended < cutoff and is_done(meta.id):
                out.extend(sorted(p for p in child.iterdir() if p.suffix in AUDIO_SUFFIXES))
    return out
