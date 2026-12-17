"""First-run checklist: which tools, models, background agent and profile are in place → `setup.json` for the window."""

import json
import os
import subprocess
from pathlib import Path

from meetworker.agent import agent_status, default_agents_dir, default_uid
from meetworker.config import Config
from meetworker.i18n import localize_items
from meetworker.models import catalog, models_status
from meetworker.settings import find_tool, load_settings

SCHEMA = "meetrec.setup.v1"
BREW_INSTALL = '/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'

# (id, name, why, required, how to install: ("brew", formula) | ("npm", package))
TOOLS = [
    ("ffmpeg", "ffmpeg", "Mengubah audio untuk transkripsi", True, ("brew", "ffmpeg")),
    ("whisper-cli", "whisper.cpp", "Mesin transkripsi (jalan di Mac Anda)", True, ("brew", "whisper-cpp")),
    ("claude", "Claude CLI", "Ringkasan dan action item", False, ("npm", "@anthropic-ai/claude-code")),
    ("lark-cli", "Lark CLI", "Doc Lark, kalender Lark, Hermes", False, ("npm", "@larksuite/cli")),
    ("gws", "Google Workspace CLI", "Judul dan peserta dari Google Calendar", False, ("npm", "@googleworkspace/cli")),
]


def _item(id_: str, group: str, name: str, purpose: str, ok: bool, required: bool, detail: str,
          action: dict | None) -> dict:
    return {"id": id_, "group": group, "name": name, "purpose": purpose, "state": "ok" if ok else "missing",
            "required": required, "detail": detail, "action": None if ok else action}


def _mb(size: int) -> str:
    return f"{size / 1_000_000:.0f} MB" if size >= 1_000_000 else f"{size / 1000:.0f} KB"


def setup_status(cfg: Config, tool_dirs: list[Path] | None = None, agents_dir: Path | None = None,
                 uid: int | None = None, run=None) -> dict:
    run = run or subprocess.run
    settings = load_settings(cfg.state_dir)
    items: list[dict] = []
    has_brew = find_tool("brew", tool_dirs) is not None
    has_npm = find_tool("npm", tool_dirs) is not None
    tools = [t for t in TOOLS if cfg.edition == "full" or t[0] not in ("lark-cli", "gws") or find_tool(t[0], tool_dirs)]
    missing = {t[0]: find_tool(t[0], tool_dirs) is None for t in tools}
    needs_required_brew = any(missing[t[0]] and t[3] for t in tools)
    if not has_brew and (needs_required_brew or (cfg.edition == "full" and any(missing[t[0]] for t in tools))):
        items.append(_item("homebrew", "alat", "Homebrew", "Pemasang alat di Mac", False, needs_required_brew,
                           "Belum ada. Dipasang sekali; Terminal akan meminta password admin Mac Anda.",
                           {"kind": "terminal", "label": "Pasang", "command": BREW_INSTALL}))
    for id_, name, purpose, required, (kind, package) in tools:
        if id_ == "lark-cli" and cfg.edition == "personal":
            purpose = "Menyimpan catatan ke Lark Docs, kalender Lark"
        if kind == "brew":
            command = f"brew install {package}"
        else:
            command = f"npm install -g {package}" if has_npm else f"brew install node && npm install -g {package}"
        found = find_tool(id_, tool_dirs)
        detail = found or ("Belum terpasang" if required else "Belum terpasang (opsional)")
        if found and ".app/Contents/Helpers/" in found:
            detail = "Sudah terpasang di dalam aplikasi"
        items.append(_item(id_, "alat", name, purpose, found is not None, required, detail,
                           {"kind": "terminal", "label": "Pasang", "command": command}))
    models_dir = cfg.whisper_model.parent
    models = catalog(cfg.edition, models_dir)
    installed = models_status(models, models_dir)
    for model in models:
        target = models_dir / model.path
        part = target.with_name((Path(model.url).name if model.archive_member else target.name) + ".part")
        partial = part.stat().st_size if part.exists() else 0
        detail = _mb(model.size) if installed[model.id] else (
            f"Terputus ({_mb(partial)}) — lanjutkan unduhan" if partial else f"Belum diunduh · {_mb(model.size)}")
        required = model.id == "whisper"
        items.append(_item(f"model-{model.id}", "model", model.name, "Transkripsi" if required else "Memperbaiki hasil",
                           installed[model.id], required, detail,
                           {"kind": "worker", "label": "Lanjutkan" if partial else "Unduh",
                            "worker_args": ["models-download", "--only", model.id]}))
    agent = agent_status(agents_dir or default_agents_dir(), uid if uid is not None else default_uid(), run)
    items.append(_item("agent", "worker", "Worker otomatis", "Memproses rekaman di latar belakang tiap menit",
                       agent["loaded"], False, "Aktif" if agent["loaded"] else "Belum aktif",
                       {"kind": "worker", "label": "Aktifkan", "worker_args": ["agent-install"]}))
    items.append(_item("profile", "profil", "Nama Anda", "Dipakai sebagai \"Saya\" di transkrip dan ringkasan",
                       bool(settings.user_name), True, settings.user_name or "Belum diisi",
                       {"kind": "profile", "label": "Isi", "command": None}))
    return {"schema": SCHEMA, "ready": all(i["state"] == "ok" for i in items if i["required"]), "items": items}


def write_setup(state_dir: Path, report: dict) -> None:
    state_dir.mkdir(parents=True, exist_ok=True)
    path = state_dir / "setup.json"
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(localize_items(report), ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, path)
