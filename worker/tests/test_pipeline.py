import json
import shutil
import subprocess
from pathlib import Path

from conftest import write_meta

from meetworker.calendar_context import MeetingContext
from meetworker.diarize import Turn
from meetworker.jobs import JobStore
from meetworker.annotations import Anchor, Annotations, Edit, load_annotations, save_annotations
from meetworker.pipeline import process_session, render_session
from meetworker.worker_status import read_status

def full_json(words: list[tuple[float, str]]) -> dict:
    tokens = [{"text": "[_BEG_]", "offsets": {"from": int(words[0][0] * 1000), "to": int(words[0][0] * 1000)}}]
    tokens += [{"text": w, "offsets": {"from": int(t * 1000), "to": int(t * 1000) + 400}} for t, w in words]
    return {"transcription": [{"text": "".join(w for _, w in words),
                               "offsets": {"from": int(words[0][0] * 1000), "to": int(words[-1][0] * 1000) + 400},
                               "tokens": tokens}]}


SYSTEM_WORDS = [(5.0, " Budi"), (5.5, " tolong"), (6.0, " deploy"), (6.5, " ke"), (7.0, " staging"),
                (8.0, " Oke"), (8.5, " siap.")]
# Gated mic audio is compressed: piece 1 (echo that slipped through) at 0 s, piece 2 at 4.5 s.
MIC_WORDS = [(0.3, " tolong"), (0.8, " deploy"), (1.3, " ke"), (1.8, " staging"),
             (4.5, " Siap,"), (5.0, " saya"), (5.5, " catat.")]
MIC_MAP = [(0.0, 5.3, 4.0), (4.5, 12.0, 2.0)]


class FakeRunner:
    """Stands in for ffmpeg and whisper-cli: creates the files they would create."""

    def __init__(self):
        self.calls: list[list[str]] = []

    def __call__(self, cmd, check=True, capture_output=True):
        self.calls.append(cmd)
        if cmd[0] == "whisper-cli":
            out_base = Path(cmd[cmd.index("-of") + 1])
            data = full_json(MIC_WORDS if out_base.name == "mic" else SYSTEM_WORDS)
            out_base.with_suffix(".json").write_text(json.dumps(data))
        else:  # ffmpeg: last arg is the output file
            Path(cmd[-1]).write_bytes(b"audio")
        return subprocess.CompletedProcess(cmd, 0)


class FakeDiarizer:
    def __init__(self):
        self.max_speakers = "unset"

    def turns(self, wav, max_speakers=None):
        self.max_speakers = max_speakers
        return [Turn(4.9, 7.5, 3), Turn(7.9, 9.0, 0)]


def copy_gate(mic, system, out):
    shutil.copy(mic, out)
    return MIC_MAP


def run_case(cfg, session, **kw):
    jobs = JobStore(cfg.state_dir / "jobs.sqlite")
    run = FakeRunner()
    process_session(session, cfg, jobs, run=run, gate=copy_gate, **kw)
    return run, jobs


def test_process_session_diarizes_gates_and_archives(cfg):
    session = write_meta(cfg.ssd_sessions, "2026-10-01T09-30-00_lark")
    (session / "mic.caf").write_bytes(b"pcm")
    (session / "system.caf").write_bytes(b"pcm")

    run, jobs = run_case(cfg, session, diarizer=FakeDiarizer())

    md = (session / "transcript.md").read_text()
    assert "**[00:00:05] Peserta 1:** Budi tolong deploy ke staging" in md
    assert "**[00:00:08] Peserta 2:** Oke siap." in md
    assert "**[00:00:12] Saya:** Siap, saya catat." in md
    assert "Saya:** tolong deploy" not in md  # text-level echo filter still applies
    whisper = [c for c in run.calls if c[0] == "whisper-cli"]
    assert all("-ojf" in c for c in whisper) and any("mic_gated.wav" in " ".join(c) for c in whisper)
    assert (session / "mic.m4a").exists() and not (session / "mic.caf").exists()
    assert not (session / "work").exists()
    assert jobs.stage("2026-10-01T09-30-00_lark") == "transcribed"


def test_without_diarizer_participants_are_one_peserta(cfg):
    session = write_meta(cfg.ssd_sessions, "s-nodiar")
    (session / "system.caf").write_bytes(b"pcm")
    run_case(cfg, session, diarizer=None)
    assert "**[00:00:05] Peserta:** Budi tolong deploy ke staging Oke siap." in (session / "transcript.md").read_text()


def test_nothing_of_mine_survives_the_gate(cfg):
    session = write_meta(cfg.ssd_sessions, "s-quiet")
    (session / "mic.caf").write_bytes(b"pcm")
    (session / "system.caf").write_bytes(b"pcm")
    jobs = JobStore(cfg.state_dir / "jobs.sqlite")
    run = FakeRunner()
    process_session(session, cfg, jobs, run=run, gate=lambda m, s, o: [], diarizer=None)
    assert "Saya" not in (session / "transcript.md").read_text()
    assert not any("mic" in Path(c[c.index("-of") + 1]).name for c in run.calls if c[0] == "whisper-cli")


def test_force_reprocesses_from_archived_m4a(cfg):
    session = write_meta(cfg.ssd_sessions, "s-force")
    (session / "transcript.json").write_text("{}")
    (session / "system.m4a").write_bytes(b"aac")
    run, _ = run_case(cfg, session, diarizer=None, force=True)
    assert any(c[0] == "whisper-cli" for c in run.calls)
    assert json.loads((session / "transcript.json").read_text())["segments"]
    assert (session / "system.m4a").exists()


def test_rerun_after_transcript_only_finishes_archiving(cfg):
    session = write_meta(cfg.ssd_sessions, "s2")
    (session / "transcript.json").write_text("{}")
    (session / "system.caf").write_bytes(b"pcm")
    run, _ = run_case(cfg, session, diarizer=None)
    assert [c[0] for c in run.calls] == ["ffmpeg"]
    assert (session / "system.m4a").exists()


def test_calendar_context_feeds_prompt_speaker_cap_and_header(cfg):
    session = write_meta(cfg.ssd_sessions, "s-ctx")
    (session / "system.caf").write_bytes(b"pcm")
    ctx = MeetingContext("Weekly - Apollo Team", ("Raka Putra", "budi", "Nadia"), ("Raka Putra", "Nadia"), "google")
    diarizer = FakeDiarizer()
    run, _ = run_case(cfg, session, diarizer=diarizer, context=ctx)
    prompt = next(c for c in run.calls if c[0] == "whisper-cli")[-1]
    assert "Raka Putra" in prompt and "Nadia" in prompt and "budi" not in prompt
    assert diarizer.max_speakers == 3
    assert (session / "transcript.md").read_text().startswith("# Weekly - Apollo Team")


def test_status_file_tracks_success_and_failure(cfg):
    session = write_meta(cfg.ssd_sessions, "s-status")
    (session / "system.caf").write_bytes(b"pcm")
    run_case(cfg, session, diarizer=None)
    assert read_status(session)["stage"] == "transcribed"

    def broken(cmd, check=True, capture_output=True):
        raise subprocess.CalledProcessError(1, cmd)
    failing = write_meta(cfg.ssd_sessions, "s-fail")
    (failing / "system.caf").write_bytes(b"pcm")
    try:
        process_session(failing, cfg, JobStore(cfg.state_dir / "jobs.sqlite"), run=broken, gate=copy_gate)
    except subprocess.CalledProcessError:
        pass
    else:
        raise AssertionError("expected failure")
    status = read_status(failing)
    assert status["stage"] == "failed" and "CalledProcessError" in status["error"]


def test_reprocess_keeps_user_corrections(cfg):
    session = write_meta(cfg.ssd_sessions, "s-ann")
    (session / "system.caf").write_bytes(b"pcm")
    run_case(cfg, session, diarizer=FakeDiarizer())
    segs = json.loads((session / "transcript.json").read_text())["segments"]
    first = segs[0]
    assert first["id"] == 0 and first["speaker"] == "Peserta 1"
    save_annotations(session, Annotations(
        speakers={"Peserta 1": "Raka"},
        edits=[Edit(0, Anchor(first["start"], first["end"], first["text"]), "Budi tolong deploy ke staging ya.")]))

    (session / "system.m4a").rename(session / "system.caf")
    run_case(cfg, session, diarizer=FakeDiarizer(), force=True)

    md = (session / "transcript.md").read_text()
    assert "**[00:00:05] Raka:** Budi tolong deploy ke staging ya." in md
    ann = load_annotations(session)
    assert ann.speakers == {"Peserta 1": "Raka"} and not ann.edits[0].orphaned


def test_render_session_applies_annotations_without_whisper(cfg):
    session = write_meta(cfg.ssd_sessions, "s-render")
    (session / "system.caf").write_bytes(b"pcm")
    run_case(cfg, session, diarizer=FakeDiarizer())
    save_annotations(session, Annotations(speakers={"Peserta 2": "Nadia"}))
    render_session(session)
    md = (session / "transcript.md").read_text()
    assert "Nadia:** Oke siap." in md
    assert md.startswith("# Transkrip s-render")


def test_a_single_invitee_does_not_cap_the_speakers(cfg):
    """A meeting made in another calendar, or joined by link, often lists just the organiser: don't trust that."""
    session = write_meta(cfg.ssd_sessions, "s-one")
    (session / "system.caf").write_bytes(b"pcm")
    diarizer = FakeDiarizer()
    run_case(cfg, session, diarizer=diarizer, context=MeetingContext("Retro", ("Nadia",), ("Nadia",), "google"))
    assert diarizer.max_speakers is None
