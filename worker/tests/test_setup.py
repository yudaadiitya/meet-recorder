import dataclasses
import json
import stat

from test_agent import Launchctl

from meetworker.cli import main
from meetworker.config import default_config
from meetworker.models import MODELS
from meetworker.settings import Settings, save_settings
from meetworker.setup import setup_status


def tool(dir_, name):
    path = dir_ / name
    path.write_text("#!/bin/sh\n")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


def items(report):
    return {i["id"]: i for i in report["items"]}


def test_a_fresh_mac_needs_homebrew_tools_models_and_a_name(tmp_path):
    empty = tmp_path / "bin"
    empty.mkdir()
    cfg = default_config(state_dir=tmp_path / "state", tool_dirs=[empty])
    report = setup_status(cfg, tool_dirs=[empty], agents_dir=tmp_path / "agents", uid=1, run=Launchctl())
    by_id = items(report)
    assert report["ready"] is False and report["schema"] == "meetrec.setup.v1"
    assert {k for k, v in by_id.items() if v["required"] and v["state"] != "ok"} == {
        "homebrew", "ffmpeg", "whisper-cli", "model-whisper", "profile"}
    assert by_id["ffmpeg"]["action"] == {"kind": "terminal", "label": "Pasang", "command": "brew install ffmpeg"}
    assert by_id["whisper-cli"]["action"]["command"] == "brew install whisper-cpp"
    assert by_id["claude"]["action"]["command"] == "brew install node && npm install -g @anthropic-ai/claude-code"
    assert by_id["lark-cli"]["required"] is False and by_id["model-vad"]["required"] is False
    assert by_id["model-whisper"]["action"] == {"kind": "worker", "label": "Unduh", "worker_args": ["models-download", "--only", "whisper"]}
    assert by_id["agent"]["action"]["worker_args"] == ["agent-install"] and by_id["profile"]["action"]["kind"] == "profile"


def test_everything_in_place_is_ready(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    for name in ("ffmpeg", "whisper-cli", "claude", "lark-cli", "gws", "npm", "brew"):
        tool(bin_dir, name)
    state = tmp_path / "state"
    save_settings(state, Settings(user_name="Budi", models_dir=tmp_path / "models"))
    for model in MODELS:                                           # right-sized stand-ins count as installed
        target = tmp_path / "models" / model.path
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("wb") as handle:
            handle.truncate(model.size)
    cfg = default_config(state_dir=state, tool_dirs=[bin_dir])
    report = setup_status(cfg, tool_dirs=[bin_dir], agents_dir=tmp_path / "agents", uid=1, run=Launchctl())
    assert all(i["state"] == "ok" for i in report["items"] if i["id"] != "agent")
    assert report["ready"] is True and items(report)["agent"]["state"] == "missing"


def test_interrupted_download_is_offered_for_resume(tmp_path):
    cfg = default_config(state_dir=tmp_path / "state", tool_dirs=[])
    part = cfg.whisper_model.with_name(cfg.whisper_model.name + ".part")
    part.parent.mkdir(parents=True)
    part.write_bytes(b"x" * 3_000_000)
    report = setup_status(cfg, tool_dirs=[], agents_dir=tmp_path / "agents", uid=1, run=Launchctl())
    whisper = items(report)["model-whisper"]
    assert "Terputus" in whisper["detail"] and whisper["action"]["label"] == "Lanjutkan"


def test_setup_status_cli_writes_the_file(tmp_path, capsys, monkeypatch):
    cfg = default_config(state_dir=tmp_path / "state", tool_dirs=[])
    import meetworker.setup as setup_module

    monkeypatch.setattr(setup_module, "default_agents_dir", lambda: tmp_path / "agents")
    monkeypatch.setattr(setup_module, "default_uid", lambda: 1)
    monkeypatch.setattr(setup_module.subprocess, "run", Launchctl())
    assert main(["setup-status"], cfg=dataclasses.replace(cfg)) == 0
    printed = json.loads(capsys.readouterr().out)
    assert json.loads((cfg.state_dir / "setup.json").read_text()) == printed
