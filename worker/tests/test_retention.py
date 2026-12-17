from datetime import datetime, timezone

from conftest import write_meta

from meetworker.retention import expired_audio, relocate

NOW = datetime(2026, 11, 15, tzinfo=timezone.utc)


def test_relocate_moves_only_finished_sessions_when_ssd_mounted(tmp_path):
    internal, ssd_root, volume = tmp_path / "internal", tmp_path / "ssd/sessions", tmp_path / "ssd"
    write_meta(internal, "done")
    write_meta(internal, "live", status="recording", ended_at=None)
    volume.mkdir()
    moved = relocate(internal, ssd_root, volume)
    assert [p.name for p in moved] == ["done"]
    assert (ssd_root / "done/meta.json").exists()
    assert (internal / "live").exists()


def test_relocate_does_nothing_without_ssd(tmp_path):
    internal = tmp_path / "internal"
    write_meta(internal, "done")
    assert relocate(internal, tmp_path / "ssd/sessions", tmp_path / "ssd") == []
    assert (internal / "done").exists()


def test_expired_audio_requires_age_and_processed_and_keeps_transcripts(tmp_path):
    root = tmp_path / "sessions"
    done = write_meta(root, "old-done", ended_at="2026-10-01T03:00:00Z")
    for name in ("mic.m4a", "system.m4a", "transcript.md", "transcript.json"):
        (done / name).write_text("x")
    (write_meta(root, "old-unprocessed", ended_at="2026-10-01T03:00:00Z") / "mic.caf").write_text("x")
    (write_meta(root, "recent", ended_at="2026-11-10T03:00:00Z") / "mic.m4a").write_text("x")
    found = expired_audio((root,), NOW, 30, is_done=lambda sid: sid != "old-unprocessed")
    assert found == [done / "mic.m4a", done / "system.m4a"]
