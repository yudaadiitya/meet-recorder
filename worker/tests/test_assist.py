import json
import subprocess
from pathlib import Path

from conftest import write_meta

from meetworker import assist
from meetworker.cli import main
from meetworker.summarize import Engine

SUMMARY = {"status": "ok", "title": "Sprint Review", "summary": ["Rilis Kamis menunggu staging."],
           "decisions": ["Rilis Kamis."], "action_items": [
               {"id": "A1", "title": "Siapkan staging", "description": "sebelum Rabu", "mentioned_owner": "Dimas",
                "due": "2026-10-07", "target": "sprint", "include": True,
                "evidence": {"quote": "aku siapkan staging", "at": "00:12:20"}}]}


from datetime import datetime, timezone


def session(cfg, sid, visibility="tim", text="Aku siapkan staging, hubungi dimas@contoh.id ya."):
    now = datetime.now(timezone.utc).isoformat(timespec="seconds")
    d = write_meta(cfg.ssd_sessions, sid, started_at=now, ended_at=now, visibility=visibility)
    (d / "transcript.json").write_text(json.dumps({"schema": "meetrec.transcript.v1", "session_id": sid, "title": sid,
        "segments": [{"id": 0, "start": 5, "end": 9, "text": text, "speaker": "Dimas"}]}))
    (d / "summary.json").write_text(json.dumps(SUMMARY))
    return d


class Runner:
    """Records what reached the engine and answers like `claude -p`."""

    def __init__(self, output):
        self.inputs, self.output = [], output

    def __call__(self, cmd, input=None, **kw):
        self.inputs.append((cmd, input))
        return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps({"is_error": False, "structured_output": self.output}))


def test_ask_sends_only_masked_non_private_meetings_and_restores_the_answer(cfg):
    session(cfg, "terbuka")
    session(cfg, "rahasia", visibility="privat", text="gaji tim rahasia")
    run = Runner({"answer": "Staging disiapkan [EMAIL_1] (Sprint Review).", "sources": [
        {"meeting_id": "terbuka", "note": "ringkasan"}, {"meeting_id": "tidak-ada", "note": "x"}]})
    out = assist.ask(cfg.session_roots, "siapa menyiapkan staging dimas@contoh.id", Engine(), "Saya", cfg.state_dir / "w",
                     run=run, redact=True)
    sent = run.inputs[0][1]
    assert "dimas@contoh.id" not in sent and "[EMAIL_1]" in sent        # masked on the way out
    assert "gaji tim" not in sent and "rahasia" not in sent.replace("RAHASIA", "")  # private meeting left out
    assert out["ok"] and "dimas@contoh.id" in out["answer"]             # restored on the way back
    assert [s["meeting_id"] for s in out["sources"]] == ["terbuka"]      # unknown ids dropped


def test_ask_leaves_off_the_record_lines_out(cfg):
    d = session(cfg, "m1", text="angka anggaran rahasia besar")
    (d / "annotations.json").write_text(json.dumps({"schema": 1, "off_record": [{"start": 5, "end": 9, "text": "x"}]}))
    run = Runner({"answer": "ok", "sources": []})
    assist.ask(cfg.session_roots, "anggaran", Engine(), "Saya", cfg.state_dir / "w", run=run, redact=False)
    assert "angka anggaran" not in run.inputs[0][1]


def test_ask_failure_is_reported_not_raised(cfg):
    session(cfg, "m1")
    bad = Runner(None)
    bad.output = None
    out = assist.ask(cfg.session_roots, "apa kabar", Engine(), "Saya", cfg.state_dir / "w", run=bad)
    assert not out["ok"] and out["status"] == "failed"


def test_draft_followup_uses_the_item_and_a_different_wording_on_request(cfg):
    d = session(cfg, "m2")
    run = Runner({"message": "Hai Dimas, soal staging sebelum Rabu, sudah aman?"})
    out = assist.draft_followup(d, "A1", Engine(), "Saya", cfg.state_dir / "w", run=run, redact=False)
    assert out == {"ok": True, "message": "Hai Dimas, soal staging sebelum Rabu, sudah aman?", "owner": "Dimas"}
    system = run.inputs[0][0][run.inputs[0][0].index("--system-prompt") + 1]
    assert "Dimas" in system and "berbeda" not in system
    assist.draft_followup(d, "A1", Engine(), "Saya", cfg.state_dir / "w", previous="Hai Dimas", run=run, redact=False)
    again = run.inputs[1][0][run.inputs[1][0].index("--system-prompt") + 1]
    assert "berbeda" in again and "Hai Dimas" in again
    assert not assist.draft_followup(d, "A9", Engine(), "Saya", cfg.state_dir / "w", run=run)["ok"]


def test_cli_writes_the_result_file_for_the_window(cfg, monkeypatch, tmp_path):
    d = session(cfg, "m3")
    monkeypatch.setattr(assist, "structured", lambda *a, **k: assist.Reply("ok", {"message": "Halo."}))
    out = tmp_path / "out" / "draft.json"
    assert main(["draft-followup", str(d), "--item", "A1", "--out", str(out)], cfg=cfg) == 0
    assert json.loads(out.read_text())["message"] == "Halo."
    monkeypatch.setattr(assist, "structured", lambda *a, **k: assist.Reply("auth_expired", error="login"))
    assert main(["ask", "--question", "apa", "--out", str(out)], cfg=cfg) == 1
    assert json.loads(out.read_text())["status"] == "auth_expired"
