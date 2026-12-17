import argparse
import fcntl
import json
import subprocess
import sys
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from dataclasses import replace
from pathlib import Path

from meetworker.calendar_context import MeetingContext, fetch_context
from meetworker.importer import ImportError_, calendar_usable, import_file, imported_title
from meetworker.config import Config, default_config
from meetworker.connections import check_connections, write_connections
from meetworker.followup import follow_up, routine_for
from meetworker.lark import LarkConfig, LarkError, load_lark_config, save_lark_config
from meetworker.lark_folder import doc_files_in_root, ensure_folder, move_docs
from meetworker.publish import load_published, publish_session, save_published, with_folder, write_routine
from meetworker.routines import RoutineRule, fetch_page, load_routines, plan, resolve_wiki_link, save_routines
from meetworker.provision import download_models, manage_agent
from meetworker.setup import setup_status, write_setup
from meetworker.settings import load_settings, resolve_user_name, save_settings, settings_dict
from meetworker.templates import remove, set_choice, upsert, write_catalog
from meetworker.i18n import tr
from meetworker.redact import load_secret_words
from meetworker.secrets import (delete_api_key, delete_openai_api_key, store_api_key, store_openai_api_key)
from meetworker.summarize import API_MODELS, summarize_session
from meetworker.jobs import JobStore
from meetworker.pipeline import process_session, render_session
from meetworker.retention import expired_audio, relocate
from meetworker.session import load_meta, recorded_sessions

# Stage 2 state lives in summary.json / published.json, not in jobs: "transcribed" stays the done stage.
DONE_STAGES = {"transcribed"}
BUSY = 75  # EX_TEMPFAIL: another worker run holds the lock; the window shows "worker sedang sibuk"


@contextmanager
def worker_lock(cfg: Config):
    """One worker at a time (launchd run-once, window reprocess/render) — they share session files."""
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    with open(cfg.state_dir / "worker.lock", "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            yield False
            return
        yield True


def make_diarizer(cfg: Config):
    """sherpa-onnx diarizer when its models are installed; otherwise everyone is just "Peserta"."""
    if not (cfg.segmentation_model and cfg.embedding_model
            and cfg.segmentation_model.exists() and cfg.embedding_model.exists()):
        return None
    from meetworker.diarize import SherpaDiarizer

    return SherpaDiarizer(cfg.segmentation_model, cfg.embedding_model, cfg.diarization_threshold)


def _quiet(fn, *args):
    """Voice fingerprints are an extra: any failure leaves the rest of the run alone."""
    try:
        return fn(*args)
    except Exception:
        return None


def make_voice_embedder(cfg: Config):
    """Voice fingerprints (voices.py) when the feature is on and the embedding model is installed."""
    if not cfg.voice_suggest or not (cfg.embedding_model and cfg.embedding_model.exists()):
        return None
    from meetworker.voices import VoiceEmbedder

    return VoiceEmbedder(cfg.embedding_model)


def backfill_voices(cfg: Config, jobs: JobStore, embedder, limit: int = 3, run=subprocess.run) -> int:
    """Fingerprints for meetings transcribed before the feature (their audio is still kept), a few per run.

    A file that cannot be read gets an empty voices.json so it is not tried every minute; a problem on this Mac
    (ffmpeg missing, disk full, the model failing) stops the batch and leaves the meetings for a later run."""
    import shutil

    from meetworker import voices
    from meetworker.audio import whisper_wav_cmd
    from meetworker.echo_gate import read_wav
    from meetworker.pipeline import voice_enabled
    from meetworker.transcript import load_segments

    done = 0
    for session_dir in reversed(recorded_sessions(cfg.session_roots)):    # newest first
        if done >= limit or not voice_enabled(cfg):
            break
        audio = session_dir / "system.m4a"
        if ((session_dir / voices.FILENAME).exists() or not audio.exists()
                or not (session_dir / "transcript.json").exists() or jobs.stage(load_meta(session_dir).id) not in DONE_STAGES):
            continue
        done += 1
        work = session_dir / "work"     # inside the session: covered by its retention like the pipeline's own work
        wav = work / "voices.wav"
        try:
            work.mkdir(exist_ok=True)
            try:
                run(whisper_wav_cmd(cfg.ffmpeg, audio, wav), check=True, capture_output=True)
                samples, rate = read_wav(wav)
            except (subprocess.CalledProcessError, ValueError):
                labels = {}                  # this file is unreadable: remember that
            else:
                labels = voices.compute(samples, rate, load_segments(session_dir / "transcript.json"), embedder)
        except Exception:
            break                            # not this meeting's fault: try again on a later run
        finally:
            wav.unlink(missing_ok=True)
            if work.exists() and not any(work.iterdir()):
                shutil.rmtree(work, ignore_errors=True)
        if not voice_enabled(cfg):
            break
        voices.write_voices(session_dir, labels)
    return done


def voice_command(cfg: Config, args) -> int:
    from meetworker import voices
    from meetworker.assist import write_result

    sessions = recorded_sessions(cfg.session_roots)
    if args.command == "voice-suggest":
        result = ({"enabled": False, "suggestions": []} if not cfg.voice_suggest else
                  {"enabled": True, **voices.suggest(args.session_dir, sessions, voices.load_forgotten(cfg.state_dir))})
        write_result(args.out, result)
    elif args.command == "voice-reject":
        voices.reject(args.session_dir, args.label, args.name)
    elif args.command == "voice-people":
        write_result(args.out, {"enabled": cfg.voice_suggest, **voices.people_list(sessions, cfg.state_dir)})
    elif args.command == "voice-forget":
        voices.set_forgotten(cfg.state_dir, args.name, forget=not args.undo)
    elif args.command == "voice-forget-all":
        if cfg.ssd_sessions and cfg.ssd_volume and not cfg.ssd_volume.exists():
            print("Disk eksternal tidak terpasang: sambungkan dulu agar sidik suara di sana ikut terhapus.", file=sys.stderr)
            return 1
        # Off first: a run already busy re-reads the setting before it writes (pipeline.voice_enabled).
        save_settings(cfg.state_dir, replace(load_settings(cfg.state_dir), voice_suggest=False))
        print(f"{voices.forget_all(sessions)} meeting tanpa sidik suara lagi")
    elif args.command == "voices-backfill":
        embedder = make_voice_embedder(cfg)
        if embedder is None:
            print("fitur kenali suara mati atau model belum terpasang", file=sys.stderr)
            return 1
        with worker_lock(cfg) as acquired:
            if not acquired:
                return BUSY
            print(f"{backfill_voices(cfg, JobStore(cfg.state_dir / 'jobs.sqlite'), embedder, limit=args.limit)} meeting diproses")
    return 0


def notify(message: str) -> None:
    message = tr(message)
    safe = message.replace("\\", "\\\\").replace('"', '\\"')[:200]
    subprocess.run(["osascript", "-e", f'display notification "{safe}" with title "MeetRecorder"'], check=False)


def lark_folder_command(cfg: Config, action: str, apply: bool) -> int:
    try:
        folder = ensure_folder(cfg.lark_bin, cfg.state_dir)
        if action == "show":
            print(json.dumps(folder, ensure_ascii=False))
            return 0
        docs = doc_files_in_root(cfg.lark_bin)
        for doc in docs:
            print(f"{doc['token']}  {doc['name']}")
        if not apply:
            print(f"{len(docs)} doc di akar Drive; jalankan dengan --apply untuk memindahkan ke {folder['name']}")
            return 0
        moved = set(move_docs(cfg.lark_bin, docs, folder["token"]))
    except (LarkError, KeyError, OSError, subprocess.SubprocessError, ValueError) as exc:
        print(f"folder Lark: {exc}", file=sys.stderr)
        return 1
    # Sessions whose doc moved now show the folder in the window.
    for session_dir in recorded_sessions(cfg.session_roots):
        state = load_published(session_dir)
        if state.get("doc_id") in moved:
            state["folder"] = {"name": folder["name"], "url": folder["url"]}
            state.pop("folder_error", None)
            save_published(session_dir, state)
    print(f"{len(moved)} dari {len(docs)} doc dipindahkan ke {folder['name']}")
    return 0 if len(moved) == len(docs) else 1


def run_once(cfg: Config) -> int:
    with worker_lock(cfg) as acquired:
        if not acquired:
            return 0  # previous run still busy
        jobs = JobStore(cfg.state_dir / "jobs.sqlite")
        diarizer = None
        voice_embed = None
        if cfg.ssd_sessions and cfg.ssd_volume:
            relocate(cfg.internal_sessions, cfg.ssd_sessions, cfg.ssd_volume)
        for session_dir in recorded_sessions(cfg.session_roots):
            meta = load_meta(session_dir)
            if jobs.stage(meta.id) in DONE_STAGES or jobs.attempts(meta.id) >= cfg.max_attempts:
                continue
            try:
                diarizer = diarizer or make_diarizer(cfg)
                voice_embed = voice_embed or _quiet(make_voice_embedder, cfg)
                context = (fetch_context(cfg, meta.started_at, meta.ended_at, meta.app)
                           if calendar_usable(session_dir) else None)
                if context is None and (title := imported_title(session_dir)):
                    context = MeetingContext(title, (), (), "import")
                process_session(session_dir, cfg, jobs, diarizer=diarizer, context=context, voice_embed=voice_embed)
                notify(f"Transkrip siap: {meta.id}")
            except Exception as exc:  # keep going with other sessions
                jobs.mark(meta.id, session_dir, "failed", error=repr(exc))
                if jobs.attempts(meta.id) >= cfg.max_attempts:
                    notify(f"Gagal memproses {meta.id}: {exc}")
        follow_up(cfg, recorded_sessions(cfg.session_roots), load_lark_config(cfg.state_dir), notify)
        if cfg.voice_suggest:
            embedder = voice_embed or _quiet(make_voice_embedder, cfg)
            if embedder is not None:
                _quiet(backfill_voices, cfg, jobs, embedder)
        for audio in expired_audio(cfg.session_roots, datetime.now(timezone.utc), cfg.retention_days,
                                   is_done=lambda sid: jobs.stage(sid) in DONE_STAGES):
            audio.unlink()
        jobs.close()
    return 0


def _resolve_meeting(cfg: Config, target: str, include_private: bool):
    from meetworker import history

    found = history.meetings(cfg.session_roots, include_private=include_private)
    if target == "latest":
        return found[0] if found else None
    return next((m for m in found if m.meta.id == target), None)


def _format_show_md(m, detail: dict, sliced: list[dict] | None, include_notes: bool) -> str:
    out = [f"# {m.title}", "", f"_{detail['date']} · {m.meta.app}_"]
    if include_notes:
        if detail.get("has_summary"):
            if detail.get("chapters"):
                out += ["", "## Bab", ""]
                for ch in detail["chapters"]:
                    span = f"[{ch['start']}–{ch['end']}] " if ch.get("start") or ch.get("end") else ""
                    desc = f" — {ch['summary']}" if ch.get("summary") else ""
                    out.append(f"- {span}**{ch['title']}**{desc}")
            out += ["", "## Ringkasan", ""] + ([f"- {p}" for p in detail.get("summary", [])] or ["Tidak ada."])
            out += ["", "## Keputusan", ""] + ([f"- {p}" for p in detail.get("decisions", [])] or ["Tidak ada."])
            out += ["", "## Action item", ""]
            items = detail.get("action_items", [])
            for item in items:
                done = "x" if item.get("done") else " "
                meta = " · ".join(p for p in (item.get("owner"), item.get("due") and f"tenggat {item['due']}", item.get("priority")) if p)
                out.append(f"- [{done}] {item['title']}" + (f" — {meta}" if meta else ""))
            if not items:
                out.append("Tidak ada.")
        else:
            out += ["", f"_Ringkasan: {detail.get('summary_status', 'belum ada')}_"]
    if sliced is not None:
        out += ["", "## Transkrip", ""]
        for line in sliced:
            out.append(f"**[{line['at']}] {line['speaker']}:** {line['text']}  ")
    return "\n".join(out).rstrip()


def _format_show_text(m, detail: dict, sliced: list[dict] | None, include_notes: bool) -> str:
    dur = f"{detail['duration_min']} mnt" if detail.get("duration_min") is not None else "-"
    out = [f"{m.title} ({m.meta.id})", f"{detail['date']} · {dur} · {m.meta.app} · {m.meta.visibility or '-'}"]
    if include_notes:
        if detail.get("has_summary"):
            if detail.get("chapters"):
                out += ["", "Bab:"]
                for ch in detail["chapters"]:
                    span = f"[{ch['start']}–{ch['end']}] " if ch.get("start") or ch.get("end") else ""
                    desc = f" — {ch['summary']}" if ch.get("summary") else ""
                    out.append(f"  {ch['index']}. {span}{ch['title']}{desc}")
            out += ["", "Ringkasan:"] + [f"  - {p}" for p in detail.get("summary", [])]
            if detail.get("decisions"):
                out += ["", "Keputusan:"] + [f"  - {d}" for d in detail["decisions"]]
            if detail.get("action_items"):
                out += ["", "Action item:"]
                for item in detail["action_items"]:
                    mark = "x" if item.get("done") else " "
                    owner = f" ({item['owner']})" if item.get("owner") else ""
                    due = f" [tenggat {item['due']}]" if item.get("due") else ""
                    out.append(f"  [{mark}] {item['title']}{owner}{due}")
        else:
            out += ["", f"Ringkasan: {detail.get('summary_status', 'belum ada')}"]
    if sliced is not None:
        out += ["", "Transkrip:"]
        if sliced:
            out += [f"[{line['at']}] {line['speaker']}: {line['text']}" for line in sliced]
        else:
            out.append("  (tidak ada baris yang cocok)")
    return "\n".join(out)


def meetings_command(cfg: Config, args) -> int:
    from meetworker import history

    if args.meetings_command == "list":
        found = history.meetings(cfg.session_roots, days=args.days, include_private=args.include_private)
        rows = [m.row() for m in found]
        if args.query.strip():
            q = args.query.casefold()
            rows = [r for r in rows if q in r["title"].casefold()]
        rows = rows[:args.limit]
        if args.json:
            print(json.dumps(rows, ensure_ascii=False, indent=2))
            return 0
        if not rows:
            print("Tidak ada meeting.")
            return 0
        for r in rows:
            dur = f"{r['duration_min']}m" if r["duration_min"] is not None else "-"
            priv = " [privat]" if r["visibility"] == "privat" else ""
            print(f"{r['id']}  {r['date'][:16]}  {dur:>4}  {r['title']}{priv}")
        return 0

    if args.meetings_command == "search":
        found = history.meetings(cfg.session_roots, days=args.days, include_private=args.include_private)
        hits = history.search(found, args.query, limit=args.limit, state_dir=cfg.state_dir,
                              include_private=args.include_private)
        if args.json:
            print(json.dumps(hits, ensure_ascii=False, indent=2))
            return 0
        if not hits:
            print("Tidak ada hasil.")
            return 0
        for h in hits:
            at = f"[{h['at']}] " if h.get("at") else ""
            who = f"{h['speaker']}: " if h.get("speaker") else ""
            print(f"[{h['where']}] {h['title']} ({h['meeting_id']}, {h['date']}) {at}{who}{h['text']}")
        return 0

    m = _resolve_meeting(cfg, args.target, args.include_private)
    if m is None:
        print(f"meeting {args.target} tidak ditemukan", file=sys.stderr)
        return 1

    if args.meetings_command == "chapters":
        chaps = history.chapters(m)
        if args.json:
            print(json.dumps(chaps, ensure_ascii=False, indent=2))
            return 0
        if not chaps:
            print("Belum ada chapter.")
            return 0
        for ch in chaps:
            span = f"[{ch['start']}–{ch['end']}] " if ch.get("start") or ch.get("end") else ""
            desc = f" — {ch['summary']}" if ch.get("summary") else ""
            print(f"{ch['index']}. {span}{ch['title']}{desc}")
        return 0

    if args.meetings_command == "show":
        detail = history.detail(m, include_transcript=False)
        sliced: list[dict] | None = None
        if not args.no_transcript:
            try:
                sliced = history.transcript_slice(
                    m,
                    from_time=args.from_time,
                    to_time=args.to_time,
                    speaker=args.speaker,
                    chapter=args.chapter,
                )
            except ValueError as exc:
                print(str(exc), file=sys.stderr)
                return 1
        if args.json:
            payload = m.row() if args.no_notes else dict(detail)
            if sliced is not None:
                payload["lines"] = sliced
                payload["transcript"] = "\n".join(f"[{l['at']}] {l['speaker']}: {l['text']}" for l in sliced)
            print(json.dumps(payload, ensure_ascii=False, indent=2))
            return 0
        if args.md:
            print(_format_show_md(m, detail, sliced, include_notes=not args.no_notes))
            return 0
        print(_format_show_text(m, detail, sliced, include_notes=not args.no_notes))
        return 0

    return 1


def main(argv: list[str] | None = None, cfg: Config | None = None) -> int:
    parser = argparse.ArgumentParser(prog="meetworker")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("run-once", help="process all finished sessions, follow up, then apply retention")
    one = sub.add_parser("transcribe", help="(re)process one session folder")
    one.add_argument("session_dir", type=Path)
    one.add_argument("--force", action="store_true", help="redo the transcript even if one exists")
    render = sub.add_parser("render", help="rewrite transcript.md from transcript.json + annotations.json")
    render.add_argument("session_dir", type=Path)
    summarize = sub.add_parser("summarize", help="(re)make summary.json with claude -p")
    summarize.add_argument("--template", help="template id for this meeting, or 'auto' (from the title)")
    ag = sub.add_parser("agenda", help="calendar events for the schedule view → agenda.json")
    ag.add_argument("--start", help="first day, YYYY-MM-DD (default: Monday of this week)")
    ag.add_argument("--days", type=int, default=7)
    exp = sub.add_parser("export", help="one meeting as Markdown, HTML or Word")
    exp.add_argument("session_dir", type=Path)
    exp.add_argument("--format", choices=["md", "html", "docx"], required=True)
    exp.add_argument("--out", type=Path, required=True)
    exp.add_argument("--no-transcript", action="store_true")
    vsug = sub.add_parser("voice-suggest", help="names suggested by voice for one meeting → --out JSON")
    vsug.add_argument("session_dir", type=Path)
    vsug.add_argument("--out", type=Path, required=True)
    vrej = sub.add_parser("voice-reject", help="'not this person': never suggest NAME for LABEL in this meeting again")
    vrej.add_argument("session_dir", type=Path)
    vrej.add_argument("--label", required=True)
    vrej.add_argument("--name", required=True)
    vppl = sub.add_parser("voice-people", help="people with a voiceprint → --out JSON")
    vppl.add_argument("--out", type=Path, required=True)
    vfor = sub.add_parser("voice-forget", help="stop recognising NAME by voice (--undo allows it again)")
    vfor.add_argument("--name", required=True)
    vfor.add_argument("--undo", action="store_true")
    sub.add_parser("voice-forget-all", help="delete every voice fingerprint and 'not this person' note")
    vbf = sub.add_parser("voices-backfill", help="fingerprints for already transcribed meetings that still have audio")
    vbf.add_argument("--limit", type=int, default=1000)
    askp = sub.add_parser("ask", help="answer a question about your meetings → --out JSON (needs the summary engine)")
    askp.add_argument("--question", required=True)
    askp.add_argument("--out", type=Path, required=True)
    askp.add_argument("--days", type=int, default=60)
    askp.add_argument("--include-private", action="store_true")
    draftp = sub.add_parser("draft-followup", help="draft a short follow-up message for one action item → --out JSON")
    draftp.add_argument("session_dir", type=Path)
    draftp.add_argument("--item", required=True)
    draftp.add_argument("--out", type=Path, required=True)
    draftp.add_argument("--previous", default="", help="the last draft: write a different wording")
    mcp = sub.add_parser("mcp", help="MCP server on stdio: lets Claude Code / Codex read the meeting library")
    mcp.add_argument("--include-private", action="store_true", help="also expose meetings recorded as privat")
    mtg = sub.add_parser("meetings", help="browse, search, and read meeting transcripts and chapters")
    mtg_sub = mtg.add_subparsers(dest="meetings_command", required=True)
    mlist = mtg_sub.add_parser("list", help="list meetings (newest first)")
    mlist.add_argument("--days", type=int)
    mlist.add_argument("--query", default="")
    mlist.add_argument("--limit", type=int, default=50)
    mlist.add_argument("--include-private", action="store_true")
    mlist.add_argument("--json", action="store_true")
    mshow = mtg_sub.add_parser("show", help="show summary and/or filtered transcript for one meeting")
    mshow.add_argument("target", help="meeting id or 'latest'")
    mshow_fmt = mshow.add_mutually_exclusive_group()
    mshow_fmt.add_argument("--md", action="store_true")
    mshow_fmt.add_argument("--json", action="store_true")
    mshow.add_argument("--from", dest="from_time")
    mshow.add_argument("--to", dest="to_time")
    mshow.add_argument("--speaker")
    mshow.add_argument("--chapter", type=int)
    mshow.add_argument("--no-notes", action="store_true")
    mshow.add_argument("--no-transcript", action="store_true")
    mshow.add_argument("--include-private", action="store_true")
    msearch = mtg_sub.add_parser("search", help="ranked search across transcripts, summaries, chapters, and action items")
    msearch.add_argument("query")
    msearch.add_argument("--days", type=int)
    msearch.add_argument("--limit", type=int, default=30)
    msearch.add_argument("--include-private", action="store_true")
    msearch.add_argument("--json", action="store_true")
    mchap = mtg_sub.add_parser("chapters", help="list chronological topic chapters of one meeting")
    mchap.add_argument("target", help="meeting id or 'latest'")
    mchap.add_argument("--json", action="store_true")
    mchap.add_argument("--include-private", action="store_true")
    sub.add_parser("templates-list", help="write templates-all.json (built-in + own) for the window")
    tset = sub.add_parser("template-set", help="add or change one of your own summary templates")
    tset.add_argument("--id", help="existing own template to change (omit to add a new one)")
    tset.add_argument("--name", required=True)
    tset.add_argument("--keywords", default="", help="comma-separated words in a meeting title that pick this template")
    tset.add_argument("--instructions", required=True)
    trm = sub.add_parser("template-remove", help="delete one of your own templates")
    trm.add_argument("--id", required=True)
    summarize.add_argument("session_dir", type=Path)
    publish = sub.add_parser("publish", help="create the Lark doc and mention Hermes (user-triggered)")
    publish.add_argument("session_dir", type=Path)
    publish.add_argument("--again", action="store_true", help="send one more mention for the same doc")
    publish.add_argument("--personal", action="store_true", help="only create the private doc: no group share, no Hermes")
    publish.add_argument("--routine", action="store_true", help="also append the notes to the team's running doc")
    nowm = sub.add_parser("now-meeting", help="title of the calendar event happening now → now-meeting.json")
    nowm.add_argument("--app", default="app")
    sub.add_parser("setup-status", help="check tools, models, agent and profile → setup.json")
    mdl = sub.add_parser("models-download", help="download the speech models (resumable, verified)")
    mdl.add_argument("--only", help="a model id (whisper, vad, segmentation, embedding) or group (diarization)")
    sub.add_parser("agent-install", help="install and load the background worker (launchd)")
    sub.add_parser("agent-uninstall", help="unload and remove the background worker")
    sub.add_parser("settings-show", help="print settings.json (defaults filled in)")
    sset = sub.add_parser("settings-set", help="change settings.json; an empty value clears a path")
    sset.add_argument("--user-name")
    sset.add_argument("--external-sessions-dir")
    sset.add_argument("--models-dir")
    sset.add_argument("--worker-dir")
    sset.add_argument("--detect-apps", help="comma-separated app ids, e.g. arc,lark,chrome")
    sset.add_argument("--retention-days", type=int)
    sset.add_argument("--summary-engine", choices=["claude", "codex", "api", "openai_compat"])
    sset.add_argument("--api-model", choices=list(API_MODELS))
    sset.add_argument("--openai-base-url", help="base URL for OpenAI-compatible / Ollama / LM Studio")
    sset.add_argument("--openai-model", help="model name for OpenAI-compatible / Ollama / LM Studio")
    sset.add_argument("--redact", choices=["on", "off"], help="mask sensitive data before summarising")
    sset.add_argument("--summary-language", choices=["id", "en"])
    sset.add_argument("--stt-language", help="Whisper language code (e.g. auto, id, en, ja) or 'default'")
    sset.add_argument("--ui-language", choices=["system", "id", "en"])
    sset.add_argument("--voice-suggest", choices=["on", "off"], help="suggest participant names by voice")
    sset.add_argument("--auto-save-lark", choices=["on", "off"],
                      help="full edition: save every new meeting to a private Lark doc (no group, no Hermes)")
    lf = sub.add_parser("lark-folder", help="the MeetRecorder folder in Lark Drive")
    lf.add_argument("action", choices=["show", "move-old"])
    lf.add_argument("--apply", action="store_true", help="move-old: actually move (default: list only)")
    sub.add_parser("connections", help="check Claude / Lark / Google sign-in → connections.json")
    imp = sub.add_parser("import", help="add an audio/video file recorded elsewhere as a session (processed next run)")
    imp.add_argument("file", type=Path)
    imp.add_argument("--visibility", choices=["tim", "privat"], default="tim")
    imp.add_argument("--title")
    sub.add_parser("api-key-set", help="store the Anthropic API key read from stdin in the Keychain")
    sub.add_parser("api-key-delete", help="remove the stored Anthropic API key")
    sub.add_parser("openai-key-set", help="store the OpenAI-compatible API key read from stdin in the Keychain")
    sub.add_parser("openai-key-delete", help="remove the stored OpenAI-compatible API key")
    rplan = sub.add_parser("routine-plan", help="dry run: where the team-doc notes would be written")
    rplan.add_argument("session_dir", type=Path)
    rwrite = sub.add_parser("routine-write", help="append not-yet-written notes to the team's running doc")
    rwrite.add_argument("session_dir", type=Path)
    rsetup = sub.add_parser("routine-setup", help="add/replace a recurring-meeting doc rule")
    for name in ("name", "match-title", "wiki-space-id", "wiki-parent-node"):
        rsetup.add_argument(f"--{name}", required=True)
    rsetup.add_argument("--link-category", default="Next")
    rsetup.add_argument("--doc-title-format", default="{month} {year}")
    rsetup.add_argument("--date-format", default="%d/%m/%Y")
    rremove = sub.add_parser("routine-remove", help="delete a recurring-meeting doc rule")
    rremove.add_argument("--name", required=True)
    rresolve = sub.add_parser("routine-resolve", help="turn a pasted wiki link into space + folder (→ routine-resolve.json)")
    rresolve.add_argument("--url", required=True)
    setup = sub.add_parser("lark-setup", help="save the Lark group / Hermes ids used by publish")
    for name in ("chat-id", "chat-name", "hermes-open-id", "hermes-name", "hermes-app-id", "user-name"):
        setup.add_argument(f"--{name}", required=True)
    setup.add_argument("--folder-token")
    args = parser.parse_args(argv)

    cfg = cfg or default_config()
    if args.command == "run-once":
        return run_once(cfg)
    if args.command == "now-meeting":
        context = fetch_context(cfg, datetime.now(timezone.utc), None, args.app)
        cfg.state_dir.mkdir(parents=True, exist_ok=True)
        (cfg.state_dir / "now-meeting.json").write_text(json.dumps(
            {"title": context.title if context else None, "attendees": len(context.attendees) if context else 0},
            ensure_ascii=False), encoding="utf-8")
        return 0
    if args.command == "setup-status":
        report = setup_status(cfg)
        write_setup(cfg.state_dir, report)
        print(json.dumps(report, ensure_ascii=False, indent=2))
        return 0
    if args.command == "models-download":
        return download_models(cfg, args.only)
    if args.command in ("agent-install", "agent-uninstall"):
        return manage_agent(cfg, install=args.command == "agent-install")
    if args.command in ("settings-show", "settings-set"):
        current = load_settings(cfg.state_dir)
        if args.command == "settings-set":
            def path_or_none(value: str | None, old):
                return old if value is None else (Path(value).expanduser() if value else None)

            current = replace(
                current,
                user_name=current.user_name if args.user_name is None else (args.user_name.strip() or None),
                external_sessions_dir=path_or_none(args.external_sessions_dir, current.external_sessions_dir),
                models_dir=path_or_none(args.models_dir, current.models_dir),
                worker_dir=path_or_none(args.worker_dir, current.worker_dir),
                detect_apps=current.detect_apps if args.detect_apps is None else tuple(
                    a.strip() for a in args.detect_apps.split(",") if a.strip()),
                detect_confirmed=current.detect_confirmed or args.detect_apps is not None,
                retention_days=current.retention_days if args.retention_days is None else args.retention_days,
                summary_engine=args.summary_engine or current.summary_engine,
                api_model=args.api_model or current.api_model,
                openai_base_url=(current.openai_base_url if args.openai_base_url is None
                                 else (args.openai_base_url.strip() or current.openai_base_url)),
                openai_model=(current.openai_model if args.openai_model is None
                              else (args.openai_model.strip() or current.openai_model)),
                redact=current.redact if args.redact is None else args.redact == "on",
                summary_language=args.summary_language or current.summary_language,
                stt_language=(current.stt_language if args.stt_language is None
                              else (None if args.stt_language in ("", "default") else args.stt_language.strip())),
                ui_language=current.ui_language if args.ui_language is None else (None if args.ui_language == "system" else args.ui_language))
            if args.voice_suggest is not None:
                current = replace(current, voice_suggest=args.voice_suggest == "on")
            if args.auto_save_lark is not None:
                on = args.auto_save_lark == "on"
                since = (current.auto_save_since if current.auto_save_lark
                         else datetime.now(timezone.utc).isoformat(timespec="seconds")) if on else None
                current = replace(current, auto_save_lark=on, auto_save_since=since)
            save_settings(cfg.state_dir, current)
        print(json.dumps(settings_dict(current), ensure_ascii=False, indent=2))
        return 0
    if args.command.startswith("voice"):
        return voice_command(cfg, args)
    if args.command in ("ask", "draft-followup"):
        from meetworker import assist
        lark_config = load_lark_config(cfg.state_dir)
        user = resolve_user_name(cfg.user_name, lark_config)
        workdir = cfg.state_dir / "claude-work"
        words = load_secret_words(cfg.state_dir)
        if args.command == "ask":
            result = assist.ask(cfg.session_roots, args.question, cfg.summary, user, workdir, days=args.days,
                                include_private=args.include_private, redact=cfg.redact, secret_words=words,
                                language=cfg.summary_language, state_dir=cfg.state_dir)
        else:
            result = assist.draft_followup(args.session_dir, args.item, cfg.summary, user, workdir,
                                           previous=args.previous, redact=cfg.redact, secret_words=words,
                                           language=cfg.summary_language)
        assist.write_result(args.out, result)
        if not result["ok"]:
            print(result.get("error") or "gagal", file=sys.stderr)
        return 0 if result["ok"] else 1
    if args.command == "agenda":
        from meetworker.agenda import build_agenda, write_agenda
        today = datetime.now().astimezone().replace(hour=0, minute=0, second=0, microsecond=0)
        start = (datetime.fromisoformat(args.start).replace(tzinfo=today.tzinfo) if args.start
                 else today - timedelta(days=today.weekday()))
        write_agenda(cfg.state_dir, build_agenda(cfg, start, args.days))
        return 0
    if args.command == "export":
        from meetworker.export import export
        try:
            export(args.session_dir, args.format, args.out, not args.no_transcript)
        except (OSError, ValueError, KeyError) as exc:
            print(str(exc), file=sys.stderr)
            return 1
        return 0
    if args.command == "mcp":
        from meetworker.mcp_server import serve
        return serve(cfg, args.include_private)
    if args.command == "meetings":
        return meetings_command(cfg, args)
    if args.command == "templates-list":
        write_catalog(cfg.state_dir)
        return 0
    if args.command == "template-set":
        try:
            upsert(cfg.state_dir, args.name, args.instructions, args.keywords.split(","), args.id)
        except ValueError as exc:
            print(str(exc), file=sys.stderr)
            return 1
        return 0
    if args.command == "template-remove":
        remove(cfg.state_dir, args.id)
        return 0
    if args.command == "import":
        try:
            session = import_file(cfg, args.file, args.visibility, args.title)
        except (ImportError_, OSError, subprocess.SubprocessError, ValueError) as exc:
            print(str(exc), file=sys.stderr)
            return 1
        print(json.dumps({"session_dir": str(session), "id": session.name}))
        return 0
    if args.command == "api-key-set":
        try:
            store_api_key(sys.stdin.read())
        except (ValueError, OSError) as exc:
            print(str(exc), file=sys.stderr)
            return 1
        return 0
    if args.command == "api-key-delete":
        delete_api_key()
        return 0
    if args.command == "openai-key-set":
        try:
            store_openai_api_key(sys.stdin.read())
        except (ValueError, OSError) as exc:
            print(str(exc), file=sys.stderr)
            return 1
        return 0
    if args.command == "openai-key-delete":
        delete_openai_api_key()
        return 0
    if args.command == "lark-folder":
        return lark_folder_command(cfg, args.action, args.apply)
    if args.command == "connections":
        record = check_connections(cfg)
        write_connections(cfg.state_dir, record)
        print(json.dumps(record, ensure_ascii=False, indent=2))
        return 0
    if args.command == "routine-setup":
        rule = RoutineRule(args.name, args.match_title, args.wiki_space_id, args.wiki_parent_node,
                           doc_title_format=args.doc_title_format, date_format=args.date_format,
                           link_category=args.link_category)
        save_routines(cfg.state_dir, [r for r in load_routines(cfg.state_dir) if r.name != rule.name] + [rule])
        print(cfg.state_dir / "routines.json")
        return 0
    if args.command == "routine-remove":
        save_routines(cfg.state_dir, [r for r in load_routines(cfg.state_dir) if r.name != args.name])
        return 0
    if args.command == "routine-resolve":
        try:
            answer = {"ok": True, **resolve_wiki_link(cfg.lark_bin, args.url)}
        except (ValueError, LarkError, OSError, subprocess.SubprocessError) as exc:
            answer = {"ok": False, "error": str(exc)[:300]}
        cfg.state_dir.mkdir(parents=True, exist_ok=True)
        (cfg.state_dir / "routine-resolve.json").write_text(json.dumps(answer, ensure_ascii=False), encoding="utf-8")
        return 0
    if args.command == "routine-plan":
        from meetworker.summarize import load_summary

        info = (load_summary(args.session_dir) or {}).get("routine")
        if not info or not info.get("doc_id"):
            print(f"bukan meeting rutin / {(info or {}).get('error')}", file=sys.stderr)
            return 2
        page = fetch_page(cfg.lark_bin, info["doc_id"])
        written = (load_published(args.session_dir).get("routine") or {}).get("written", [])
        try:
            ops = plan(page, info["date_heading"], info.get("sections") or [], written)
        except LookupError as exc:
            print(f"doc rutin: {exc}", file=sys.stderr)
            return 3
        from meetworker.routines import block_text

        for op in ops:
            print(f"[{op['category']}] setelah: {block_text(page.blocks[op['anchor_id']])[:60]!r}")
            for text in op["texts"]:
                print(f"    + 🤖 {text}")
        return 0
    if args.command == "lark-setup":
        save_lark_config(cfg.state_dir, LarkConfig(args.chat_id, args.chat_name, args.hermes_open_id, args.hermes_name,
                                                   args.hermes_app_id, args.user_name, args.folder_token))
        print(cfg.state_dir / "lark.json")
        return 0
    with worker_lock(cfg) as acquired:
        if not acquired:
            print("worker sedang sibuk, coba lagi sebentar", file=sys.stderr)
            return BUSY
        if args.command == "render":
            render_session(args.session_dir)
            return 0
        if args.command == "summarize":
            if args.template:
                set_choice(args.session_dir, None if args.template == "auto" else args.template)
            lark_config = load_lark_config(cfg.state_dir)
            record = summarize_session(args.session_dir, cfg.claude_bin, resolve_user_name(cfg.user_name, lark_config),
                                       cfg.state_dir / "claude-work", routine=routine_for(cfg, args.session_dir),
                                       engine=cfg.summary, state_dir=cfg.state_dir, redact=cfg.redact,
                                       secret_words=load_secret_words(cfg.state_dir), language=cfg.summary_language)
            if record["status"] != "ok":
                print(f"ringkasan {record['status']}: {record['error']}", file=sys.stderr)
                return 1
            return 0
        if args.command == "publish":
            lark_config = load_lark_config(cfg.state_dir)
            user = resolve_user_name(cfg.user_name, lark_config)
            if lark_config:
                lark_config = replace(lark_config, user_name=user)
            elif args.personal:
                lark_config = LarkConfig("", "", "", "", "", user)   # a private doc needs no group or Hermes
            else:
                print("belum ada lark.json — jalankan meetworker lark-setup", file=sys.stderr)
                return 2
            try:
                folder, folder_error = None, None
                if not load_published(args.session_dir).get("doc_id"):
                    lark_config, folder, folder_error = with_folder(cfg.lark_bin, cfg.state_dir, lark_config)
                state = publish_session(args.session_dir, cfg.lark_bin, lark_config, again=args.again,
                                        hermes=not args.personal, folder=folder, folder_error=folder_error,
                                        edition=cfg.edition)
            except (LarkError, ValueError) as exc:
                print(f"gagal kirim: {exc}", file=sys.stderr)
                return 1
            print(state["doc_url"])
            if args.routine:
                # The doc and mention are out already: a routine failure must not read as "not sent" (exit 3).
                try:
                    write_routine(args.session_dir, cfg.lark_bin)
                except (LookupError, LarkError, ValueError) as exc:
                    print(f"terkirim, tapi doc rutin gagal ditulis: {exc}", file=sys.stderr)
                    return 3
            return 0
        if args.command == "routine-write":
            try:
                write_routine(args.session_dir, cfg.lark_bin)
            except (LookupError, LarkError, ValueError) as exc:
                print(f"doc rutin: {exc}", file=sys.stderr)
                return 3
            return 0
        jobs = JobStore(cfg.state_dir / "jobs.sqlite")
        meta = load_meta(args.session_dir)
        context = fetch_context(cfg, meta.started_at, meta.ended_at, meta.app)
        print(f"Kalender: {context.title!r} ({context.source}, {len(context.attendees)} undangan)" if context
              else "Kalender: tidak ada event yang cocok")
        process_session(args.session_dir, cfg, jobs, diarizer=make_diarizer(cfg), force=args.force, context=context,
                        voice_embed=_quiet(make_voice_embedder, cfg))
        print(args.session_dir / "transcript.md")
        return 0


if __name__ == "__main__":
    sys.exit(main())
