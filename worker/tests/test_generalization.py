import io
import json
import stat
import urllib.error
from dataclasses import replace
from datetime import datetime, timezone
from pathlib import Path

from conftest import write_meta
from test_agent import Launchctl

from meetworker import assist
from meetworker.agenda import build_agenda
from meetworker.agent import install_agent
from meetworker.calendar_context import APPLE_CALENDAR_FILENAME, APPLE_CALENDAR_SCHEMA, fetch_context
from meetworker.cli import main
from meetworker.config import default_config
from meetworker.connections import check_openai_compat
from meetworker.settings import Settings, find_tool, load_settings, save_settings
from meetworker.setup import setup_status
from meetworker.summarize import Engine, summarize_session
from meetworker.transcribe import build_prompt


class _FakeResponse:
    def __init__(self, payload: dict):
        self._data = json.dumps(payload).encode("utf-8")

    def read(self):
        return self._data

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


def test_openai_compat_summarizes_falls_back_from_json_schema_and_restores_redaction(tmp_path):
    session = write_meta(tmp_path, "2026-10-19T09-00-00_arc")
    (session / "transcript.json").write_text(json.dumps({
        "title": "Demo Klien",
        "segments": [{"start": 0.0, "end": 5.0, "text": "Hubungi budi@klien.co.id soal PT Sinar Maju", "speaker": "Peserta 1"}],
    }), encoding="utf-8")

    requests_seen = []

    def fake_opener(req, timeout=None):
        body = json.loads(req.data.decode("utf-8"))
        requests_seen.append((req.full_url, dict(req.header_items()), body))
        if len(requests_seen) == 1:
            # Simulate a local Ollama model that rejects json_schema with HTTP 400
            raise urllib.error.HTTPError(req.full_url, 400, "Bad Request", {}, io.BytesIO(b"json_schema unsupported"))
        content = "```json\n" + json.dumps({
            "title": "Follow-up [RAHASIA_1]",
            "summary": ["Kontak [EMAIL_1] untuk [RAHASIA_1]."],
            "summary_at": ["00:00:00"],
            "chapters": [{"title": "Kontak [RAHASIA_1]", "start": "00:00:00", "end": "00:00:05", "summary": "Diskusi awal."}],
            "decisions": [],
            "action_items": [],
        }) + "\n```"
        return _FakeResponse({"choices": [{"message": {"content": content}}]})

    engine = Engine(
        kind="openai_compat",
        openai_base_url="http://localhost:11434/v1/",
        openai_model="qwen2.5:14b",
        openai_api_key=lambda: None,
        openai_opener=fake_opener,
    )
    record = summarize_session(session, "claude", "Andi", tmp_path / "w", engine=engine,
                               redact=True, secret_words=["PT Sinar Maju"])
    assert record["status"] == "ok"
    assert record["model"] == "qwen2.5:14b"
    assert record["title"] == "Follow-up PT Sinar Maju"
    assert record["summary"] == ["Kontak budi@klien.co.id untuk PT Sinar Maju."]
    assert record["chapters"][0]["title"] == "Kontak PT Sinar Maju"
    assert len(requests_seen) == 2
    assert requests_seen[0][0] == "http://localhost:11434/v1/chat/completions"
    assert requests_seen[0][2]["response_format"]["type"] == "json_schema"
    assert requests_seen[1][2]["response_format"]["type"] == "json_object"
    assert "Authorization" not in requests_seen[0][1]


def test_openai_compat_auth_error_and_ask(cfg):
    d = write_meta(cfg.internal_sessions, "2026-12-10T09-00-00_arc",
                   started_at="2026-12-10T02:00:00Z", ended_at="2026-12-10T02:30:00Z")
    (d / "transcript.json").write_text(json.dumps({
        "title": "Sync", "segments": [{"start": 1.0, "end": 4.0, "text": "Rilis Jumat", "speaker": "Saya"}],
    }), encoding="utf-8")

    def ok_opener(req, timeout=None):
        assert req.get_header("Authorization") == "Bearer sk-test"
        return _FakeResponse({"choices": [{"message": {"content": json.dumps({
            "answer": "Rilis dijadwalkan hari Jumat.",
            "sources": [{"meeting_id": "2026-12-10T09-00-00_arc", "note": "jadwal rilis"}],
        })}}]})

    eng = Engine(kind="openai_compat", openai_base_url="https://api.openai.com/v1", openai_model="gpt-4o-mini",
                 openai_api_key=lambda: "sk-test", openai_opener=ok_opener)
    out = assist.ask(cfg.session_roots, "kapan rilis?", eng, "Andi", cfg.state_dir / "w",
                     now=datetime(2026, 12, 15, tzinfo=timezone.utc))
    assert out["ok"] and "Jumat" in out["answer"]

    def bad_auth(req, timeout=None):
        raise urllib.error.HTTPError(req.full_url, 401, "Unauthorized", {}, io.BytesIO(b"bad key"))

    bad_eng = replace(eng, openai_opener=bad_auth)
    fail = assist.ask(cfg.session_roots, "kapan rilis?", bad_eng, "Andi", cfg.state_dir / "w",
                      now=datetime(2026, 12, 15, tzinfo=timezone.utc))
    assert not fail["ok"] and fail["status"] == "auth_expired"


def test_check_openai_compat_connection_probe(cfg):
    cfg_o = replace(cfg, summary_engine="openai_compat", openai_base_url="http://localhost:11434/v1", openai_model="llama3.1")
    ok = check_openai_compat(cfg_o, None, opener=lambda req, timeout=None: _FakeResponse({"data": [{"id": "llama3.1:latest"}]}))
    assert ok["state"] == "ok" and "llama3.1" in ok["account"]

    missing_model = check_openai_compat(cfg_o, None, opener=lambda req, timeout=None: _FakeResponse({"data": [{"id": "mistral"}]}))
    assert missing_model["state"] == "warning" and "llama3.1" in missing_model["detail"]

    def auth_fail(req, timeout=None):
        raise urllib.error.HTTPError(req.full_url, 401, "Unauthorized", {}, io.BytesIO(b""))

    assert check_openai_compat(cfg_o, "bad", opener=auth_fail)["state"] == "needs_login"


def test_stt_language_defaults_per_edition_and_prompt_neutral_on_auto(tmp_path, monkeypatch):
    state = tmp_path / "state"
    monkeypatch.setenv("MEETREC_EDITION", "personal")
    cfg_personal = default_config(state_dir=state, tool_dirs=[])
    assert cfg_personal.language == "auto"
    assert cfg_personal.prompt == ""
    assert build_prompt("", ["Kubernetes", "GraphQL"]) == "Kubernetes, GraphQL"

    monkeypatch.setenv("MEETREC_EDITION", "full")
    cfg_full = default_config(state_dir=state, tool_dirs=[])
    assert cfg_full.language == "id"
    assert "rapat kerja" in cfg_full.prompt

    # Explicit user choice via CLI settings-set overrides edition default
    assert main(["settings-set", "--stt-language", "en", "--summary-engine", "openai_compat",
                 "--openai-base-url", "http://localhost:1234/v1", "--openai-model", "qwen2.5"], cfg=cfg_personal) == 0
    saved = load_settings(state)
    assert saved.stt_language == "en"
    assert saved.summary_engine == "openai_compat"
    assert saved.openai_base_url == "http://localhost:1234/v1"
    assert saved.openai_model == "qwen2.5"
    cfg_en = default_config(state_dir=state, tool_dirs=[])
    assert cfg_en.language == "en"
    assert "today's meeting" in cfg_en.prompt


def test_apple_calendar_context_and_agenda_without_clis(cfg):
    cfg_p = replace(cfg, edition="personal")
    cfg_p.state_dir.mkdir(parents=True, exist_ok=True)
    (cfg_p.state_dir / APPLE_CALENDAR_FILENAME).write_text(json.dumps({
        "schema": APPLE_CALENDAR_SCHEMA,
        "generated_at": "2026-12-15T08:00:00+07:00",
        "events": [
            {
                "title": "Design Sync",
                "start": "2026-12-15T09:00:00+07:00",
                "end": "2026-12-15T10:00:00+07:00",
                "has_video": True,
                "attendees": ["Rina", "Dimas"],
            },
        ],
    }), encoding="utf-8")

    def missing_cli(cmd, **kw):
        raise FileNotFoundError(cmd[0])

    ctx = fetch_context(cfg_p, datetime.fromisoformat("2026-12-15T09:05:00+07:00"),
                        datetime.fromisoformat("2026-12-15T09:45:00+07:00"), "chrome", run=missing_cli)
    assert ctx is not None
    assert ctx.title == "Design Sync" and ctx.source == "apple" and ctx.attendees == ("Rina", "Dimas")

    agenda = build_agenda(cfg_p, datetime.fromisoformat("2026-12-15T00:00:00+07:00"), 2, run=missing_cli)
    assert [e["title"] for e in agenda["events"]] == ["Design Sync"]
    assert agenda["events"][0]["source"] == "apple"
    assert agenda["errors"] == []   # missing optional CLIs do not spam errors when Apple Calendar works


def test_bundled_helpers_remove_homebrew_requirement_in_personal_edition(tmp_path, monkeypatch):
    helpers = tmp_path / "MeetRecorder.app/Contents/Helpers"
    helpers.mkdir(parents=True)
    for name in ("ffmpeg", "whisper-cli", "uv"):
        p = helpers / name
        p.write_text("#!/bin/sh\n")
        p.chmod(p.stat().st_mode | stat.S_IXUSR)

    monkeypatch.setenv("MEETREC_HELPERS_DIR", str(helpers))
    assert find_tool("ffmpeg") == str(helpers / "ffmpeg")
    assert find_tool("whisper-cli") == str(helpers / "whisper-cli")

    state = tmp_path / "state"
    save_settings(state, Settings(user_name="Alex"))
    monkeypatch.setenv("MEETREC_EDITION", "personal")
    cfg = default_config(state_dir=state, tool_dirs=[helpers])
    report = setup_status(cfg, tool_dirs=[helpers], agents_dir=tmp_path / "agents", uid=1, run=Launchctl())
    by_id = {i["id"]: i for i in report["items"]}
    assert "homebrew" not in by_id
    assert "lark-cli" not in by_id and "gws" not in by_id
    assert by_id["ffmpeg"]["state"] == "ok" and "di dalam aplikasi" in by_id["ffmpeg"]["detail"]
    assert by_id["whisper-cli"]["state"] == "ok"

    plist = install_agent(str(helpers / "uv"), tmp_path / "worker", state / "venv", tmp_path / "agents",
                          tmp_path / "worker.log", 1, run=Launchctl(), edition="personal", helpers_dir=helpers)
    import plistlib
    loaded = plistlib.loads(plist.read_bytes())
    assert loaded["EnvironmentVariables"]["MEETREC_HELPERS_DIR"] == str(helpers)
    assert loaded["EnvironmentVariables"]["PATH"].startswith(str(helpers) + ":")
