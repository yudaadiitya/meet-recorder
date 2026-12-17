import json
from datetime import datetime, timezone

from conftest import write_meta

from meetworker import history
from meetworker.annotations import Annotations, save_annotations

NOW = datetime(2026, 10, 19, 9, 0, tzinfo=timezone.utc)


def meeting(root, sid, started, title, summary=None, visibility="tim", segments=None):
    d = write_meta(root, sid, started_at=started, ended_at=started.replace("T02:", "T03:"), visibility=visibility)
    segs = segments or [{"start": 1.0, "end": 3.0, "text": "Fitur ekspor siap diuji minggu ini", "speaker": "Peserta 1"}]
    (d / "transcript.json").write_text(json.dumps({"title": title, "segments": segs}))
    if summary:
        (d / "summary.json").write_text(json.dumps({"status": "ok", **summary}))
    return d


def library(cfg):
    root = cfg.internal_sessions
    a = meeting(root, "2026-10-18T09-00-00_lark", "2026-10-18T02:00:00Z", "Sprint Review",
                {"summary": ["Ekspor PDF ditunda"], "decisions": ["Rilis Kamis"],
                 "action_items": [{"title": "Siapkan staging", "mentioned_owner": "Dimas", "due": "2026-10-21", "include": True},
                                  {"title": "Dibuang", "include": False},
                                  {"title": "Kirim notulen", "mentioned_owner": None, "due": None}]})
    save_annotations(a, Annotations(speakers={"Peserta 1": "Rina"}, edits={}))
    meeting(root, "2026-10-10T09-00-00_arc", "2026-10-10T02:00:00Z", "Klien PT Contoh",
            {"summary": ["Klien minta demo"], "decisions": [], "action_items": [
                {"title": "Kirim proposal", "mentioned_owner": "Rina", "due": "2026-10-12"}]})
    meeting(root, "2026-10-17T09-00-00_manual", "2026-10-17T02:00:00Z", "Gaji", {"summary": ["rahasia"], "decisions": [],
            "action_items": []}, visibility="privat")
    return cfg


def test_lists_newest_first_and_hides_private_unless_asked(cfg):
    library(cfg)
    rows = [m.row() for m in history.meetings(cfg.session_roots, now=NOW)]
    assert [r["title"] for r in rows] == ["Sprint Review", "Klien PT Contoh"]
    assert rows[0]["action_items"] == 3 and rows[0]["duration_min"] == 60 and rows[0]["has_summary"]
    with_private = history.meetings(cfg.session_roots, include_private=True, now=NOW)
    assert [m.title for m in with_private][1] == "Gaji" and with_private[1].row()["visibility"] == "privat"
    assert [m.title for m in history.meetings(cfg.session_roots, days=5, now=NOW)] == ["Sprint Review"]


def test_detail_applies_speaker_names_and_drops_unticked_items(cfg):
    library(cfg)
    m = history.meetings(cfg.session_roots, now=NOW)[0]
    d = history.detail(m, include_transcript=True)
    assert d["decisions"] == ["Rilis Kamis"] and [i["title"] for i in d["action_items"]] == ["Siapkan staging", "Kirim notulen"]
    assert d["transcript"] == "[00:00:01] Rina: Fitur ekspor siap diuji minggu ini"


def test_search_finds_summary_items_and_transcript_lines_with_all_words(cfg):
    library(cfg)
    hits = history.search(history.meetings(cfg.session_roots, now=NOW), "ekspor")
    assert {(h["meeting_id"][:10], h["where"]) for h in hits} == {("2026-10-18", "ringkasan"), ("2026-10-18", "transkrip"),
                                                                  ("2026-10-10", "transkrip")}
    assert history.search(history.meetings(cfg.session_roots, now=NOW), "ekspor rahasia") == []
    assert history.search(history.meetings(cfg.session_roots, now=NOW), "  ") == []


def test_action_items_soonest_first_and_by_owner(cfg):
    library(cfg)
    found = history.meetings(cfg.session_roots, now=NOW)
    items = history.action_items(found)
    assert [i["title"] for i in items] == ["Kirim proposal", "Siapkan staging", "Kirim notulen"]
    assert [i["title"] for i in history.action_items(found, owner="rina")] == ["Kirim proposal"]


def test_off_record_lines_never_reach_an_agent(cfg):
    from meetworker.annotations import Anchor

    library(cfg)
    m = history.meetings(cfg.session_roots, now=NOW)[0]
    save_annotations(m.dir, Annotations(speakers={"Peserta 1": "Rina"}, off_record=[Anchor(1.0, 3.0, "x")]))
    assert history.lines(m) == [] and "Fitur ekspor" not in history.detail(m, include_transcript=True)["transcript"]
    assert all(h["where"] != "transkrip" or h["meeting_id"] != m.meta.id
               for h in history.search(history.meetings(cfg.session_roots, now=NOW), "ekspor"))


def test_done_action_items_are_hidden_unless_asked(cfg):
    library(cfg)
    m = history.meetings(cfg.session_roots, now=NOW)[0]
    data = json.loads((m.dir / "summary.json").read_text())
    data["action_items"][0]["done"] = True
    (m.dir / "summary.json").write_text(json.dumps(data))
    found = history.meetings(cfg.session_roots, now=NOW)
    assert "Siapkan staging" not in [i["title"] for i in history.action_items(found)]
    assert "Siapkan staging" in [i["title"] for i in history.action_items(found, include_done=True)]


def test_parse_time_and_transcript_slice_filters(cfg):
    import pytest
    from meetworker.annotations import Anchor

    assert history.parse_time("45") == 45.0
    assert history.parse_time("02:30") == 150.0
    assert history.parse_time("01:02:03") == 3723.0
    with pytest.raises(ValueError):
        history.parse_time("12:99")
    with pytest.raises(ValueError):
        history.parse_time("bukan-waktu")

    d = meeting(
        cfg.internal_sessions,
        "2026-10-18T11-00-00_lark",
        "2026-10-18T04:00:00Z",
        "Arsitektur",
        {
            "summary": ["Ringkasan"],
            "decisions": [],
            "chapters": [
                {"title": "Intro", "start": "00:00:00", "end": "00:01:00", "summary": "Pembuka"},
                {"title": "Inti", "start": "00:01:00", "end": "00:03:00", "summary": "Diskusi teknis"},
            ],
            "action_items": [],
        },
        segments=[
            {"start": 10.0, "end": 12.0, "text": "Selamat pagi", "speaker": "Peserta 1"},
            {"start": 60.0, "end": 64.0, "text": "Mulai bahas API", "speaker": "Saya"},
            {"start": 90.0, "end": 94.0, "text": "Rahasia internal", "speaker": "Saya"},
            {"start": 120.0, "end": 124.0, "text": "Setuju dengan skema baru", "speaker": "Peserta 1"},
        ],
    )
    save_annotations(d, Annotations(speakers={"Peserta 1": "Rina"}, off_record=[Anchor(90.0, 94.0, "Rahasia internal")]))
    m = history.meetings(cfg.session_roots, now=NOW)[0]

    assert [c["title"] for c in history.chapters(m)] == ["Intro", "Inti"]
    assert [l["text"] for l in history.transcript_slice(m, chapter=1)] == ["Selamat pagi"]
    assert [l["text"] for l in history.transcript_slice(m, chapter=2)] == ["Mulai bahas API", "Setuju dengan skema baru"]
    assert [l["text"] for l in history.transcript_slice(m, from_time="01:00", to_time="02:00", speaker="rina")] == ["Setuju dengan skema baru"]
    assert len(history.detail(m)["chapters"]) == 2
    with pytest.raises(ValueError):
        history.transcript_slice(m, chapter=5)
