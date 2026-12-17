import json
from pathlib import Path

import pytest

from meetworker.config import Config


def write_meta(root: Path, session_id: str, status: str = "recorded", visibility: str | None = "tim",
               started_at: str = "2026-10-01T02:30:00Z", ended_at: str | None = "2026-10-01T03:15:00Z") -> Path:
    session_dir = root / session_id
    session_dir.mkdir(parents=True, exist_ok=True)
    meta = {"schema": 1, "id": session_id, "app": "lark", "visibility": visibility, "status": status,
            "started_at": started_at}
    if ended_at:
        meta["ended_at"] = ended_at
    (session_dir / "meta.json").write_text(json.dumps(meta), encoding="utf-8")
    return session_dir


@pytest.fixture
def cfg(tmp_path: Path) -> Config:
    return Config(
        ssd_sessions=tmp_path / "ssd/MeetRecorder/sessions",
        internal_sessions=tmp_path / "internal/sessions",
        ssd_volume=tmp_path / "ssd",
        state_dir=tmp_path / "state",
        ffmpeg="ffmpeg",
        whisper_bin="whisper-cli",
        whisper_model=tmp_path / "models/ggml-large-v3-turbo.bin",
        vad_model=tmp_path / "models/ggml-silero-v5.1.2.bin",
        gws_bin="gws",
        claude_bin="claude",
        lark_bin="lark-cli",
    )
