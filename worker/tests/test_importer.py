import json
import subprocess
from dataclasses import replace

import pytest

from meetworker.importer import ImportError_, import_file, imported_title
from meetworker.session import load_meta, recorded_sessions


def fake_run(duration="125.5", creation="2026-10-15T02:00:00.000000Z", audio=True):
    def run(cmd, **kw):
        if cmd[0].endswith("ffprobe"):
            tags = {"creation_time": creation} if creation else {}
            streams = [{"codec_type": "audio"}] if audio else [{"codec_type": "video"}]
            return subprocess.CompletedProcess(cmd, 0, json.dumps({"format": {"duration": duration, "tags": tags},
                                                                   "streams": streams}), "")
        open(cmd[-1], "wb").write(b"aac")   # ffmpeg output
        return subprocess.CompletedProcess(cmd, 0, "", "")
    return run


def test_import_creates_a_recorded_session_with_the_file_as_the_participants_track(cfg, tmp_path):
    src = tmp_path / "Rapat Klien.mp4"
    src.write_bytes(b"x")
    session = import_file(cfg, src, "privat", run=fake_run())
    meta = json.loads((session / "meta.json").read_text())
    assert (session / "system.m4a").exists() and not (session / "mic.m4a").exists()
    assert meta["app"] == "import" and meta["status"] == "recorded" and meta["visibility"] == "privat"
    assert meta["title"] == "Rapat Klien" and meta["source_file"] == "Rapat Klien.mp4"
    m = load_meta(session)
    assert m.started_at.isoformat().startswith("2026-10-15") and (m.ended_at - m.started_at).total_seconds() == 125
    assert session in recorded_sessions(cfg.session_roots) and src.exists()      # original untouched
    assert imported_title(session) == "Rapat Klien"


def test_import_without_a_timestamp_ends_at_the_file_time_and_never_overwrites(cfg, tmp_path):
    src = tmp_path / "memo.m4a"
    src.write_bytes(b"x")
    first = import_file(cfg, src, title="Ngobrol vendor", run=fake_run(creation=None))
    second = import_file(cfg, src, run=fake_run(creation=None))
    assert first != second and first.name.endswith("_import") and second.name.endswith("_import2")
    assert imported_title(first) == "Ngobrol vendor"


def test_import_rejects_a_file_without_audio(cfg, tmp_path):
    src = tmp_path / "slides.mov"
    src.write_bytes(b"x")
    with pytest.raises(ImportError_):
        import_file(cfg, src, run=fake_run(audio=False))
    assert not any(cfg.internal_sessions.iterdir()) if cfg.internal_sessions.exists() else True


def test_an_old_imported_file_keeps_its_audio_for_the_retention_period_from_the_import(cfg, tmp_path):
    from datetime import datetime, timedelta, timezone

    from meetworker.retention import expired_audio

    src = tmp_path / "rapat-lama.m4a"
    src.write_bytes(b"x")
    session = import_file(cfg, src, run=fake_run(creation="2026-06-01T02:00:00Z"))   # recorded 4+ months ago
    now = datetime.now(timezone.utc)
    assert expired_audio(cfg.session_roots, now, 30, lambda _: True) == []
    assert expired_audio(cfg.session_roots, now + timedelta(days=31), 30, lambda _: True) == [session / "system.m4a"]


def test_the_calendar_is_skipped_when_the_time_is_only_the_file_date(cfg, tmp_path):
    from meetworker.importer import calendar_usable

    src = tmp_path / "x.m4a"
    src.write_bytes(b"x")
    assert calendar_usable(import_file(cfg, src, run=fake_run())) is True                 # own timestamp
    assert calendar_usable(import_file(cfg, src, run=fake_run(creation=None))) is False   # guessed
