import pytest
import json
import subprocess
from pathlib import Path

from conftest import write_meta

from meetworker.annotations import Annotations, save_annotations
from meetworker.lark import LarkConfig
from meetworker.segments import Segment
from meetworker.session import load_meta
from meetworker.summarize import (SCHEMA, claude_cmd, interpret, load_summary, schema_for, summarize_session,
                                  transcript_for_prompt)

FIX = Path(__file__).parent / "fixtures" / "lark"
CONFIG = LarkConfig(chat_id="oc_example_chat", chat_name="testing",
                    hermes_open_id="ou_example_bot", hermes_name="Bot Assistant",
                    hermes_app_id="cli_example_app", user_name="Alex Morgan")

TRANSCRIPT = {
    "schema": "meetrec.transcript.v1", "session_id": "s", "title": "Sprint Review", "attendees": ["Budi", "Sari"],
    "calendar_source": "google", "app": "lark", "visibility": "tim",
    "started_at": "2026-10-01T02:30:00+00:00", "ended_at": "2026-10-01T03:15:00+00:00",
    "segments": [
        {"id": 0, "start": 5.0, "end": 9.0, "text": "Budi tolong deploy ke staging hari Jumat ya.", "speaker": "Peserta 1"},
        {"id": 1, "start": 10.0, "end": 12.0, "text": "Siap, saya cek servernya.", "speaker": "Saya"},
    ],
}

SUMMARY_FIELDS = {
    "title": "Sprint review",
    "summary": ["Membahas deploy staging."],
    "decisions": ["Deploy sebelum demo."],
    "action_items": [
        {"id": "A1", "title": "Deploy ke staging", "description": "Sebelum demo", "mentioned_owner": "Budi",
         "due": "2026-10-02", "target": "sprint", "priority": None, "confidence": 0.9,
         "evidence": {"quote": "tolong deploy ke staging", "at": "00:00:05"}},
        {"id": "A2", "title": "Cek server", "description": "", "mentioned_owner": None, "due": None,
         "target": "pribadi", "priority": None, "confidence": 0.6, "evidence": {"quote": "saya cek servernya", "at": "00:00:10"}},
    ],
}


def make_session(cfg, sid="2026-10-01T09-30-00_lark", visibility="tim"):
    session = write_meta(cfg.ssd_sessions, sid, visibility=visibility)
    data = dict(TRANSCRIPT, session_id=sid, visibility=visibility)
    (session / "transcript.json").write_text(json.dumps(data))
    return session


def claude_ok(fields=SUMMARY_FIELDS):
    return json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": "",
                       "structured_output": fields})


def test_prompt_states_who_saya_is_and_meeting_date(cfg):
    session = make_session(cfg)
    text = transcript_for_prompt(load_meta(session), [Segment(5, 9, "Halo.", "Raka")], TRANSCRIPT)
    assert "Tanggal rapat: 2026-10-01" in text and "Undangan: Budi, Sari" in text
    assert "[00:00:05] Raka: Halo." in text
    cmd = claude_cmd("claude", "Alex Morgan")
    assert cmd[cmd.index("--model") + 1] == "claude-sonnet-5-5"
    system = cmd[cmd.index("--system-prompt") + 1]
    assert "Alex Morgan" in system and "belum tentu pembicara" in system
    assert cmd[cmd.index("--tools") + 1] == "" and "--strict-mcp-config" in cmd


def test_interpret_ok_auth_and_garbage():
    assert interpret(claude_ok())[0] == "ok"
    expired = json.dumps({"is_error": True, "result": 'Failed to authenticate. API Error: 401 {"type":"error"}'})
    assert interpret(expired)[0] == "auth_expired"
    assert interpret(json.dumps({"is_error": False, "structured_output": {"title": "x"}}))[0] == "failed"
    assert interpret("not json")[0] == "failed"


def test_summarize_uses_corrected_transcript_and_writes_summary(cfg, tmp_path):
    session = make_session(cfg)
    save_annotations(session, Annotations(speakers={"Peserta 1": "Raka"}))
    seen = {}

    def run(cmd, input=None, capture_output=True, text=True, timeout=None, cwd=None):
        seen.update(input=input, cwd=cwd)
        return subprocess.CompletedProcess(cmd, 0, stdout=claude_ok(), stderr="")

    record = summarize_session(session, "claude", CONFIG.user_name, tmp_path / "work", run=run)
    assert "Raka: Budi tolong deploy" in seen["input"] and seen["cwd"] == tmp_path / "work"
    assert record["status"] == "ok" and record["model"] == "claude-sonnet-5-5"
    saved = load_summary(session)
    assert saved["action_items"][0]["include"] is True and saved["title"] == "Sprint review"


def test_summarize_failure_is_recorded_not_raised(cfg, tmp_path):
    session = make_session(cfg)

    def run(cmd, **kw):
        raise subprocess.TimeoutExpired(cmd, 600)

    record = summarize_session(session, "claude", CONFIG.user_name, tmp_path, run=run)
    assert record["status"] == "failed" and "TimeoutExpired" in record["error"]
    assert load_summary(session)["status"] == "failed"


def test_strict_schema_closes_every_object_and_requires_every_field():
    from meetworker.summarize import strict_schema

    s = strict_schema(schema_for(["Next", "Blocker"]))
    item = s["properties"]["action_items"]["items"]
    assert s["additionalProperties"] is False and item["additionalProperties"] is False
    assert set(item["required"]) == set(item["properties"])            # optional fields are nullable instead
    assert item["properties"]["priority"]["type"] == ["string", "null"]
    assert item["properties"]["evidence"]["additionalProperties"] is False
    assert s["properties"]["doc_sections"]["items"]["properties"]["category"]["type"] == "string"
    assert "additionalProperties" not in SCHEMA                          # the Claude CLI schema is untouched


def test_codex_engine_reads_the_last_message_and_passes_a_strict_schema(tmp_path, monkeypatch):
    from meetworker.summarize import Engine, run_codex

    seen = {}
    fields = {"title": "Rapat", "summary": ["a"], "decisions": [], "action_items": []}

    def fake_run(cmd, **kw):
        seen["cmd"], seen["input"] = cmd, kw["input"]
        schema = json.loads(Path(cmd[cmd.index("--output-schema") + 1]).read_text())
        seen["strict"] = schema["additionalProperties"] is False
        Path(cmd[cmd.index("--output-last-message") + 1]).write_text(json.dumps(fields))
        return subprocess.CompletedProcess(cmd, 0, "", "")

    status, out, error = run_codex(Engine(kind="codex", codex_bin="/x/codex"), "SYSTEM", "TRANSKRIP", SCHEMA, tmp_path, fake_run)
    assert (status, out, error) == ("ok", fields, None)
    assert seen["cmd"][:2] == ["/x/codex", "exec"] and "--sandbox" in seen["cmd"] and seen["cmd"][-1] == "-"
    assert seen["input"].startswith("SYSTEM") and "TRANSKRIP" in seen["input"] and seen["strict"]


def test_codex_engine_reports_a_missing_login_as_auth_expired(tmp_path):
    from meetworker.summarize import Engine, run_codex

    def fake_run(cmd, **kw):
        return subprocess.CompletedProcess(cmd, 1, "", "Error: Not logged in. Run codex login")

    status, _, error = run_codex(Engine(kind="codex"), "S", "P", SCHEMA, tmp_path, fake_run)
    assert status == "auth_expired" and "Not logged in" in error


class _FakeBlock:
    def __init__(self, text):
        self.type, self.text = "text", text


class _FakeAPI:
    def __init__(self, response=None, error=None):
        self.calls, self.response, self.error = [], response, error
        self.beta = self
        self.messages = self

    def create(self, **kw):
        self.calls.append(kw)
        if self.error:
            raise self.error
        return self.response


def _response(text, stop="end_turn"):
    class R:
        stop_reason = stop
        content = [_FakeBlock(text)]
    return R()


def test_api_engine_sends_the_users_key_model_and_strict_schema():
    from meetworker.summarize import Engine, run_api

    fields = {"title": "Rapat", "summary": ["a"], "decisions": [], "action_items": []}
    fake, keys = _FakeAPI(_response(json.dumps(fields))), []
    engine = Engine(kind="api", api_model="claude-sonnet-5-5", api_key=lambda: "sk-ant-test-key-123456",
                    api_client=lambda key: keys.append(key) or fake)
    assert run_api(engine, "SYSTEM", "TRANSKRIP", SCHEMA) == ("ok", fields, None)
    call = fake.calls[0]
    assert keys == ["sk-ant-test-key-123456"] and call["model"] == "claude-sonnet-5-5" and call["system"] == "SYSTEM"
    assert call["output_config"]["format"]["schema"]["additionalProperties"] is False
    assert call["fallbacks"] == "default" and call["betas"] == ["server-side-fallback-2026-07-01"]


def test_api_engine_haiku_has_no_fallback_and_missing_key_is_auth_expired():
    from meetworker.summarize import Engine, run_api

    fields = {"title": "R", "summary": [], "decisions": [], "action_items": []}
    fake = _FakeAPI(_response(json.dumps(fields)))
    engine = Engine(kind="api", api_model="claude-haiku-5-5", api_key=lambda: "sk-ant-x" * 3, api_client=lambda k: fake)
    run_api(engine, "S", "P", SCHEMA)
    assert "fallbacks" not in fake.calls[0]
    assert run_api(Engine(kind="api"), "S", "P", SCHEMA)[0] == "auth_expired"


def test_api_engine_refusal_and_bad_key():
    import anthropic
    import httpx2 as httpx

    from meetworker.summarize import Engine, run_api

    refused = Engine(kind="api", api_key=lambda: "k", api_client=lambda k: _FakeAPI(_response("", stop="refusal")))
    assert run_api(refused, "S", "P", SCHEMA)[0] == "failed"
    request = httpx.Request("POST", "https://api.anthropic.com/v1/messages")
    bad = anthropic.AuthenticationError("invalid x-api-key", response=httpx.Response(401, request=request), body=None)
    rejected = Engine(kind="api", api_key=lambda: "k", api_client=lambda k: _FakeAPI(error=bad))
    assert run_api(rejected, "S", "P", SCHEMA)[0] == "auth_expired"


def test_template_is_picked_from_the_title_or_the_meetings_own_choice(tmp_path):
    from meetworker.templates import choose, set_choice, upsert

    state, session = tmp_path / "state", tmp_path / "s"
    session.mkdir()
    assert choose(state, session, "Daily Standup Tim Produk")[0].id == "standup"
    assert choose(state, session, "1:1 Rina x Andi")[0].id == "1on1"
    assert choose(state, session, "Ngobrol santai")[0].id == "umum"
    assert choose(state, session, "Redaily plan")[0].id == "umum"            # whole words only
    own = upsert(state, "Review desain", "- summary: per layar", ["desain", "daily"])
    assert choose(state, session, "Daily desain")[0].id == own.id            # own templates win
    set_choice(session, "klien")
    assert choose(state, session, "Daily Standup") == (choose(state, session, "x")[0], False)
    assert choose(state, session, "x")[0].id == "klien"
    set_choice(session, None)
    assert choose(state, session, "Daily Standup")[1] is True


def test_own_templates_cannot_replace_built_ins_and_get_unique_ids(tmp_path):
    from meetworker.templates import all_templates, remove, upsert

    a = upsert(tmp_path, "Weekly", "x", [])
    b = upsert(tmp_path, "Weekly", "y", [])
    assert (a.id, b.id) == ("weekly", "weekly-2")
    with pytest.raises(ValueError):
        upsert(tmp_path, "Standup saya", "z", [], template_id="standup")
    remove(tmp_path, "weekly")
    assert [t.id for t in all_templates(tmp_path) if not t.builtin] == ["weekly-2"]
    assert (tmp_path / "templates-all.json").exists()


def test_template_instructions_reach_the_prompt():
    from meetworker.summarize import system_prompt
    from meetworker.templates import BUILTIN

    standup = next(t for t in BUILTIN if t.id == "standup")
    assert "Jenis rapat: Daily standup" in system_prompt("Andi", template=standup)
    assert "Jenis rapat" not in system_prompt("Andi", template=BUILTIN[0])   # Umum adds nothing


def test_routine_meetings_keep_the_general_format_unless_chosen_by_hand(tmp_path):
    from meetworker.templates import choose, set_choice

    session = tmp_path / "s"
    session.mkdir()
    assert choose(tmp_path, session, "Daily standup", routine=True)[0].id == "umum"
    assert choose(tmp_path, session, "Sprint demo")[0].id == "umum"          # "demo" is not a client keyword
    set_choice(session, "standup")
    assert choose(tmp_path, session, "Daily standup", routine=True)[0].id == "standup"


def test_off_record_lines_are_not_sent_and_masked_data_comes_back(tmp_path):
    from meetworker.annotations import Anchor, Annotations, save_annotations
    from meetworker.summarize import SENT

    session = write_meta(tmp_path, "2026-10-19T09-00-00_lark")
    (session / "transcript.json").write_text(json.dumps({"title": "Klien", "segments": [
        {"start": 0.0, "end": 2.0, "text": "Email saya budi@klien.co.id", "speaker": "Peserta 1"},
        {"start": 2.0, "end": 4.0, "text": "Gaji Dimas naik bulan depan", "speaker": "Saya"},
        {"start": 4.0, "end": 6.0, "text": "PT Sinar Maju setuju kontrak", "speaker": "Peserta 1"}]}))
    save_annotations(session, Annotations(off_record=[Anchor(2.0, 4.0, "Gaji Dimas naik bulan depan")]))
    seen = {}

    def run(cmd, input, **kw):
        seen["input"] = input
        out = {"title": "Kontrak [RAHASIA_1]", "summary": ["[RAHASIA_1] setuju", "Kontak [EMAIL_1]"], "decisions": [],
               "action_items": []}
        return subprocess.CompletedProcess(cmd, 0, json.dumps({"structured_output": out}), "")

    record = summarize_session(session, "claude", "Andi", tmp_path / "w", run=run, redact=True,
                               secret_words=["PT Sinar Maju"])
    assert "Gaji" not in seen["input"] and "budi@" not in seen["input"] and "Sinar" not in seen["input"]
    assert record["summary"] == ["PT Sinar Maju setuju", "Kontak budi@klien.co.id"]
    assert record["title"] == "Kontrak PT Sinar Maju"
    assert record["privacy"] == {"redacted": 2, "by_kind": {"RAHASIA": 1, "EMAIL": 1}, "skipped_lines": 1, "masking": True}
    sent = json.loads((session / SENT).read_text())
    assert sent["prompt"] == seen["input"] and "[EMAIL_1]" in sent["prompt"]


def test_off_record_survives_saving_and_reanchoring(tmp_path):
    from meetworker.annotations import Anchor, Annotations, load_annotations, reanchor, save_annotations

    marks = [Anchor(2.0, 4.0, "rahasia")]
    save_annotations(tmp_path, Annotations(off_record=marks))
    loaded = load_annotations(tmp_path)
    assert loaded.off_record == marks and reanchor(loaded, []).off_record == marks


def test_every_engine_gets_the_masking_instruction(tmp_path):
    session = write_meta(tmp_path, "2026-10-19T09-00-00_lark")
    (session / "transcript.json").write_text(json.dumps({"title": "x", "segments": [
        {"start": 0.0, "end": 2.0, "text": "email budi@klien.co.id", "speaker": "Saya"}]}))
    seen = {}

    def run(cmd, input, **kw):
        seen["system"] = cmd[cmd.index("--system-prompt") + 1]
        return subprocess.CompletedProcess(cmd, 0, json.dumps({"structured_output": {
            "title": "t", "summary": [], "decisions": [], "action_items": []}}), "")

    summarize_session(session, "claude", "Andi", tmp_path / "w", run=run, redact=True)
    assert "tulis\npersis apa adanya" in seen["system"] or "persis apa adanya" in seen["system"]


def test_summary_points_keep_their_timestamps_only_when_they_line_up():
    from meetworker.summarize import validate

    base = {"title": "t", "summary": ["a", "b"], "decisions": [], "action_items": []}
    assert validate(dict(base, summary_at=["00:01:02", "00:10:00"]))["summary_at"] == ["00:01:02", "00:10:00"]
    assert "summary_at" not in validate(dict(base, summary_at=["00:01:02"]))          # wrong count
    assert "summary_at" not in validate(dict(base, summary_at=["1:02", "00:10:00"]))  # wrong format


def test_chapters_schema_validation_and_redaction_restoration(tmp_path):
    from meetworker.summarize import strict_schema, system_prompt, validate

    assert "chapters" in SCHEMA["required"]
    strict = strict_schema(SCHEMA)
    chap_item = strict["properties"]["chapters"]["items"]
    assert chap_item["additionalProperties"] is False
    assert set(chap_item["required"]) == {"title", "start", "end", "summary"}
    assert "chapters:" in system_prompt("Andi")

    validated = validate({
        "title": "t",
        "summary": ["a"],
        "decisions": [],
        "action_items": [],
        "chapters": [
            {"title": " Pembukaan ", "start": "00:00:00", "end": "00:01:30", "summary": " Sapaan awal. "},
            {"title": "Rusak", "start": "1:2", "end": "00:02:00", "summary": "bad"},
            {"title": "Detik salah", "start": "00:01:99", "end": "00:02:00", "summary": "bad"},
            {"title": "Terbalik", "start": "00:05:00", "end": "00:02:00", "summary": "bad"},
        ],
    })
    assert validated["chapters"] == [{"title": "Pembukaan", "start": "00:00:00", "end": "00:01:30", "summary": "Sapaan awal."}]

    session = write_meta(tmp_path, "2026-10-19T09-00-00_lark")
    (session / "transcript.json").write_text(json.dumps({"title": "Klien", "segments": [
        {"start": 0.0, "end": 5.0, "text": "PT Sinar Maju kirim ke budi@klien.co.id", "speaker": "Peserta 1"}]}))

    def run(cmd, input, **kw):
        out = {
            "title": "Kontrak [RAHASIA_1]",
            "summary": ["[RAHASIA_1] setuju"],
            "decisions": [],
            "chapters": [{"title": "Kontrak [RAHASIA_1]", "start": "00:00:00", "end": "00:00:05",
                          "summary": "Pembahasan kontrak dengan [EMAIL_1]."}],
            "action_items": [],
        }
        return subprocess.CompletedProcess(cmd, 0, json.dumps({"structured_output": out}), "")

    record = summarize_session(session, "claude", "Andi", tmp_path / "w", run=run, redact=True,
                               secret_words=["PT Sinar Maju"])
    assert record["chapters"] == [{
        "title": "Kontrak PT Sinar Maju",
        "start": "00:00:00",
        "end": "00:00:05",
        "summary": "Pembahasan kontrak dengan budi@klien.co.id.",
    }]
