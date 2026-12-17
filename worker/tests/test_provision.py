import dataclasses
import hashlib
import json

from test_agent import Launchctl
from test_models import Server

from meetworker.config import default_config
from meetworker.models import Model
from meetworker.provision import download_models, manage_agent


def test_download_models_writes_progress_until_done_and_reports_errors(tmp_path):
    payload = b"model-bytes" * 5000
    srv = Server({"/m.bin": payload})
    try:
        cfg = default_config(state_dir=tmp_path / "state", tool_dirs=[])
        cfg = dataclasses.replace(cfg, whisper_model=tmp_path / "models/ggml-large-v3-turbo.bin")
        good = Model("whisper", "whisper", "Whisper", srv.base + "/m.bin", "m.bin", len(payload), hashlib.sha256(payload).hexdigest())
        assert download_models(cfg, "whisper", catalog=[good]) == 0
        assert (tmp_path / "models/m.bin").read_bytes() == payload
        assert json.loads((cfg.state_dir / "models-progress.json").read_text())["state"] == "done"
        bad = dataclasses.replace(good, id="vad", group="vad", path="bad.bin", sha256="0" * 64)
        assert download_models(cfg, "vad", catalog=[bad]) == 1
        progress = json.loads((cfg.state_dir / "models-progress.json").read_text())
        assert progress["state"] == "error" and "checksum" in progress["error"]
        assert download_models(cfg, "nope", catalog=[good]) == 2
    finally:
        srv.close()


def test_agent_install_uses_this_checkout_and_reports_missing_uv(tmp_path, monkeypatch):
    cfg = default_config(state_dir=tmp_path / "state", tool_dirs=[])
    run = Launchctl()
    import meetworker.provision as provision

    monkeypatch.setattr(provision, "find_tool", lambda name, dirs=None: "/opt/homebrew/bin/uv")
    monkeypatch.setattr(provision.Path, "home", classmethod(lambda cls: tmp_path))
    assert manage_agent(cfg, True, run=run, agents_dir=tmp_path / "agents", uid=501) == 0
    assert (tmp_path / "agents/com.meetrecorder.worker.plist").exists()
    assert manage_agent(cfg, False, run=run, agents_dir=tmp_path / "agents", uid=501) == 0
    assert not (tmp_path / "agents/com.meetrecorder.worker.plist").exists()
    monkeypatch.setattr(provision, "find_tool", lambda name, dirs=None: None)
    assert manage_agent(cfg, True, run=run, agents_dir=tmp_path / "agents", uid=501) == 1
