import dataclasses
import json
import stat

from meetworker.cli import main
from meetworker.config import default_config
from meetworker.lark import LarkConfig
from meetworker.settings import Settings, find_tool, load_settings, resolve_user_name, save_settings, volume_of


def test_defaults_when_nothing_is_configured(tmp_path):
    cfg = default_config(state_dir=tmp_path / "state", tool_dirs=[])
    assert cfg.internal_sessions == tmp_path / "state/sessions"
    assert cfg.ssd_sessions is None and cfg.ssd_volume is None
    assert cfg.session_roots == (tmp_path / "state/sessions",)
    assert cfg.whisper_model == tmp_path / "state/models/ggml-large-v3-turbo.bin"
    assert cfg.retention_days == 30 and cfg.user_name is None
    assert cfg.ffmpeg == "/opt/homebrew/bin/ffmpeg"            # not installed: the usual Homebrew path


def test_settings_file_drives_paths_name_and_retention(tmp_path):
    state = tmp_path / "state"
    save_settings(state, Settings(user_name="Budi", external_sessions_dir=tmp_path / "Volumes/Disk/MeetRecorder/sessions",
                                  models_dir=tmp_path / "models", retention_days=7))
    cfg = default_config(state_dir=state, tool_dirs=[])
    assert cfg.user_name == "Budi" and cfg.retention_days == 7
    assert cfg.ssd_sessions == tmp_path / "Volumes/Disk/MeetRecorder/sessions"
    assert cfg.session_roots == (cfg.ssd_sessions, cfg.internal_sessions)
    assert cfg.whisper_model == tmp_path / "models/ggml-large-v3-turbo.bin"
    assert load_settings(state).detect_apps == ("arc", "lark")


def test_broken_settings_file_falls_back_to_defaults(tmp_path):
    state = tmp_path / "state"
    state.mkdir()
    for body in ("{rusak", '{"schema": "other"}', '{"retention_days": "tujuh"}'):
        (state / "settings.json").write_text(body)
        assert load_settings(state) == Settings()


def test_external_volume_is_the_mount_point_under_volumes():
    from pathlib import Path

    assert volume_of(Path("/Volumes/ExternalDisk/MeetRecorder/sessions")) == Path("/Volumes/ExternalDisk")
    assert volume_of(Path("/Users/x/Backup/sessions")) == Path("/Users/x/Backup")


def test_tools_are_found_outside_the_default_path(tmp_path):
    bin_dir = tmp_path / "npm-global/bin"
    bin_dir.mkdir(parents=True)
    tool = bin_dir / "lark-cli"
    tool.write_text("#!/bin/sh\n")
    tool.chmod(tool.stat().st_mode | stat.S_IXUSR)
    assert find_tool("lark-cli", [bin_dir]) == str(tool)
    assert find_tool("nope", [bin_dir]) is None
    cfg = default_config(state_dir=tmp_path / "state", tool_dirs=[bin_dir])
    assert cfg.lark_bin == str(tool) and cfg.gws_bin == "/opt/homebrew/bin/gws"


def test_vocabulary_is_per_user_and_seeded_once(tmp_path):
    state = tmp_path / "state"
    cfg = default_config(state_dir=state, tool_dirs=[])
    assert cfg.vocabulary_file == state / "vocabulary.txt" and cfg.vocabulary_file.exists()
    cfg.vocabulary_file.write_text("IstilahSaya\n")
    again = default_config(state_dir=state, tool_dirs=[])
    assert again.vocabulary_file.read_text() == "IstilahSaya\n"      # never overwritten


def test_user_name_prefers_settings_then_lark_json():
    lark = LarkConfig("c", "g", "h", "H", "a", "Dari Lark")
    assert resolve_user_name("Budi", lark) == "Budi"
    assert resolve_user_name(None, lark) == "Dari Lark"
    assert resolve_user_name(None, None) == "pemilik rekaman"


def test_settings_cli_shows_and_updates(tmp_path, capsys):
    cfg = default_config(state_dir=tmp_path / "state", tool_dirs=[])
    assert main(["settings-set", "--user-name", "Sari", "--retention-days", "14"], cfg=cfg) == 0
    capsys.readouterr()
    assert main(["settings-show"], cfg=cfg) == 0
    shown = json.loads(capsys.readouterr().out)
    assert shown["user_name"] == "Sari" and shown["retention_days"] == 14 and shown["schema"] == "meetrec.settings.v1"
    assert main(["settings-set", "--worker-dir", "/dev/worker"], cfg=cfg) == 0
    assert str(load_settings(cfg.state_dir).worker_dir) == "/dev/worker"
    assert main(["settings-set", "--retention-days", "20"], cfg=cfg) == 0
    assert str(load_settings(cfg.state_dir).worker_dir) == "/dev/worker"      # untouched keys survive a rewrite
    assert main(["settings-set", "--external-sessions-dir", ""], cfg=cfg) == 0
    assert load_settings(cfg.state_dir).external_sessions_dir is None


def test_run_once_without_an_external_disk(cfg):
    from meetworker.cli import run_once

    assert run_once(dataclasses.replace(cfg, ssd_sessions=None, ssd_volume=None)) == 0




def test_detect_apps_can_be_set_and_cleared(tmp_path, capsys):
    cfg = default_config(state_dir=tmp_path / "state", tool_dirs=[])
    assert main(["settings-set", "--detect-apps", "arc, chrome,zoom"], cfg=cfg) == 0
    assert load_settings(cfg.state_dir).detect_apps == ("arc", "chrome", "zoom")
    assert main(["settings-set", "--detect-apps", ""], cfg=cfg) == 0
    assert load_settings(cfg.state_dir).detect_apps == ()


def test_now_meeting_names_the_event_happening_now(tmp_path, monkeypatch):
    import meetworker.cli as cli
    from meetworker.calendar_context import MeetingContext

    cfg = default_config(state_dir=tmp_path / "state", tool_dirs=[])
    seen = {}

    def fake_fetch(config, started, ended, app, run=None):
        seen["app"] = app
        return MeetingContext("Weekly Stand-up", ("Budi", "Sari"), (), "google")

    monkeypatch.setattr(cli, "fetch_context", fake_fetch)
    assert main(["now-meeting", "--app", "arc"], cfg=cfg) == 0
    assert seen["app"] == "arc"
    assert json.loads((cfg.state_dir / "now-meeting.json").read_text()) == {"title": "Weekly Stand-up", "attendees": 2}
    monkeypatch.setattr(cli, "fetch_context", lambda *a, **kw: None)
    assert main(["now-meeting", "--app", "arc"], cfg=cfg) == 0
    assert json.loads((cfg.state_dir / "now-meeting.json").read_text()) == {"title": None, "attendees": 0}   # never a stale title


def test_choosing_meeting_apps_marks_them_confirmed(tmp_path):
    cfg = default_config(state_dir=tmp_path / "state", tool_dirs=[])
    assert load_settings(cfg.state_dir).detect_confirmed is False
    assert main(["settings-set", "--user-name", "Sari"], cfg=cfg) == 0
    assert load_settings(cfg.state_dir).detect_confirmed is False          # other settings don't confirm the apps
    assert main(["settings-set", "--detect-apps", "chrome,com.vivaldi.Vivaldi"], cfg=cfg) == 0
    settings = load_settings(cfg.state_dir)
    assert settings.detect_confirmed and settings.detect_apps == ("chrome", "com.vivaldi.Vivaldi")
