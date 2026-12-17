"""Per-user settings (`settings.json` in the state dir) and tool lookup.

Everything that used to be hard-wired to one Mac (external disk, models folder, user name, retention) lives
here, so another user only edits this file (or uses the app's setup wizard). A missing or broken file means
defaults: the app must always start.
"""

import json
import os
import shutil
from dataclasses import dataclass, field
from pathlib import Path

from meetworker.lark import LarkConfig

FILENAME = "settings.json"
SCHEMA = "meetrec.settings.v1"
DEFAULT_APPS = ("arc", "lark")
DEFAULT_OPENAI_BASE_URL = "http://localhost:11434/v1"
DEFAULT_OPENAI_MODEL = "llama3.1"
# Homebrew (Apple Silicon / Intel), pipx/uv, and the npm prefix the Lark and Google CLIs are usually installed to.
EXTRA_TOOL_DIRS = (Path("/opt/homebrew/bin"), Path("/usr/local/bin"), Path.home() / ".local/bin",
                   Path.home() / "npm-global/bin", Path.home() / ".npm-global/bin")


def bundled_helpers_dir() -> Path | None:
    """When the worker runs inside MeetRecorder.app, return `<app>/Contents/Helpers` (or MEETREC_HELPERS_DIR)."""
    env_dir = os.environ.get("MEETREC_HELPERS_DIR", "").strip()
    if env_dir:
        candidate = Path(env_dir)
        if candidate.is_dir():
            return candidate
    here = Path(__file__).resolve()
    for parent in here.parents:
        if parent.name == "Contents" and parent.parent.name.endswith(".app"):
            helpers = parent / "Helpers"
            if helpers.is_dir():
                return helpers
    return None


@dataclass(frozen=True)
class Settings:
    user_name: str | None = None
    external_sessions_dir: Path | None = None   # used (and finished recordings moved there) while its volume is mounted
    models_dir: Path | None = None              # None = <state>/models
    retention_days: int = 30
    worker_dir: Path | None = None              # developer override: run the app against this worker checkout
    detect_apps: tuple[str, ...] = field(default=DEFAULT_APPS)
    detect_confirmed: bool = False              # the user chose the meeting apps (first-run step)
    summary_engine: str = "claude"              # claude | codex | api | openai_compat
    api_model: str = "claude-sonnet-5-5"        # model for the "api" engine
    openai_base_url: str = DEFAULT_OPENAI_BASE_URL   # base URL for OpenAI-compatible / Ollama / LM Studio
    openai_model: str = DEFAULT_OPENAI_MODEL         # model name for OpenAI-compatible engine
    redact: bool = True                         # mask sensitive data before the transcript goes to the engine
    summary_language: str = "id"                # language of AI summaries: id | en
    stt_language: str | None = None             # Whisper language: None = edition default (id in full, auto in personal)
    ui_language: str | None = None              # the app's chosen UI language (for the background agent's texts)
    auto_save_lark: bool = False                # full edition: every new meeting's notes go to a private Lark doc
    auto_save_since: str | None = None          # ISO time auto-save was switched on; older meetings are left alone
    voice_suggest: bool | None = None           # suggest names by voice (voices.py); None = on in the full edition


def load_settings(state_dir: Path) -> Settings:
    try:
        raw = json.loads((state_dir / FILENAME).read_text(encoding="utf-8"))
        if raw.get("schema") != SCHEMA:
            return Settings()
        external, models = raw.get("external_sessions_dir"), raw.get("models_dir")
        return Settings(
            user_name=(raw.get("user_name") or "").strip() or None,
            external_sessions_dir=Path(external) if external else None,
            models_dir=Path(models) if models else None,
            retention_days=int(raw.get("retention_days", 30)),
            worker_dir=Path(raw["worker_dir"]) if raw.get("worker_dir") else None,
            detect_apps=tuple(str(a) for a in raw.get("detect_apps", DEFAULT_APPS)),
            detect_confirmed=bool(raw.get("detect_confirmed", False)),
            summary_engine=str(raw.get("summary_engine") or "claude"),
            api_model=str(raw.get("api_model") or "claude-sonnet-5-5"),
            openai_base_url=str(raw.get("openai_base_url") or DEFAULT_OPENAI_BASE_URL).strip() or DEFAULT_OPENAI_BASE_URL,
            openai_model=str(raw.get("openai_model") or DEFAULT_OPENAI_MODEL).strip() or DEFAULT_OPENAI_MODEL,
            redact=bool(raw.get("redact", True)),
            summary_language=str(raw.get("summary_language") or "id"),
            stt_language=(str(raw["stt_language"]).strip() or None) if raw.get("stt_language") else None,
            ui_language=raw.get("ui_language") or None,
            auto_save_lark=bool(raw.get("auto_save_lark", False)),
            auto_save_since=raw.get("auto_save_since") or None,
            voice_suggest=raw.get("voice_suggest") if isinstance(raw.get("voice_suggest"), bool) else None,
        )
    except (OSError, ValueError, TypeError, AttributeError):
        return Settings()


def settings_dict(settings: Settings) -> dict:
    return {"schema": SCHEMA, "user_name": settings.user_name,
            "external_sessions_dir": str(settings.external_sessions_dir) if settings.external_sessions_dir else None,
            "models_dir": str(settings.models_dir) if settings.models_dir else None,
            "retention_days": settings.retention_days,
            "worker_dir": str(settings.worker_dir) if settings.worker_dir else None, "detect_apps": list(settings.detect_apps),
            "detect_confirmed": settings.detect_confirmed, "summary_engine": settings.summary_engine,
            "api_model": settings.api_model, "openai_base_url": settings.openai_base_url,
            "openai_model": settings.openai_model, "redact": settings.redact,
            "summary_language": settings.summary_language, "stt_language": settings.stt_language,
            "ui_language": settings.ui_language, "auto_save_lark": settings.auto_save_lark,
            "auto_save_since": settings.auto_save_since, "voice_suggest": settings.voice_suggest}


def save_settings(state_dir: Path, settings: Settings) -> None:
    state_dir.mkdir(parents=True, exist_ok=True)
    path = state_dir / FILENAME
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(settings_dict(settings), ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, path)


def volume_of(path: Path) -> Path:
    """The mount point to test before using an external folder: /Volumes/<name>, else the folder's parent."""
    parts = path.parts
    if len(parts) >= 3 and parts[1] == "Volumes":
        return Path(*parts[:3])
    return path.parent


def find_tool(name: str, dirs: list[Path] | None = None) -> str | None:
    """Absolute path of a command-line tool, preferring bundled `.app/Contents/Helpers`, then PATH and install folders."""
    if dirs is None:
        helpers = bundled_helpers_dir()
        if helpers is not None:
            bundled = helpers / name
            if bundled.is_file() and os.access(bundled, os.X_OK):
                return str(bundled)
        found = shutil.which(name)
        if found:
            return found
        dirs = list(EXTRA_TOOL_DIRS)
    for directory in dirs:
        candidate = directory / name
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    return None


def resolve_user_name(settings_name: str | None, lark_config: LarkConfig | None) -> str:
    """Who "Saya" is: the setting, else the name saved with the Lark setup, else a neutral label."""
    return settings_name or (lark_config.user_name if lark_config else None) or "pemilik rekaman"
