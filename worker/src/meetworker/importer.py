"""Bring an audio or video file recorded elsewhere (Zoom, Voice Memos, a phone) into the library as a session.

The file becomes the session's participants track (`system.m4a`), so the normal pipeline transcribes it and splits
it by speaker ("Peserta N"; there is no separate "Saya" track). The session is written as `recorded`, so the next
worker run picks it up like any recording. The original file is left where it is.
"""

import json
import subprocess
from datetime import datetime, timedelta
from pathlib import Path
from typing import Callable

from meetworker.config import Config

Run = Callable[..., subprocess.CompletedProcess]
APP = "import"


class ImportError_(RuntimeError):
    pass


def probe(cfg: Config, path: Path, run: Run) -> tuple[float, datetime | None, bool]:
    """→ (duration in seconds, the file's own creation time if it has one, has an audio stream)."""
    ffprobe = str(Path(cfg.ffmpeg).with_name("ffprobe"))
    out = run([ffprobe, "-v", "error", "-print_format", "json", "-show_format", "-show_streams", str(path)],
              capture_output=True, text=True, timeout=60)
    if out.returncode != 0:
        raise ImportError_(f"file tidak bisa dibaca: {(out.stderr or '').strip()[:200]}")
    data = json.loads(out.stdout or "{}")
    fmt = data.get("format") or {}
    has_audio = any(s.get("codec_type") == "audio" for s in data.get("streams") or [])
    created = (fmt.get("tags") or {}).get("creation_time")
    when = None
    if created:
        try:
            when = datetime.fromisoformat(created.replace("Z", "+00:00")).astimezone()
        except ValueError:
            when = None
    return float(fmt.get("duration") or 0), when, has_audio


def session_root(cfg: Config) -> Path:
    if cfg.ssd_sessions and cfg.ssd_volume and cfg.ssd_volume.exists():
        return cfg.ssd_sessions
    return cfg.internal_sessions


def import_file(cfg: Config, path: Path, visibility: str = "tim", title: str | None = None,
                run: Run = subprocess.run) -> Path:
    path = path.expanduser().resolve()
    if not path.is_file():
        raise ImportError_(f"file tidak ditemukan: {path}")
    duration, created, has_audio = probe(cfg, path, run)
    if not has_audio or duration <= 0:
        raise ImportError_("file ini tidak berisi audio")
    # The recording's own timestamp when it carries one, else "it ended when the file was last written".
    started = created or (datetime.fromtimestamp(path.stat().st_mtime).astimezone() - timedelta(seconds=duration))
    root = session_root(cfg)
    root.mkdir(parents=True, exist_ok=True)
    stamp = started.strftime("%Y-%m-%dT%H-%M-%S")
    session = root / f"{stamp}_{APP}"
    n = 2
    while session.exists():
        session = root / f"{stamp}_{APP}{n}"
        n += 1
    session.mkdir()
    try:
        out = run([cfg.ffmpeg, "-nostdin", "-y", "-i", str(path), "-vn", "-ac", "1", "-ar", "48000", "-c:a", "aac",
                   "-b:a", "96k", str(session / "system.m4a")], capture_output=True, text=True, timeout=3600)
        if out.returncode != 0:
            raise ImportError_(f"audio tidak bisa diambil: {(out.stderr or '').strip()[-200:]}")
        meta = {"schema": 1, "id": session.name, "app": APP, "visibility": visibility, "status": "recorded",
                "started_at": started.isoformat(timespec="seconds"),
                "ended_at": (started + timedelta(seconds=duration)).isoformat(timespec="seconds"),
                "imported_at": datetime.now().astimezone().isoformat(timespec="seconds"),
                # "file": the recording's own timestamp; "mtime": guessed from the file date (a copy or download
                # may carry today's date), so the calendar is not asked who was in the meeting.
                "time_source": "file" if created else "mtime",
                "title": (title or path.stem).strip(), "source_file": path.name}
        (session / "meta.json").write_text(json.dumps(meta, ensure_ascii=False, indent=2), encoding="utf-8")
    except Exception:
        for child in session.iterdir():
            child.unlink()
        session.rmdir()
        raise
    return session


def calendar_usable(session_dir: Path) -> bool:
    """False for an import whose time was only guessed from the file date."""
    try:
        raw = json.loads((session_dir / "meta.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return True
    return not (raw.get("app") == APP and raw.get("time_source") != "file")


def imported_title(session_dir: Path) -> str | None:
    """The title stored at import (file name or the one typed), for sessions the calendar knows nothing about."""
    try:
        raw = json.loads((session_dir / "meta.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return (raw.get("title") or "").strip() or None if raw.get("app") == APP else None
