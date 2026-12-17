"""Local job state (no Lark log table by design). Later phases add stages after `transcribed`."""

import sqlite3
from datetime import datetime, timezone
from pathlib import Path


class JobStore:
    def __init__(self, db_path: Path):
        db_path.parent.mkdir(parents=True, exist_ok=True)
        self._db = sqlite3.connect(db_path)
        self._db.execute(
            """CREATE TABLE IF NOT EXISTS jobs (
                session_id TEXT PRIMARY KEY,
                dir TEXT NOT NULL,
                stage TEXT NOT NULL,
                attempts INTEGER NOT NULL DEFAULT 0,
                last_error TEXT,
                updated_at TEXT NOT NULL
            )"""
        )
        self._db.commit()

    def stage(self, session_id: str) -> str | None:
        row = self._db.execute("SELECT stage FROM jobs WHERE session_id = ?", (session_id,)).fetchone()
        return row[0] if row else None

    def attempts(self, session_id: str) -> int:
        row = self._db.execute("SELECT attempts FROM jobs WHERE session_id = ?", (session_id,)).fetchone()
        return row[0] if row else 0

    def mark(self, session_id: str, session_dir: Path, stage: str, error: str | None = None) -> None:
        now = datetime.now(timezone.utc).isoformat()
        failed = 1 if error else 0
        self._db.execute(
            """INSERT INTO jobs (session_id, dir, stage, attempts, last_error, updated_at)
               VALUES (?, ?, ?, ?, ?, ?)
               ON CONFLICT(session_id) DO UPDATE SET
                 dir = excluded.dir, stage = excluded.stage, last_error = excluded.last_error,
                 attempts = jobs.attempts + ?, updated_at = excluded.updated_at""",
            (session_id, str(session_dir), stage, failed, error, now, failed),
        )
        self._db.commit()

    def close(self) -> None:
        self._db.close()
