from datetime import datetime, timezone

from conftest import write_meta

from meetworker.jobs import JobStore
from meetworker.session import load_meta, recorded_sessions


def test_load_meta_parses_recorder_contract(tmp_path):
    d = write_meta(tmp_path, "2026-10-01T09-30-00_lark")
    meta = load_meta(d)
    assert meta.id == "2026-10-01T09-30-00_lark"
    assert meta.visibility == "tim"
    assert meta.started_at == datetime(2026, 10, 1, 2, 30, tzinfo=timezone.utc)
    assert meta.ended_at == datetime(2026, 10, 1, 3, 15, tzinfo=timezone.utc)


def test_recorded_sessions_skips_unfinished_and_junk(tmp_path):
    a, b = tmp_path / "ssd", tmp_path / "internal"
    write_meta(a, "2026-10-01T09-30-00_lark")
    write_meta(a, "2026-10-01T11-00-00_arc", status="recording", ended_at=None)
    write_meta(b, "2026-09-30T08-00-00_arc")
    (a / "not-a-session").mkdir()
    found = [p.name for p in recorded_sessions((a, b, tmp_path / "missing"))]
    assert found == ["2026-09-30T08-00-00_arc", "2026-10-01T09-30-00_lark"]


def test_job_store_tracks_stage_and_failed_attempts(tmp_path):
    jobs = JobStore(tmp_path / "state/jobs.sqlite")
    assert jobs.stage("s1") is None
    jobs.mark("s1", tmp_path, "failed", error="boom")
    jobs.mark("s1", tmp_path, "failed", error="boom again")
    assert jobs.attempts("s1") == 2
    jobs.mark("s1", tmp_path, "transcribed")
    assert jobs.stage("s1") == "transcribed"
    assert jobs.attempts("s1") == 2
