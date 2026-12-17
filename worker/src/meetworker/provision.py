"""CLI glue for setup: download models with a progress file the window polls, and install the background agent."""

import json
import os
import subprocess
import sys
import time
from pathlib import Path

from meetworker.agent import default_agents_dir, default_uid, install_agent, uninstall_agent
from meetworker.config import Config
from meetworker.models import Model, ModelError, download_model
from meetworker.models import catalog as default_catalog
from meetworker.settings import bundled_helpers_dir, find_tool

PROGRESS = "models-progress.json"


def _write_progress(state_dir: Path, **fields) -> None:
    state_dir.mkdir(parents=True, exist_ok=True)
    path = state_dir / PROGRESS
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(dict(fields, updated=time.time()), ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, path)


def download_models(cfg: Config, only: str | None, catalog: list[Model] | None = None) -> int:
    chosen = [m for m in (catalog or default_catalog(cfg.edition, cfg.whisper_model.parent)) if only in (None, m.id, m.group)]
    if not chosen:
        print(f"model tidak dikenal: {only}", file=sys.stderr)
        return 2
    models_dir = cfg.whisper_model.parent
    for model in chosen:
        last = 0.0

        def progress(done: int, total: int, model=model) -> None:
            nonlocal last
            if time.monotonic() - last >= 0.3 or done == total:
                last = time.monotonic()
                _write_progress(cfg.state_dir, model=model.id, name=model.name, state="downloading", done=done, total=total)

        try:
            download_model(model, models_dir, progress)
        except (ModelError, OSError) as exc:
            _write_progress(cfg.state_dir, model=model.id, name=model.name, state="error", error=str(exc)[:300])
            print(f"gagal mengunduh {model.name}: {exc}", file=sys.stderr)
            return 1
    _write_progress(cfg.state_dir, model=chosen[-1].id, name=chosen[-1].name, state="done")
    return 0


def manage_agent(cfg: Config, install: bool, run=None, agents_dir: Path | None = None, uid: int | None = None) -> int:
    run = run or subprocess.run
    agents_dir = agents_dir or default_agents_dir()
    uid = default_uid() if uid is None else uid
    if not install:
        uninstall_agent(agents_dir, uid, run)
        return 0
    uv = find_tool("uv")
    if not uv:
        print("uv tidak ditemukan — pasang dulu: brew install uv", file=sys.stderr)
        return 1
    project = Path(__file__).resolve().parents[2]
    in_bundle = any(part.endswith(".app") for part in project.parts)
    helpers = bundled_helpers_dir()
    log = Path.home() / "Library/Logs/MeetRecorder/worker.log"
    try:
        plist = install_agent(uv, project, cfg.state_dir / "venv" if in_bundle else None, agents_dir, log, uid, run,
                              edition=cfg.edition, helpers_dir=helpers)
    except RuntimeError as exc:
        print(str(exc), file=sys.stderr)
        return 1
    print(plist)
    return 0
