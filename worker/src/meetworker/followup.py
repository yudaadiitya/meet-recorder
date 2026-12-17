"""Background follow-up done by `run-once` after transcription: first summary, auto-save to a private Lark doc
(full edition, when switched on), Hermes ack, daily account check.

Sharing with the group and mentioning Hermes are *not* here: only the user's "Kirim ke Lark" click does that.
"""

import json
import subprocess
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Callable

from meetworker.config import Config
from meetworker.connections import daily_connections_check
from meetworker.lark import LarkConfig, LarkError, Run
from meetworker.publish import check_ack, load_published, publish_session, save_published, with_folder
from meetworker.routines import load_routines, routine_context
from meetworker.session import load_meta
from meetworker.settings import resolve_user_name
from meetworker.redact import load_secret_words
from meetworker.summarize import load_summary, summarize_session

Notify = Callable[[str], None]
ACK_WINDOW = timedelta(days=2)
AUTO_SAVE_ATTEMPTS = 3


AUTH_HINT = {"claude": "Login Claude CLI kedaluwarsa — buka Pengaturan › Koneksi",
             "codex": "Login Codex CLI kedaluwarsa — buka Pengaturan › Koneksi",
             "api": "API key Anthropic belum ada atau ditolak — buka Pengaturan › Koneksi"}


def _title(session_dir: Path, summary: dict | None) -> str:
    return (summary or {}).get("title") or session_dir.name


def follow_up(cfg: Config, sessions: list[Path], lark_config: LarkConfig | None, notify: Notify,
              run: Run = subprocess.run, now: datetime | None = None) -> None:
    now = now or datetime.now(timezone.utc)
    user = resolve_user_name(cfg.user_name, lark_config)
    claude_told = False
    for session_dir in sessions:
        if (session_dir / "transcript.json").exists() and load_summary(session_dir) is None:
            record = summarize_session(session_dir, cfg.claude_bin, user, cfg.state_dir / "claude-work", run=run,
                                       routine=routine_for(cfg, session_dir, run), engine=cfg.summary,
                                       state_dir=cfg.state_dir, redact=cfg.redact,
                                       secret_words=load_secret_words(cfg.state_dir), language=cfg.summary_language)
            if record["status"] == "ok":
                notify(f"Ringkasan siap: {_title(session_dir, record)}")
            elif record["status"] == "auth_expired":
                notify(AUTH_HINT.get(cfg.summary.kind, AUTH_HINT["claude"]))
                claude_told = True
            else:
                notify(f"Ringkasan gagal: {session_dir.name}")
        if cfg.auto_save_lark:
            auto_save(cfg, session_dir, lark_config, user, notify, run)
        state = load_published(session_dir)
        mentions = state.get("mentions") or []
        if lark_config and mentions and not state.get("ack"):
            sent = datetime.fromisoformat(mentions[-1]["sent_at"])
            if now - sent <= ACK_WINDOW:
                try:
                    if check_ack(session_dir, cfg.lark_bin, lark_config, run=run):
                        notify(f"Hermes membalas: {_title(session_dir, load_summary(session_dir))}")
                except (LarkError, OSError, subprocess.SubprocessError, ValueError):
                    pass  # try again next run
    # Also touches the Lark login (keep-alive). Don't repeat the Claude login message just sent above.
    daily_connections_check(cfg, lambda m: None if claude_told and m.startswith("Claude:") else notify(m), run,
                            now.astimezone())


def auto_save(cfg: Config, session_dir: Path, lark_config: LarkConfig | None, user: str, notify: Notify,
              run: Run = subprocess.run) -> None:
    """The private doc only (not shared, no Hermes, no routine doc) for meetings recorded after auto-save was
    switched on. A failure is kept in published.json and retried on the next runs, a few times at most."""
    if cfg.edition == "personal":
        return
    summary = load_summary(session_dir)
    state = load_published(session_dir)
    auto = state.get("auto_save") or {}
    if not summary or summary.get("status") != "ok" or state.get("doc_id") or auto.get("attempts", 0) >= AUTO_SAVE_ATTEMPTS:
        return
    try:
        meta = load_meta(session_dir)
        since = datetime.fromisoformat(cfg.auto_save_since) if cfg.auto_save_since else None
    except (OSError, ValueError, KeyError, TypeError):
        return
    if since is None or (meta.ended_at or meta.started_at) < since:
        return
    config = lark_config or LarkConfig("", "", "", "", "", user)
    try:
        config, folder, folder_error = with_folder(cfg.lark_bin, cfg.state_dir, config, run=run)
        publish_session(session_dir, cfg.lark_bin, config, run=run, hermes=False, folder=folder,
                        folder_error=folder_error, edition=cfg.edition)
    except (LarkError, OSError, subprocess.SubprocessError, ValueError, KeyError) as exc:
        state = load_published(session_dir)
        attempts = auto.get("attempts", 0) + 1
        state["auto_save"] = {"attempts": attempts, "error": str(exc)[:300], "at": datetime.now(timezone.utc).isoformat(timespec="seconds")}
        save_published(session_dir, state)
        if attempts >= AUTO_SAVE_ATTEMPTS:
            notify(f"Gagal menyimpan otomatis ke Lark: {_title(session_dir, summary)}")
        return
    state = load_published(session_dir)
    state["auto_save"] = {"attempts": auto.get("attempts", 0) + 1, "error": None, "at": state.get("created_at")}
    save_published(session_dir, state)
    notify(f"Tersimpan ke Lark: {_title(session_dir, summary)}")


def routine_for(cfg: Config, session_dir: Path, run: Run = subprocess.run) -> dict | None:
    """Team-doc context for routine meetings; any failure just means "no routine notes" (never fails the summary)."""
    if cfg.edition == "personal":
        return None    # the shared build has no routine docs
    try:
        rules = load_routines(cfg.state_dir)
        if not rules:
            return None
        meta = load_meta(session_dir)
        title = json.loads((session_dir / "transcript.json").read_text(encoding="utf-8")).get("title")
        return routine_context(cfg.lark_bin, rules, title, meta.visibility, meta.started_at, run=run)
    except (OSError, ValueError, KeyError, TypeError):   # a hand-edited routines.json must not stop follow-up
        return None
