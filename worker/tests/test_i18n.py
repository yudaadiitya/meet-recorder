import json
import subprocess

from meetworker.i18n import localize_items, tr


def test_english_translates_known_texts_and_patterns_and_leaves_the_rest():
    assert tr("Belum terpasang", "en") == "Not installed"
    assert tr("Belum diunduh · 574 MB", "en") == "Not downloaded · 574 MB"
    assert tr("Berlaku s/d 10 Okt", "en") == "Valid until 10 Oct"
    assert tr("Ringkasan siap: Sprint Review", "en") == "Summary ready: Sprint Review"
    assert tr("Claude: Login kedaluwarsa", "en") == "Claude: Sign-in expired"
    assert tr("/opt/homebrew/bin/ffmpeg", "en") == "/opt/homebrew/bin/ffmpeg"
    assert tr("Belum terpasang", "id") == "Belum terpasang"


def test_setup_and_connection_items_are_translated_at_the_edge(monkeypatch):
    rec = {"schema": "x", "items": [{"id": "agent", "name": "Worker otomatis", "purpose": "Memproses rekaman di latar belakang tiap menit",
                                     "detail": "Belum aktif", "action": {"label": "Aktifkan"}}]}
    en = localize_items(rec, "en")["items"][0]
    assert (en["name"], en["detail"], en["action"]["label"]) == ("Background worker", "Not active", "Turn on")
    assert localize_items(rec, "id") == rec
    monkeypatch.setenv("MEETREC_LANG", "en")
    assert localize_items(rec)["items"][0]["detail"] == "Not active"


def test_english_summaries_are_asked_for_in_the_prompt(tmp_path):
    from conftest import write_meta
    from meetworker.summarize import summarize_session

    session = write_meta(tmp_path, "2026-10-20T09-00-00_lark")
    (session / "transcript.json").write_text(json.dumps({"title": "x", "segments": [
        {"start": 0.0, "end": 2.0, "text": "halo", "speaker": "Saya"}]}))
    seen = {}

    def run(cmd, input, **kw):
        seen["system"] = cmd[cmd.index("--system-prompt") + 1]
        return subprocess.CompletedProcess(cmd, 0, json.dumps({"structured_output": {
            "title": "t", "summary": [], "decisions": [], "action_items": []}}), "")

    summarize_session(session, "claude", "Andi", tmp_path / "w", run=run, language="en")
    assert "in English" in seen["system"]
