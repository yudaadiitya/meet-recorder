import json
import subprocess
from dataclasses import replace

import numpy as np
from conftest import write_meta

from meetworker import voices
from meetworker.cli import backfill_voices, main
from meetworker.jobs import JobStore
from meetworker.pipeline import keep_voices
from meetworker.segments import Segment
from meetworker.settings import load_settings

DIM = 8


def unit(*xs):
    v = np.zeros(DIM, dtype=np.float32)
    for i, x in enumerate(xs):
        v[i] = x
    return v / np.linalg.norm(v)


def meeting(cfg, sid, labels, names=None, attendees=None, rejected=None):
    """A transcribed session with fingerprints `labels` {label: vector}, user-given `names` {label: name}."""
    d = write_meta(cfg.ssd_sessions, sid)
    (d / "transcript.json").write_text(json.dumps({"session_id": sid, "attendees": attendees or [], "segments": []}))
    voices.write_voices(d, {k: {"vec": [float(x) for x in v], "talk": 90.0, "segments": 8} for k, v in labels.items()})
    if names:
        (d / "annotations.json").write_text(json.dumps({"schema": 1, "speakers": names}))
    for label, name in (rejected or []):
        voices.reject(d, label, name)
    return d


RINA, DIMAS, SARI = unit(1, 0.05), unit(0.05, 1), unit(0, 0, 1)


def test_suggests_a_named_voice_in_another_meeting(cfg):
    a = meeting(cfg, "2026-11-01", {"Peserta 1": RINA, "Peserta 2": DIMAS}, {"Peserta 1": "Rina", "Peserta 2": "Dimas"})
    b = meeting(cfg, "2026-11-02", {"Peserta 1": unit(0.05, 1, 0.02), "Peserta 2": unit(1, 0.03, 0.04)})
    out = voices.suggest(b, [a, b])["suggestions"]
    assert [(s["labels"], s["name"]) for s in out] == [(["Peserta 1"], "Dimas"), (["Peserta 2"], "Rina")]
    assert all(s["score"] >= voices.THRESHOLD and s["lead"] >= voices.MARGIN for s in out)


def test_no_suggestion_without_a_clear_lead_or_below_the_threshold(cfg):
    a = meeting(cfg, "2026-11-01", {"Peserta 1": RINA, "Peserta 2": unit(1, 0.12)}, {"Peserta 1": "Rina", "Peserta 2": "Rani"})
    b = meeting(cfg, "2026-11-02", {"Peserta 1": unit(1, 0.08), "Peserta 2": SARI})
    assert voices.suggest(b, [a, b])["suggestions"] == []   # Rina vs Rani too close; Sari unknown


def test_split_labels_get_one_suggestion_and_a_person_is_used_once(cfg):
    a = meeting(cfg, "2026-11-01", {"Peserta 1": RINA}, {"Peserta 1": "Rina"})
    b = meeting(cfg, "2026-11-02", {"Peserta 1": unit(1, 0.02), "Peserta 3": unit(1, 0.1, 0.05), "Peserta 2": SARI})
    out = voices.suggest(b, [a, b])["suggestions"]
    assert out == [{"labels": ["Peserta 1", "Peserta 3"], "name": "Rina", "score": out[0]["score"], "lead": out[0]["lead"]}]


def test_names_already_used_rejected_forgotten_or_not_invited_are_never_suggested(cfg):
    a = meeting(cfg, "2026-11-01", {"Peserta 1": RINA, "Peserta 2": DIMAS}, {"Peserta 1": "Rina", "Peserta 2": "Dimas Putra"})
    b = meeting(cfg, "2026-11-02", {"Peserta 1": RINA, "Peserta 2": DIMAS}, {"Peserta 4": "Rina"})
    assert [s["name"] for s in voices.suggest(b, [a, b])["suggestions"]] == ["Dimas Putra"]   # Rina already used
    c = meeting(cfg, "2026-11-03", {"Peserta 1": RINA, "Peserta 2": DIMAS}, rejected=[("Peserta 2", "dimas putra")])
    assert [s["name"] for s in voices.suggest(c, [a, c])["suggestions"]] == ["Rina"]
    assert voices.suggest(c, [a, c], forgotten={"rina"})["suggestions"] == []
    d = meeting(cfg, "2026-11-04", {"Peserta 1": RINA, "Peserta 2": DIMAS}, attendees=["Saya", "dimas.putra@contoh.id"])
    assert [s["name"] for s in voices.suggest(d, [a, d])["suggestions"]] == ["Dimas Putra"]   # Rina not invited


def test_a_meeting_never_learns_from_itself_and_named_labels_are_skipped(cfg):
    a = meeting(cfg, "2026-11-01", {"Peserta 1": RINA, "Peserta 2": unit(1, 0.02)}, {"Peserta 1": "Rina"})
    assert voices.suggest(a, [a])["suggestions"] == []


def test_people_list_forgetting_and_forget_all(cfg):
    a = meeting(cfg, "2026-11-01", {"Peserta 1": RINA}, {"Peserta 1": "Rina"})
    b = meeting(cfg, "2026-11-02", {"Peserta 2": RINA}, {"Peserta 2": "rina"})
    voices.set_forgotten(cfg.state_dir, "RINA", True)
    listed = voices.people_list([a, b], cfg.state_dir)
    assert listed["people"] == [{"name": "rina", "meetings": 2, "forgotten": True}] and listed["meetings_with_voices"] == 2
    voices.set_forgotten(cfg.state_dir, "Rina", False)
    assert voices.load_forgotten(cfg.state_dir) == set()
    assert main(["voice-forget-all"], cfg=cfg) == 0
    assert not (a / voices.FILENAME).exists() and load_settings(cfg.state_dir).voice_suggest is False


def test_compute_keeps_only_labels_with_enough_clear_speech():
    rate = 100
    samples = np.zeros(rate * 200, dtype=np.float32)
    samples[: rate * 100] = 0.5          # Peserta 1 speaks in the first 100 s, Peserta 2 after
    segs = [Segment(i * 10, i * 10 + 8, "x", "Peserta 1") for i in range(10)]
    segs += [Segment(150, 152, "x", "Peserta 2"), Segment(160, 161, "x", "Peserta 2"), Segment(20, 25, "x", "Saya")]

    def embed(piece, sr):
        return unit(1, 0) if piece.mean() > 0.25 else unit(0, 1)

    out = voices.compute(samples, rate, segs, embed)
    assert list(out) == ["Peserta 1"] and out["Peserta 1"]["segments"] == 10 and out["Peserta 1"]["talk"] == 80.0


def test_a_failing_embedder_never_fails_the_transcript(cfg, tmp_path):
    d = write_meta(cfg.ssd_sessions, "s")
    (d / voices.FILENAME).write_text("{}")
    keep_voices(d, tmp_path / "missing.wav", [], lambda *a: None)
    assert not (d / voices.FILENAME).exists()


def test_cli_suggest_honours_the_setting(cfg, tmp_path):
    a = meeting(cfg, "2026-11-01", {"Peserta 1": RINA}, {"Peserta 1": "Rina"})
    b = meeting(cfg, "2026-11-02", {"Peserta 1": RINA})
    out = tmp_path / "s.json"
    assert main(["voice-suggest", str(b), "--out", str(out)], cfg=replace(cfg, voice_suggest=True)) == 0
    assert json.loads(out.read_text())["suggestions"][0]["name"] == "Rina"
    assert main(["voice-suggest", str(b), "--out", str(out)], cfg=replace(cfg, voice_suggest=False)) == 0
    assert json.loads(out.read_text()) == {"enabled": False, "suggestions": []}
    assert main(["voice-reject", str(b), "--label", "Peserta 1", "--name", "Rina"], cfg=cfg) == 0
    assert main(["voice-suggest", str(b), "--out", str(out)], cfg=replace(cfg, voice_suggest=True)) == 0
    assert json.loads(out.read_text())["suggestions"] == []


def test_backfill_makes_fingerprints_for_transcribed_meetings_with_audio(cfg):
    from meetworker.echo_gate import write_wav

    jobs = JobStore(cfg.state_dir / "jobs.sqlite")
    d = write_meta(cfg.ssd_sessions, "2026-11-05T09-00-00_lark")
    (d / "system.m4a").write_bytes(b"x")
    (d / "transcript.json").write_text(json.dumps({"segments": [
        {"start": i * 10, "end": i * 10 + 8, "text": "x", "speaker": "Peserta 1"} for i in range(5)]}))
    jobs.mark("2026-11-05T09-00-00_lark", d, "transcribed")

    def fake_ffmpeg(cmd, check=True, capture_output=True):
        write_wav(__import__("pathlib").Path(cmd[-1]), np.full(16000 * 60, 0.3, dtype=np.float32), 16000)
        return subprocess.CompletedProcess(cmd, 0)

    assert backfill_voices(cfg, jobs, lambda p, sr: unit(1), run=fake_ffmpeg) == 1
    assert list(json.loads((d / voices.FILENAME).read_text())["labels"]) == ["Peserta 1"]
    assert backfill_voices(cfg, jobs, lambda p, sr: unit(1), run=fake_ffmpeg) == 0      # done once


def test_a_voice_matching_someone_already_named_never_gets_the_runner_up(cfg):
    budi, andi = unit(1, 0.0), unit(1, 0.42)
    a = meeting(cfg, "2026-11-01", {"Peserta 1": budi, "Peserta 2": andi}, {"Peserta 1": "Budi", "Peserta 2": "Andi"})
    # Budi split in two labels that are not merged; the first is named Budi already.
    b = meeting(cfg, "2026-11-02", {"Peserta 1": unit(1, -0.5), "Peserta 2": unit(1, 0.12)}, {"Peserta 1": "Budi"})
    assert voices.suggest(b, [a, b])["suggestions"] == []
    c = meeting(cfg, "2026-11-03", {"Peserta 2": unit(1, 0.12)}, rejected=[("Peserta 2", "Budi")])
    assert voices.suggest(c, [a, c])["suggestions"] == []


def test_a_bank_of_one_person_needs_a_very_close_match(cfg):
    a = meeting(cfg, "2026-11-01", {"Peserta 1": RINA}, {"Peserta 1": "Rina"})
    near = meeting(cfg, "2026-11-02", {"Peserta 1": unit(1, 0.6)})       # ~0.86: enough with others to compare, not alone
    assert voices.suggest(near, [a, near])["suggestions"] == []
    close = meeting(cfg, "2026-11-03", {"Peserta 1": unit(1, 0.1)})
    assert [s["name"] for s in voices.suggest(close, [a, close])["suggestions"]] == ["Rina"]


def test_short_names_can_match_the_invite():
    assert voices._invited("Ed", ["Saya", "Ed Lim"]) and not voices._invited("Ed", ["Saya", "Edwin"])
    assert voices._invited("Rina Sari", ["rina.sari@contoh.id", "Saya"]) and not voices._invited("Rina", ["Andi", "Saya"])


def test_forget_all_refuses_while_the_external_disk_is_missing(cfg, tmp_path):
    missing = replace(cfg, ssd_volume=tmp_path / "Volumes" / "Lepas")
    assert main(["voice-forget-all"], cfg=missing) == 1
    assert load_settings(cfg.state_dir).voice_suggest is None      # nothing changed


def test_switching_off_mid_run_keeps_no_fingerprint(cfg, tmp_path):
    from meetworker.echo_gate import write_wav

    d = write_meta(cfg.ssd_sessions, "s2")
    wav = tmp_path / "a.wav"
    write_wav(wav, np.full(16000 * 60, 0.3, dtype=np.float32), 16000)
    segs = [Segment(i * 10, i * 10 + 8, "x", "Peserta 1") for i in range(5)]
    keep_voices(d, wav, segs, lambda p, sr: unit(1), still_on=lambda: False)
    assert not (d / voices.FILENAME).exists()
    keep_voices(d, wav, segs, lambda p, sr: unit(1))
    assert (d / voices.FILENAME).exists()


def test_backfill_retries_later_when_the_problem_is_this_mac(cfg):
    jobs = JobStore(cfg.state_dir / "jobs.sqlite")
    d = write_meta(cfg.ssd_sessions, "2026-11-06T09-00-00_arc")
    (d / "system.m4a").write_bytes(b"x")
    (d / "transcript.json").write_text(json.dumps({"segments": []}))
    jobs.mark("2026-11-06T09-00-00_arc", d, "transcribed")

    def no_ffmpeg(cmd, check=True, capture_output=True):
        raise FileNotFoundError("ffmpeg")

    def bad_file(cmd, check=True, capture_output=True):
        raise subprocess.CalledProcessError(1, cmd)

    backfill_voices(cfg, jobs, lambda p, sr: unit(1), run=no_ffmpeg)
    assert not (d / voices.FILENAME).exists() and not (d / "work").exists()
    backfill_voices(cfg, jobs, lambda p, sr: unit(1), run=bad_file)
    assert json.loads((d / voices.FILENAME).read_text())["labels"] == {}
