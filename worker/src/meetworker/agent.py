"""The background worker as a launchd agent, written with this user's paths (no hand-edited plist)."""

import os
import plistlib
import subprocess
from pathlib import Path
from typing import Callable

Run = Callable[..., subprocess.CompletedProcess]
LABEL = "com.meetrecorder.worker"
TOOL_PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"


def _launchctl(run: Run, *args: str) -> subprocess.CompletedProcess:
    return run(["launchctl", *args], capture_output=True, text=True, timeout=30)


def install_agent(uv: str, project: Path, venv: Path | None, agents_dir: Path, log: Path, uid: int,
                  run: Run = subprocess.run, edition: str = "full", helpers_dir: Path | None = None) -> Path:
    path = f"{helpers_dir}:{TOOL_PATH}" if helpers_dir else TOOL_PATH
    env = {"PATH": path}
    if helpers_dir:
        env["MEETREC_HELPERS_DIR"] = str(helpers_dir)
    if edition != "full":
        env["MEETREC_EDITION"] = edition                   # the background worker must behave like the app
    if venv:
        env["UV_PROJECT_ENVIRONMENT"] = str(venv)       # a worker inside the app must not build its venv there
    agents_dir.mkdir(parents=True, exist_ok=True)
    log.parent.mkdir(parents=True, exist_ok=True)
    plist = agents_dir / f"{LABEL}.plist"
    plist.write_bytes(plistlib.dumps({
        "Label": LABEL,
        "ProgramArguments": [uv, "run", "--quiet", "--project", str(project), "meetworker", "run-once"],
        "StartInterval": 60, "RunAtLoad": True, "Nice": 10, "LowPriorityIO": True,
        "EnvironmentVariables": env, "StandardOutPath": str(log), "StandardErrorPath": str(log)}))
    _launchctl(run, "bootout", f"gui/{uid}/{LABEL}")        # replace a loaded copy; "not loaded" is fine
    result = _launchctl(run, "bootstrap", f"gui/{uid}", str(plist))
    if result.returncode != 0:
        raise RuntimeError(f"launchctl bootstrap gagal: {(result.stderr or result.stdout).strip()[:200]}")
    return plist


def uninstall_agent(agents_dir: Path, uid: int, run: Run = subprocess.run) -> None:
    _launchctl(run, "bootout", f"gui/{uid}/{LABEL}")
    (agents_dir / f"{LABEL}.plist").unlink(missing_ok=True)


def _runs_worker(plist_path: Path) -> str | None:
    """Label of a launch agent that runs `meetworker run-once` (also one set up by hand), else None."""
    try:
        data = plistlib.loads(plist_path.read_bytes())
    except (OSError, plistlib.InvalidFileException, ValueError):
        return None
    args = " ".join(str(a) for a in data.get("ProgramArguments", []))
    return str(data.get("Label") or plist_path.stem) if "meetworker" in args and "run-once" in args else None


def agent_status(agents_dir: Path, uid: int, run: Run = subprocess.run) -> dict:
    labels = [LABEL]
    if agents_dir.is_dir():
        labels += [label for plist in sorted(agents_dir.glob("*.plist")) if (label := _runs_worker(plist)) and label != LABEL]
    for label in labels:
        if (agents_dir / f"{label}.plist").exists() or any(_runs_worker(p) == label for p in agents_dir.glob("*.plist")):
            loaded = _launchctl(run, "print", f"gui/{uid}/{label}").returncode == 0
            return {"installed": True, "loaded": loaded, "label": label}
    return {"installed": False, "loaded": False, "label": LABEL}


def default_agents_dir() -> Path:
    return Path.home() / "Library/LaunchAgents"


def default_uid() -> int:
    return os.getuid()
