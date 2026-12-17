import json
import subprocess

from conftest import write_meta

from meetworker.annotations import Anchor, Annotations, save_annotations
from meetworker.export import build, export, to_html, to_markdown


def session(tmp_path):
    d = write_meta(tmp_path, "2026-10-19T03-00-00_lark", started_at="2026-10-19T03:00:00+00:00",
                   ended_at="2026-10-19T03:30:00+00:00")
    (d / "transcript.json").write_text(json.dumps({"title": "Sprint Review", "attendees": ["Rina", "Dimas"], "segments": [
        {"start": 1.0, "end": 3.0, "text": "Ekspor <PDF> siap", "speaker": "Peserta 1"},
        {"start": 4.0, "end": 6.0, "text": "gaji naik", "speaker": "Saya"}]}))
    (d / "summary.json").write_text(json.dumps({"status": "ok", "title": "Rilis ekspor", "summary": ["Ekspor siap"],
        "decisions": ["Rilis Kamis"], "template": {"id": "umum", "name": "Umum", "auto": True}, "action_items": [
            {"title": "Siapkan staging", "mentioned_owner": "Dimas", "due": "2026-10-21", "include": True, "done": True},
            {"title": "Dibuang", "include": False}]}))
    save_annotations(d, Annotations(speakers={"Peserta 1": "Rina"}, off_record=[Anchor(4.0, 6.0, "gaji naik")]))
    return d


def test_markdown_has_summary_kept_items_and_named_transcript(tmp_path):
    md = to_markdown(build(session(tmp_path)))
    assert md.startswith("# Sprint Review\n") and "_Peserta: Rina, Dimas_" in md
    assert "- [x] Siapkan staging — Dimas · tenggat 2026-10-21" in md and "Dibuang" not in md
    assert "**[00:00:01] Rina:** Ekspor <PDF> siap" in md and "gaji naik _(off the record)_" in md


def test_html_escapes_and_can_leave_the_transcript_out(tmp_path):
    d = session(tmp_path)
    page = to_html(build(d))
    assert "Ekspor &lt;PDF&gt; siap" in page and "<h2>Transkrip</h2>" in page
    assert "<h2>Transkrip</h2>" not in to_html(build(d, include_transcript=False))


def test_word_goes_through_textutil(tmp_path):
    seen = {}

    def run(cmd, **kw):
        seen["cmd"] = cmd
        open(cmd[cmd.index("-output") + 1], "wb").write(b"docx")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    out = export(session(tmp_path), "docx", tmp_path / "out/rapat.docx", run=run)
    assert out.read_bytes() == b"docx" and seen["cmd"][:3] == ["/usr/bin/textutil", "-convert", "docx"]


def test_done_marks_survive_regenerating_the_summary(tmp_path):
    from meetworker.summarize import summarize_session

    d = session(tmp_path)

    def run(cmd, input, **kw):
        out = {"title": "t", "summary": [], "decisions": [], "action_items": [
            {"id": "A1", "title": "Siapkan Staging", "description": "", "target": "sprint", "confidence": 1,
             "evidence": {"quote": "", "at": "00:00:01"}},
            {"id": "A2", "title": "Baru", "description": "", "target": "sprint", "confidence": 1,
             "evidence": {"quote": "", "at": "00:00:01"}}]}
        return subprocess.CompletedProcess(cmd, 0, json.dumps({"structured_output": out}), "")

    record = summarize_session(d, "claude", "Andi", tmp_path / "w", run=run)
    assert [i.get("done", False) for i in record["action_items"]] == [True, False]


def test_export_includes_chapters_and_supports_chapter_filter(tmp_path):
    import pytest

    d = write_meta(tmp_path, "2026-10-19T04-00-00_lark", started_at="2026-10-19T04:00:00+00:00",
                   ended_at="2026-10-19T04:30:00+00:00")
    (d / "transcript.json").write_text(json.dumps({
        "title": "Review",
        "segments": [
            {"start": 5.0, "end": 10.0, "text": "Bahas pembukaan", "speaker": "Saya"},
            {"start": 65.0, "end": 70.0, "text": "Bahas teknis <API>", "speaker": "Rina"},
        ],
    }))
    (d / "summary.json").write_text(json.dumps({
        "status": "ok",
        "title": "Review",
        "summary": ["Ringkasan"],
        "chapters": [
            {"title": "Pembukaan", "start": "00:00:00", "end": "00:01:00", "summary": "Agenda rapat."},
            {"title": "Teknis", "start": "00:01:00", "end": "00:02:00", "summary": "Desain API."},
        ],
        "decisions": [],
        "action_items": [],
    }))

    doc = build(d)
    assert len(doc["chapters"]) == 2
    md = to_markdown(doc)
    assert "## Bab" in md and "[00:00:00–00:01:00] **Pembukaan** — Agenda rapat." in md
    page = to_html(doc)
    assert "<h2>Bab</h2>" in page and "<b>Teknis</b> — Desain API." in page

    ch2_md = to_markdown(build(d, chapter=2))
    assert "Bahas teknis <API>" in ch2_md and "Bahas pembukaan" not in ch2_md
    with pytest.raises(ValueError):
        build(d, chapter=3)
