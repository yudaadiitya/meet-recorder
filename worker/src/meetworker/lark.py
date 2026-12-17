"""Lark settings + a thin `lark-cli` wrapper (always `--as user`: messages and docs are the user's own)."""

import json
import subprocess
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Callable

Run = Callable[..., subprocess.CompletedProcess]


@dataclass(frozen=True)
class LarkConfig:
    chat_id: str              # group that receives the Hermes mention ("testing")
    chat_name: str
    hermes_open_id: str       # Hermes bot as seen by this app ("nama bot Hermes")
    hermes_name: str
    hermes_app_id: str        # sender id of Hermes replies (sender.id_type == app_id)
    user_name: str            # who "Saya" is in transcripts and prompts
    folder_token: str | None = None  # None = root of My Space (folder needs the drive:drive scope)


def config_path(state_dir: Path) -> Path:
    return state_dir / "lark.json"


def load_lark_config(state_dir: Path) -> LarkConfig | None:
    path = config_path(state_dir)
    if not path.exists():
        return None
    return LarkConfig(**json.loads(path.read_text(encoding="utf-8")))


def save_lark_config(state_dir: Path, config: LarkConfig) -> None:
    state_dir.mkdir(parents=True, exist_ok=True)
    config_path(state_dir).write_text(json.dumps(asdict(config), ensure_ascii=False, indent=2), encoding="utf-8")


class LarkError(RuntimeError):
    pass


def parse_output(stdout: str) -> dict:
    """lark-cli prints progress lines before the JSON object. Shortcut commands (`+create`, `+messages-send`)
    answer `{"ok": …, "data"}`; generic API commands answer the raw `{"code": 0, "msg", "data"}`."""
    start = stdout.find("{")
    if start < 0:
        raise LarkError(f"no JSON in lark-cli output: {stdout[:200]!r}")
    data = json.loads(stdout[start:])
    if "ok" in data:
        if not data["ok"]:
            error = data.get("error") or {}
            missing = [v.get("subject") for v in (error.get("detail") or {}).get("permission_violations") or [] if v.get("subject")]
            if missing:
                raise LarkError(f"izin Lark kurang: {', '.join(missing)} ({error.get('code')})")
            raise LarkError(error.get("message") or json.dumps(data)[:300])
    elif data.get("code") != 0:
        raise LarkError(f"{data.get('code')}: {data.get('msg')}")
    return data.get("data") or {}


def lark(cfg_bin: str, args: list[str], run: Run = subprocess.run, stdin: str | None = None,
         cwd: Path | None = None) -> dict:
    out = run([cfg_bin, *args], input=stdin, capture_output=True, text=True, timeout=120, cwd=cwd)
    # Failures are printed as JSON on stderr with an empty stdout.
    return parse_output(out.stdout if "{" in (out.stdout or "") else (out.stderr or ""))
