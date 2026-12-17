"""Are Claude, Lark and Google signed in? → `connections.json` for the window (and a daily check in the background).

Checks are real calls, not only status files: a status file can say "logged in" while the token is long dead.
A CLI that is missing or too slow is `unknown`, never "needs login". Nothing here logs in or opens a browser:
the window opens a Terminal with `login_command`.
"""

import json
import os
import subprocess
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path
from typing import Callable

from meetworker.config import Config
from meetworker.i18n import localize_items
from meetworker.larkstatus import lark_user_status
from meetworker.summarize import is_auth_error

Run = Callable[..., subprocess.CompletedProcess]
Notify = Callable[[str], None]
FILENAME = "connections.json"
SCHEMA = "meetrec.connections.v1"
SOON = timedelta(days=2)
DAILY = 24 * 3600
TIMEOUT = 10
PROBE_TIMEOUT = 90
MONTHS = ["Jan", "Feb", "Mar", "Apr", "Mei", "Jun", "Jul", "Agu", "Sep", "Okt", "Nov", "Des"]
PROBE_MODEL = "claude-haiku-4-5-20251001"

# Every Lark scope the app uses (see docs/superpowers/specs/2026-10-05-koneksi-akun-design.md).
LARK_SCOPES = ["docx:document:create", "docx:document:readonly", "docx:document:write_only",
               "docs:permission.member:create", "docs:permission.member:auth", "im:message.send_as_user",
               "im:message:readonly", "im:message.group_msg:get_as_user", "calendar:calendar:read",
               "calendar:calendar.event:read", "wiki:node:read", "offline_access",
               "drive:drive", "drive:drive.metadata:readonly"]
# The shared build only saves private docs (in the MeetRecorder folder) and reads the Lark calendar.
# drive:drive is what Lark requires to create the MeetRecorder folder and move docs into it.
LARK_SCOPES_PERSONAL = ["docx:document:create", "docx:document:readonly", "drive:drive",
                        "drive:drive.metadata:readonly", "calendar:calendar:read",
                        "calendar:calendar.event:read", "offline_access"]
CALENDAR_SCOPES = ("https://www.googleapis.com/auth/calendar", "https://www.googleapis.com/auth/calendar.readonly")


class Unknown(Exception):
    """The check itself could not run (missing CLI, timeout, unreadable output)."""


@dataclass
class Account:
    id: str
    name: str
    purpose: str

    def result(self, state: str, account: str = "", detail: str = "", expires_at: str | None = None,
               missing_scopes: list[str] | None = None, login_command: str = "") -> dict:
        return {"id": self.id, "name": self.name, "purpose": self.purpose, "state": state, "account": account,
                "detail": detail, "expires_at": expires_at, "missing_scopes": missing_scopes or [],
                "login_command": login_command}


CLAUDE = Account("claude", "Claude", "Ringkasan & action item")
CODEX = Account("codex", "Codex (OpenAI)", "Ringkasan & action item lewat Codex CLI")
API = Account("anthropic-api", "API key Anthropic", "Ringkasan & action item, ditagih per pemakaian ke akun API Anda")
OPENAI_COMPAT = Account("openai-compat", "OpenAI-compatible / Ollama", "Ringkasan & action item lewat endpoint OpenAI-compatible atau model lokal")
CODEX_INSTALL = "command -v npm >/dev/null || brew install node; npm install -g @openai/codex && codex login"
LARK = Account("lark", "Lark", "Doc, mention Hermes, doc rutin, kalender Lark")
LARK_PERSONAL = Account("lark", "Lark", "Menyimpan catatan meeting ke Lark Docs, kalender Lark")
GOOGLE = Account("google", "Google Calendar", "Judul & peserta meeting Google Meet")


def _call(run: Run, cmd: list[str], timeout: int = TIMEOUT) -> dict:
    try:
        out = run(cmd, capture_output=True, text=True, timeout=timeout)
        start = out.stdout.find("{")
        if start < 0:
            raise ValueError(f"tidak ada JSON: {out.stdout[:120]!r}")
        return json.loads(out.stdout[start:])
    except (OSError, subprocess.SubprocessError, ValueError) as exc:
        raise Unknown(f"{type(exc).__name__}: {str(exc)[:160]}") from exc


def _short_date(value: str) -> str:
    day = datetime.fromisoformat(value)
    return f"{day.day} {MONTHS[day.month - 1]}"


def latest_summary_status(cfg: Config) -> str | None:
    """Status of the most recently generated summary across all session folders."""
    latest: tuple[str, str] | None = None
    for root in cfg.session_roots:
        for path in root.glob("*/summary.json") if root.exists() else []:
            try:
                record = json.loads(path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                continue
            stamp = str(record.get("generated_at") or "")
            if latest is None or stamp > latest[0]:
                latest = (stamp, str(record.get("status")))
    return latest[1] if latest else None


def check_claude(cfg: Config, run: Run) -> dict:
    command = "claude auth login"
    try:
        status = _call(run, [cfg.claude_bin, "auth", "status", "--json"])
    except Unknown as exc:
        return CLAUDE.result("unknown", detail=str(exc), login_command=command)
    if not status.get("loggedIn"):
        return CLAUDE.result("needs_login", detail="Belum login", login_command=command)
    account = f"{status.get('email')} · {status.get('subscriptionType')} ({status.get('orgName')})"
    if latest_summary_status(cfg) == "auth_expired":
        # The status file lied once before (2026-10-01): confirm with one tiny real call.
        try:
            probe = _call(run, [cfg.claude_bin, "-p", "balas: ok", "--model", PROBE_MODEL, "--output-format", "json",
                                "--no-session-persistence", "--tools", ""], timeout=PROBE_TIMEOUT)
        except Unknown as exc:
            return CLAUDE.result("unknown", account, str(exc), login_command=command)
        if probe.get("is_error"):
            message = str(probe.get("result") or probe.get("subtype") or "error")
            if is_auth_error(message):
                return CLAUDE.result("needs_login", account, "Login kedaluwarsa", login_command=command)
            return CLAUDE.result("unknown", account, message[:160], login_command=command)
    return CLAUDE.result("ok", account, "Terhubung", login_command=command)


def check_codex(cfg: Config, run: Run) -> dict:
    """`codex login status` prints on stderr and exits 0 when signed in."""
    if not Path(cfg.codex_bin).exists():
        return CODEX.result("needs_login", detail="Codex CLI belum terpasang", login_command=CODEX_INSTALL)
    try:
        out = run([cfg.codex_bin, "login", "status"], capture_output=True, text=True, timeout=TIMEOUT)
    except (OSError, subprocess.SubprocessError) as exc:
        return CODEX.result("unknown", detail=f"{type(exc).__name__}: {str(exc)[:160]}", login_command="codex login")
    message = (out.stderr or out.stdout or "").strip().splitlines()
    first = message[0] if message else ""
    if out.returncode != 0:
        return CODEX.result("needs_login", detail="Belum login" if "not logged in" in first.lower() else first[:160],
                            login_command=f"{cfg.codex_bin} login")
    return CODEX.result("ok", first[:120], "Terhubung", login_command=f"{cfg.codex_bin} login")


def check_api(cfg: Config, key: str | None, client_factory: Callable[[str], object] | None = None) -> dict:
    """A free call (model lookup) proves the key works without spending tokens. No login command: the key is
    entered in the window."""
    import anthropic

    if not key:
        return API.result("needs_login", detail="Belum ada API key — isi di bagian Mesin ringkasan di atas")
    shown = f"{key[:10]}…{key[-4:]} · {cfg.api_model}"
    client = client_factory(key) if client_factory else anthropic.Anthropic(api_key=key, timeout=TIMEOUT, max_retries=1)
    try:
        client.models.retrieve(cfg.api_model)
    except anthropic.AuthenticationError:
        return API.result("needs_login", shown, "API key ditolak — ganti key-nya")
    except anthropic.PermissionDeniedError:
        return API.result("warning", shown, "API key tidak punya akses ke model ini")
    except anthropic.NotFoundError:
        return API.result("warning", shown, f"Model {cfg.api_model} tidak tersedia untuk akun ini")
    except anthropic.APIError as exc:
        return API.result("unknown", shown, f"Tidak bisa mengecek: {str(exc)[:120]}")
    return API.result("ok", shown, "Terhubung")


def check_openai_compat(cfg: Config, key: str | None, opener=None) -> dict:
    """Probe `{base_url}/models` (read-only, zero tokens) to verify Ollama / LM Studio / OpenAI / OpenRouter."""
    base = (cfg.openai_base_url or "").strip().rstrip("/")
    model = (cfg.openai_model or "").strip()
    if not base or not model:
        return OPENAI_COMPAT.result("needs_login", detail="Base URL atau model belum diisi di bagian Mesin ringkasan")
    shown = f"{model} · {base}"
    url = base[:-len("/chat/completions")] + "/models" if base.endswith("/chat/completions") else f"{base}/models"
    headers = {"Authorization": f"Bearer {key}"} if key else {}
    open_fn = opener or urllib.request.urlopen
    try:
        req = urllib.request.Request(url, headers=headers, method="GET")
        with open_fn(req, timeout=TIMEOUT) as resp:
            data = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403):
            return OPENAI_COMPAT.result("needs_login", shown, "API key ditolak — periksa atau ganti key-nya")
        return OPENAI_COMPAT.result("unknown", shown, f"HTTP {exc.code}: {exc.reason}"[:140])
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        return OPENAI_COMPAT.result("warning", shown, f"Server tidak terjangkau ({exc})"[:140])
    except ValueError:
        return OPENAI_COMPAT.result("ok", shown, "Terhubung")
    ids = {str(m.get("id")) for m in (data.get("data") or []) if isinstance(m, dict) and m.get("id")}
    if ids and model not in ids and f"{model}:latest" not in ids:
        return OPENAI_COMPAT.result("warning", shown, f"Server aktif, tapi model {model} tidak muncul di daftar /models")
    return OPENAI_COMPAT.result("ok", shown, "Terhubung")


def check_summary_engine(cfg: Config, run: Run) -> dict:
    if cfg.summary_engine == "codex":
        return check_codex(cfg, run)
    if cfg.summary_engine == "api":
        from meetworker.secrets import read_api_key
        return check_api(cfg, read_api_key(run))
    if cfg.summary_engine == "openai_compat":
        from meetworker.secrets import read_openai_api_key
        return check_openai_compat(cfg, read_openai_api_key(run))
    return check_claude(cfg, run)


def check_lark(cfg: Config, run: Run, now: datetime) -> dict:
    required = LARK_SCOPES_PERSONAL if cfg.edition == "personal" else LARK_SCOPES
    account_info = LARK_PERSONAL if cfg.edition == "personal" else LARK
    command = f'lark-cli auth login --scope "{" ".join(required)}"'
    try:
        # Also refreshes the login: this replaces the old daily keep-alive call.
        reply = _call(run, [cfg.lark_bin, "api", "GET", "/open-apis/authen/v1/user_info", "--as", "user"])
        status = lark_user_status(_call(run, [cfg.lark_bin, "auth", "status"]))
    except Unknown as exc:
        return account_info.result("unknown", detail=str(exc), login_command=command)
    granted = str(status.get("scope") or "").split()
    command = f'lark-cli auth login --scope "{" ".join(sorted(set(granted) | set(required)))}"'
    account = str(status.get("userName") or "")
    if reply.get("code") not in (0, None):
        message = f"{reply.get('code')}: {reply.get('msg')}"
        state = "needs_login" if is_auth_error(message) or "login" in message.lower() else "unknown"
        return account_info.result(state, account, message[:160], login_command=command)
    expires = datetime.fromisoformat(status["refreshExpiresAt"]) if status.get("refreshExpiresAt") else None
    if expires and expires <= now:
        return account_info.result("needs_login", account, "Login kedaluwarsa", expires.isoformat(), login_command=command)
    missing = [s for s in required if s not in granted]
    until = expires.isoformat() if expires else None
    if missing:
        return account_info.result("warning", account, "Kurang izin: " + ", ".join(missing), until, missing, command)
    if expires and expires - now < SOON:
        return account_info.result("warning", account, f"Segera habis ({_short_date(until)}) — login ulang", until,
                           login_command=command)
    return account_info.result("ok", account, f"Berlaku s/d {_short_date(until)}" if until else "Terhubung", until,
                       login_command=command)


def check_google(cfg: Config, run: Run) -> dict:
    command = 'gws auth login --scopes "' + ",".join(CALENDAR_SCOPES[:1]) + '"'
    try:
        status = _call(run, [cfg.gws_bin, "auth", "status"])
    except Unknown as exc:
        return GOOGLE.result("unknown", detail=str(exc), login_command=command)
    scopes = list(status.get("scopes") or [])
    has_calendar = any(s in scopes for s in CALENDAR_SCOPES)
    command = 'gws auth login --scopes "' + ",".join(scopes + ([] if has_calendar else [CALENDAR_SCOPES[0]])) + '"'
    account = str(status.get("user") or "")
    if not status.get("has_refresh_token") or not status.get("token_valid"):
        return GOOGLE.result("needs_login", account, "Login kedaluwarsa atau belum login", login_command=command)
    if not has_calendar:
        return GOOGLE.result("warning", account, "Kurang izin kalender", missing_scopes=[CALENDAR_SCOPES[0]],
                             login_command=command)
    try:
        probe = _call(run, [cfg.gws_bin, "calendar", "calendarList", "list", "--params", '{"maxResults":1}'])
    except Unknown as exc:
        return GOOGLE.result("unknown", account, str(exc), login_command=command)
    if "error" in probe:
        return GOOGLE.result("needs_login", account, str((probe["error"] or {}).get("message"))[:160],
                             login_command=command)
    return GOOGLE.result("ok", account, "Terhubung", login_command=command)


def check_connections(cfg: Config, run: Run | None = None, now: datetime | None = None) -> dict:
    run = run or subprocess.run
    now = now or datetime.now().astimezone()
    return {"schema": SCHEMA, "checked_at": now.isoformat(),
            "items": [check_summary_engine(cfg, run), check_lark(cfg, run, now), check_google(cfg, run)]}


def load_connections(state_dir: Path) -> dict | None:
    try:
        record = json.loads((state_dir / FILENAME).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return record if isinstance(record, dict) and record.get("schema") == SCHEMA else None


def write_connections(state_dir: Path, record: dict) -> None:
    state_dir.mkdir(parents=True, exist_ok=True)
    path = state_dir / FILENAME
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(localize_items(record), ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, path)


def notify_changes(previous: dict | None, current: dict, notify: Notify) -> None:
    """Tell the user once when an account *becomes* a problem, not every day it stays one."""
    before = {i["id"]: i["state"] for i in (previous or {}).get("items", [])}
    for item in current["items"]:
        if item["state"] in ("needs_login", "warning") and before.get(item["id"]) != item["state"]:
            if item["state"] == "needs_login":
                notify(f"{item['name']}: perlu login — buka Pengaturan › Koneksi")
            else:
                notify(f"{item['name']}: {item['detail']}")


def daily_connections_check(cfg: Config, notify: Notify, run: Run | None = None, now: datetime | None = None) -> None:
    stamp = cfg.state_dir / "connections-daily"
    if stamp.exists() and time.time() - stamp.stat().st_mtime < DAILY:
        return
    previous = load_connections(cfg.state_dir)
    record = check_connections(cfg, run, now)
    write_connections(cfg.state_dir, record)
    notify_changes(previous, record, notify)
    stamp.touch()
