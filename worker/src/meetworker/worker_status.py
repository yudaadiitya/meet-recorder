"""`<session>/worker.json`: the worker's processing state, read by the MeetRecorder window."""

import json
import os
from datetime import datetime, timezone
from pathlib import Path

FILENAME = "worker.json"


def write_status(session_dir: Path, stage: str, error: str | None = None) -> None:
    """stage: queued | processing | transcribed | failed"""
    data = {"stage": stage, "updated_at": datetime.now(timezone.utc).isoformat(timespec="seconds"), "error": error}
    path = session_dir / FILENAME
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(data), encoding="utf-8")
    os.replace(tmp, path)


def read_status(session_dir: Path) -> dict | None:
    path = session_dir / FILENAME
    return json.loads(path.read_text(encoding="utf-8")) if path.exists() else None
