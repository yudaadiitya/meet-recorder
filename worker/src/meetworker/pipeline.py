import json
import shutil
import subprocess
from pathlib import Path
from typing import Callable, Protocol

from meetworker.annotations import Annotations, apply, load_annotations, reanchor, remap_speakers, save_annotations
from meetworker.audio import archive_cmd, whisper_wav_cmd
from meetworker.calendar_context import MeetingContext
from meetworker.config import Config
from meetworker.diarize import Token, Turn, assign_speakers, parse_whisper_tokens
from meetworker.echo_filter import drop_echo
from meetworker.echo_gate import TimeMap, gate_mic, map_span, read_wav
from meetworker.jobs import JobStore
from meetworker.session import load_meta
from meetworker.segments import Segment
from meetworker.transcribe import (Runner, apply_corrections, build_prompt, collapse_repeats, load_corrections,
                                  load_vocabulary,
                                  parse_whisper_json, run_whisper)
from meetworker.transcript import load_segments, merge, render_markdown, to_json
from meetworker.worker_status import write_status
from meetworker import voices as voiceprints

TRACKS = ("mic", "system")


class Diarizer(Protocol):
    def turns(self, wav: Path, max_speakers: int | None = None) -> list[Turn]: ...


Gate = Callable[[Path, Path, Path], TimeMap]
VoiceEmbed = Callable[..., object]   # voices.VoiceEmbedder or a test fake


def _source(session_dir: Path, track: str) -> Path | None:
    """Raw CAF from the recorder, or the archived m4a when reprocessing."""
    for suffix in (".caf", ".m4a"):
        candidate = session_dir / f"{track}{suffix}"
        if candidate.exists():
            return candidate
    return None


def process_session(session_dir: Path, cfg: Config, jobs: JobStore, run: Runner = subprocess.run,
                    diarizer: Diarizer | None = None, gate: Gate = gate_mic, force: bool = False,
                    context: MeetingContext | None = None, voice_embed: VoiceEmbed | None = None) -> None:
    write_status(session_dir, "processing")
    try:
        _process(session_dir, cfg, jobs, run, diarizer, gate, force, context, voice_embed)
    except Exception as exc:
        write_status(session_dir, "failed", error=repr(exc))
        raise
    write_status(session_dir, "transcribed")


def _process(session_dir: Path, cfg: Config, jobs: JobStore, run: Runner, diarizer: Diarizer | None, gate: Gate,
             force: bool, context: MeetingContext | None, voice_embed: VoiceEmbed | None = None) -> None:
    meta = load_meta(session_dir)
    transcript_json = session_dir / "transcript.json"
    if force or not transcript_json.exists():
        previous = load_segments(transcript_json) if transcript_json.exists() else []
        work = session_dir / "work"
        work.mkdir(exist_ok=True)
        wavs: dict[str, Path] = {}
        for track in TRACKS:
            src = _source(session_dir, track)
            if src:
                wavs[track] = work / f"{track}.wav"
                run(whisper_wav_cmd(cfg.ffmpeg, src, wavs[track]), check=True, capture_output=True)
        names = list(context.prompt_names) if context else []
        prompt = build_prompt(cfg.prompt, names + load_vocabulary(cfg.vocabulary_file))
        # Invitees (not counting me) bound the number of distinct voices on the participants track, but a list
        # of one is usually just the organiser (meeting made elsewhere, joined by link): then trust the audio.
        max_speakers = len(context.attendees) if context and len(context.attendees) >= 2 else None

        system = []
        if "system" in wavs:
            data = run_whisper(cfg, wavs["system"], work / "system", prompt, full=True, run=run)
            if diarizer:
                turns = diarizer.turns(wavs["system"], max_speakers=max_speakers)
                system = assign_speakers(parse_whisper_tokens(data), turns)
            else:
                system = parse_whisper_json(data, "Peserta")

        mine = []
        if "mic" in wavs and "system" in wavs:
            # Keep only my own utterances (speaker echo removed), transcribe them, map words back in time.
            gated = work / "mic_gated.wav"
            mapping = gate(wavs["mic"], wavs["system"], gated)
            if mapping:
                data = run_whisper(cfg, gated, work / "mic", prompt, full=True, run=run)
                tokens = [Token(*map_span(t.start, t.end, mapping), t.text) for t in parse_whisper_tokens(data)]
                mine = [Segment(s.start, s.end, s.text, "Saya") for s in assign_speakers(tokens, [])]
        elif "mic" in wavs:
            mine = parse_whisper_json(run_whisper(cfg, wavs["mic"], work / "mic", prompt, run=run), "Saya")

        rules = load_corrections(cfg.vocabulary_file)
        segments = [Segment(s.start, s.end, apply_corrections(collapse_repeats(s.text), rules), s.speaker)
                    for s in merge(drop_echo(mine, system), system)]
        annotations = load_annotations(session_dir)
        if annotations.speakers or annotations.edits:  # keep the user's corrections on the new segments
            moved = reanchor(annotations, segments)
            updated = Annotations(remap_speakers(previous, segments, moved.speakers), moved.edits, moved.off_record)
            if updated != annotations:
                save_annotations(session_dir, updated)
            annotations = updated
        (session_dir / "transcript.md").write_text(render_markdown(meta, apply(segments, annotations), context),
                                                   encoding="utf-8")
        transcript_json.write_text(json.dumps(to_json(meta, segments, context), ensure_ascii=False, indent=2),
                                   encoding="utf-8")
        # Labels are numbered anew: old fingerprints and "bukan dia" notes would point at the wrong voices.
        (session_dir / voiceprints.FEEDBACK).unlink(missing_ok=True)
        if voice_embed is not None and "system" in wavs and diarizer is not None:
            keep_voices(session_dir, wavs["system"], system, voice_embed, still_on=lambda: voice_enabled(cfg))
        else:
            (session_dir / voiceprints.FILENAME).unlink(missing_ok=True)
        shutil.rmtree(work, ignore_errors=True)

    for track in TRACKS:
        src = session_dir / f"{track}.caf"
        if src.exists():
            run(archive_cmd(cfg.ffmpeg, src, session_dir / f"{track}.m4a"), check=True, capture_output=True)
            src.unlink()
    jobs.mark(meta.id, session_dir, "transcribed")


def voice_enabled(cfg: Config) -> bool:
    """Read fresh from settings.json: the user may switch the feature off (or delete all) while a run is busy."""
    from meetworker.settings import load_settings

    choice = load_settings(cfg.state_dir).voice_suggest
    return choice if choice is not None else cfg.edition == "full"


def keep_voices(session_dir: Path, wav: Path, segments: list[Segment], embed: VoiceEmbed,
                still_on: Callable[[], bool] = lambda: True) -> None:
    """Voice fingerprints of the participants track (voices.py). Never fails the transcript."""
    try:
        samples, rate = read_wav(wav)
        labels = voiceprints.compute(samples, rate, segments, embed)
        if still_on():
            voiceprints.write_voices(session_dir, labels)
            if still_on():
                return
    except Exception:   # a missing model, an odd file: no suggestions for this meeting, nothing else changes
        pass
    (session_dir / voiceprints.FILENAME).unlink(missing_ok=True)


def render_session(session_dir: Path) -> None:
    """Rewrite transcript.md from transcript.json + annotations.json (no Whisper)."""
    meta = load_meta(session_dir)
    raw = json.loads((session_dir / "transcript.json").read_text(encoding="utf-8"))
    context = None
    if raw.get("title"):
        context = MeetingContext(raw["title"], tuple(raw.get("attendees", [])), (), raw.get("calendar_source") or "")
    segments = apply(load_segments(session_dir / "transcript.json"), load_annotations(session_dir))
    (session_dir / "transcript.md").write_text(render_markdown(meta, segments, context), encoding="utf-8")
