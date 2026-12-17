import json
from datetime import datetime, timezone

from conftest import write_meta

from meetworker import history
from meetworker.annotations import Anchor, Annotations, save_annotations
from meetworker.search_index import INDEX_FILENAME, SearchIndex

NOW = datetime(2026, 10, 19, 9, 0, tzinfo=timezone.utc)


def make_meeting(root, sid, started, title, summary=None, visibility="tim", segments=None):
    d = write_meta(root, sid, started_at=started, ended_at=started.replace("T02:", "T03:"), visibility=visibility)
    segs = segments or [{"start": 1.0, "end": 3.0, "text": "Fitur ekspor siap diuji minggu ini", "speaker": "Peserta 1"}]
    (d / "transcript.json").write_text(json.dumps({"title": title, "segments": segs}), encoding="utf-8")
    if summary is not None:
        (d / "summary.json").write_text(json.dumps({"status": "ok", **summary}), encoding="utf-8")
    return d


def test_incremental_sync_updates_and_removes_deleted_sessions(cfg):
    m1 = make_meeting(
        cfg.internal_sessions,
        "2026-10-18T09-00-00_lark",
        "2026-10-18T02:00:00Z",
        "Sprint Review",
        {
            "summary": ["Ekspor PDF ditunda"],
            "decisions": ["Rilis Kamis"],
            "chapters": [{"title": "Status Ekspor", "start": "00:00:00", "end": "00:01:00", "summary": "Bahasan fitur PDF"}],
            "action_items": [{"title": "Siapkan staging", "description": "Server QA", "mentioned_owner": "Dimas"}],
        },
        segments=[
            {"start": 1.0, "end": 3.0, "text": "Fitur ekspor siap diuji", "speaker": "Peserta 1"},
            {"start": 5.0, "end": 8.0, "text": "Kinerja staging aman", "speaker": "Saya"},
        ],
    )
    m2 = make_meeting(
        cfg.internal_sessions,
        "2026-10-17T09-00-00_arc",
        "2026-10-17T02:00:00Z",
        "Klien PulseApp",
        {"summary": ["Demo besok"], "decisions": [], "action_items": []},
        segments=[{"start": 1.0, "end": 3.0, "text": "Presentasi produk", "speaker": "Peserta 1"}],
    )

    found = history.meetings(cfg.session_roots, now=NOW)
    with SearchIndex(cfg.state_dir / INDEX_FILENAME) as idx:
        stats1 = idx.sync(found)
        assert stats1 == {"indexed": 2, "skipped": 0, "pruned": 0}
        stats2 = idx.sync(found)
        assert stats2 == {"indexed": 0, "skipped": 2, "pruned": 0}

        # Annotating m1 speaker & text triggers re-index only for m1
        save_annotations(m1, Annotations(speakers={"Peserta 1": "Rina"}))
        found = history.meetings(cfg.session_roots, now=NOW)
        stats3 = idx.sync(found)
        assert stats3 == {"indexed": 1, "skipped": 1, "pruned": 0}
        hits = idx.search("Rina ekspor")
        assert any(h["meeting_id"] == "2026-10-18T09-00-00_lark" and h["speaker"] == "Rina" for h in hits)

        # Removing m2 files prunes m2 from the index
        (m2 / "transcript.json").unlink()
        found = history.meetings(cfg.session_roots, now=NOW)
        stats4 = idx.sync(found)
        assert stats4 == {"indexed": 0, "skipped": 1, "pruned": 1}
        assert idx.search("PulseApp") == []


def test_privacy_invariants_off_record_and_private_visibility(cfg):
    m_pub = make_meeting(
        cfg.internal_sessions,
        "2026-10-18T09-00-00_lark",
        "2026-10-18T02:00:00Z",
        "Rapat Publik",
        {"summary": ["Roadmap Q4"], "decisions": [], "action_items": []},
        segments=[
            {"start": 1.0, "end": 3.0, "text": "Diskusi roadmap produk", "speaker": "Saya"},
            {"start": 4.0, "end": 6.0, "text": "Bonus rahasia direksi", "speaker": "Saya"},
        ],
    )
    make_meeting(
        cfg.internal_sessions,
        "2026-10-17T09-00-00_manual",
        "2026-10-17T02:00:00Z",
        "Evaluasi Gaji",
        {"summary": ["Kenaikan gaji tahunan"], "decisions": [], "action_items": []},
        visibility="privat",
        segments=[{"start": 1.0, "end": 3.0, "text": "Angka kompensasi privat", "speaker": "Saya"}],
    )

    # First index before marking off_record, then mark off_record and re-sync.
    with SearchIndex(cfg.state_dir / INDEX_FILENAME) as idx:
        idx.sync(history.meetings(cfg.session_roots, include_private=True, now=NOW))
        assert any("direksi" in h["text"] for h in idx.search("direksi"))

        save_annotations(m_pub, Annotations(off_record=[Anchor(4.0, 6.0, "Bonus rahasia direksi")]))
        idx.sync(history.meetings(cfg.session_roots, include_private=True, now=NOW))
        assert idx.search("direksi") == []
        assert idx.search("Bonus") == []

        # Private meetings excluded unless include_private=True
        assert idx.search("kompensasi") == []
        assert idx.search("gaji") == []
        assert len(idx.search("kompensasi", include_private=True)) == 1
        assert len(idx.search("gaji", include_private=True)) >= 1


def test_bm25_ranking_prefix_cross_item_and_fuzzy_fallback(cfg):
    make_meeting(
        cfg.internal_sessions,
        "2026-10-18T09-00-00_lark",
        "2026-10-18T02:00:00Z",
        "Peluncuran PulseApp",
        {
            "summary": ["Jadwal deploy staging ditetapkan"],
            "decisions": ["Gunakan server staging baru"],
            "chapters": [{"title": "Persiapan Staging", "start": "00:00:00", "end": "00:02:00", "summary": "Cek konfigurasi staging"}],
            "action_items": [{"title": "Deploy staging", "description": "Verifikasi migrasi", "mentioned_owner": "Dimas"}],
        },
        segments=[
            {"start": 1.0, "end": 3.0, "text": "Kita mulai uji coba migrasi hari ini", "speaker": "Rina"},
            {"start": 4.0, "end": 6.0, "text": "Staging sudah siap dipakai", "speaker": "Dimas"},
        ],
    )
    make_meeting(
        cfg.internal_sessions,
        "2026-10-16T09-00-00_arc",
        "2026-10-16T02:00:00Z",
        "Catatan Lain",
        {"summary": ["Hal lain"], "decisions": [], "action_items": []},
        segments=[{"start": 1.0, "end": 3.0, "text": "Sekilas menyebut kata staging sekali", "speaker": "Saya"}],
    )

    found = history.meetings(cfg.session_roots, now=NOW)
    # Prefix matching + BM25 ranking
    prefix_hits = history.search(found, "stag", state_dir=cfg.state_dir)
    assert prefix_hits
    assert prefix_hits[0]["meeting_id"] == "2026-10-18T09-00-00_lark"

    # Cross-item query in the same meeting (title "PulseApp" + transcript "migrasi")
    cross_hits = history.search(found, "pulseapp migrasi", state_dir=cfg.state_dir)
    assert cross_hits
    assert all(h["meeting_id"] == "2026-10-18T09-00-00_lark" for h in cross_hits)

    # Words split across different meetings do NOT match
    assert history.search(found, "pulseapp sekilas", state_dir=cfg.state_dir) == []

    # Fuzzy/typo fallback for minor typos / Whisper mis-hearings
    typo_hits = history.search(found, "stagging", state_dir=cfg.state_dir)
    assert typo_hits and typo_hits[0]["meeting_id"] == "2026-10-18T09-00-00_lark"
    assert history.search(found, "pulseappo migarsi", state_dir=cfg.state_dir) or history.search(found, "pulseappo migrasi", state_dir=cfg.state_dir)


def test_history_search_falls_back_cleanly_when_db_unusable(cfg):
    make_meeting(
        cfg.internal_sessions,
        "2026-10-18T09-00-00_lark",
        "2026-10-18T02:00:00Z",
        "Sprint Review",
        {"summary": ["Ekspor siap"], "decisions": [], "action_items": []},
    )
    # Make search.sqlite a directory so sqlite3 cannot open it as a file
    bad_db = cfg.state_dir / INDEX_FILENAME
    bad_db.mkdir(parents=True, exist_ok=True)
    found = history.meetings(cfg.session_roots, now=NOW)
    hits = history.search(found, "ekspor", state_dir=cfg.state_dir)
    assert any(h["where"] == "ringkasan" for h in hits)


def test_unticked_action_items_excluded_and_private_vocab_does_not_starve_fuzzy(cfg):
    make_meeting(
        cfg.internal_sessions,
        "2026-10-18T09-00-00_lark",
        "2026-10-18T02:00:00Z",
        "Rapat Tim",
        {
            "summary": ["Bahasan platform"],
            "decisions": [],
            "action_items": [
                {"title": "Tugas aktif", "include": True},
                {"title": "Tugas dibuang xyzzy", "include": False},
            ],
        },
        segments=[{"start": 1.0, "end": 3.0, "text": "Kita bahas migrasi sistem", "speaker": "Saya"}],
    )
    # Four closer private-only terms ("migrasia", "migrasib", "migrasic", "migrasid") vs query "migrasie"
    # must not crowd out the public term "migrasi" (distance 1) when include_private=False.
    make_meeting(
        cfg.internal_sessions,
        "2026-10-17T09-00-00_manual",
        "2026-10-17T02:00:00Z",
        "Privat",
        {"summary": ["migrasia migrasib migrasic migrasid"], "decisions": [], "action_items": []},
        visibility="privat",
        segments=[{"start": 1.0, "end": 3.0, "text": "migrasia migrasib migrasic migrasid", "speaker": "Saya"}],
    )

    # Index both public and private sessions into search.sqlite first.
    all_meetings = history.meetings(cfg.session_roots, include_private=True, now=NOW)
    with SearchIndex(cfg.state_dir / INDEX_FILENAME) as idx:
        idx.sync(all_meetings)

    pub_meetings = history.meetings(cfg.session_roots, include_private=False, now=NOW)
    assert history.search(pub_meetings, "xyzzy", state_dir=cfg.state_dir) == []
    fuzzy_hits = history.search(pub_meetings, "migrasie", state_dir=cfg.state_dir, include_private=False)
    assert any(h["meeting_id"] == "2026-10-18T09-00-00_lark" for h in fuzzy_hits)
