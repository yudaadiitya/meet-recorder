"""Send a reviewed meeting to Lark: create the doc, share it (tim), mention Hermes, then watch for its reply.

Every step is recorded in `<session>/published.json` right away, so a crash or retry never creates a
second doc or a second mention. Sharing and the Hermes mention only ever follow the user's click; the private
doc alone may also be made by the background worker (`auto_save_lark`, full edition, followup.py).
"""

import json
import os
import subprocess
from dataclasses import replace
from datetime import datetime, timezone
from pathlib import Path

from meetworker.annotations import apply, is_off_record, load_annotations
from meetworker.lark import LarkConfig, LarkError, Run, lark
from meetworker.lark_folder import ensure_folder
from meetworker.lark_doc import doc_title, mention_text, render_doc
from meetworker.routines import norm, write_sections
from meetworker.session import load_meta
from meetworker.summarize import load_summary
from meetworker.transcript import load_segments

FILENAME = "published.json"


def load_published(session_dir: Path) -> dict:
    path = session_dir / FILENAME
    return json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}


def save_published(session_dir: Path, state: dict) -> None:
    path = session_dir / FILENAME
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, path)


def _now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def with_folder(lark_bin: str, state_dir: Path, config: LarkConfig,
                run: Run = subprocess.run) -> tuple[LarkConfig, dict | None, str | None]:
    """Meeting docs go to Drive › MeetRecorder; without folder permission, the Drive root (with a note why)."""
    try:
        folder = config.folder_token and {"token": config.folder_token} or ensure_folder(lark_bin, state_dir, run=run)
    except (LarkError, KeyError, OSError, subprocess.SubprocessError, ValueError) as exc:
        return config, None, f"folder MeetRecorder tidak bisa dibuat ({exc}) — doc disimpan di akar Drive"
    return replace(config, folder_token=folder["token"]), folder, None


def created_doc(created: dict) -> tuple[str, str]:
    """(doc id, url) from `docs +create`: lark-cli 1.0.9x answers {document: {document_id, url}}, older ones
    {doc_id, doc_url}."""
    doc = created.get("document") if isinstance(created.get("document"), dict) else created
    doc_id, doc_url = doc.get("document_id") or doc.get("doc_id"), doc.get("url") or doc.get("doc_url")
    if not doc_id or not doc_url:
        raise LarkError(f"Lark tidak mengembalikan dokumen: {json.dumps(created)[:200]}")
    return doc_id, doc_url


def publish_session(session_dir: Path, lark_bin: str, config: LarkConfig, run: Run = subprocess.run,
                    again: bool = False, hermes: bool = True, folder: dict | None = None,
                    folder_error: str | None = None, edition: str = "full") -> dict:
    """again=True sends one more mention (user clicked "Mention ulang"); the doc is reused.

    hermes=False ("Simpan ke Lark (pribadi)") only creates the doc: not shared, nobody mentioned. A later
    hermes=True call reuses that doc, shares it with the group and mentions Hermes."""
    meta = load_meta(session_dir)
    summary = load_summary(session_dir)
    if not summary or summary.get("status") != "ok":
        raise ValueError("ringkasan belum ada atau gagal — buat ringkasan dulu")
    raw = json.loads((session_dir / "transcript.json").read_text(encoding="utf-8"))
    title, attendees = raw.get("title"), list(raw.get("attendees") or [])
    state = load_published(session_dir)

    if not state.get("doc_id"):
        raw_segments, annotations = load_segments(session_dir / "transcript.json"), load_annotations(session_dir)
        # Off-the-record lines never reach the summary engine, and they stay out of the Lark doc too.
        kept = [seg for seg, raw_seg in zip(apply(raw_segments, annotations), raw_segments)
                if not is_off_record(raw_seg, annotations.off_record)]
        body = render_doc(meta, summary, kept, title, attendees, config.user_name, edition=edition,
                          off_record=len(raw_segments) - len(kept))
        args = ["docs", "+create", "--as", "user", "--title", doc_title(meta, summary, title),
                "--doc-format", "markdown", "--content", "-"]
        if config.folder_token:
            args += ["--parent-token", config.folder_token]
        doc_id, doc_url = created_doc(lark(lark_bin, args, run=run, stdin=body))
        state.update(doc_id=doc_id, doc_url=doc_url, created_at=_now(),
                     visibility=meta.visibility, shared=False)
        if folder and config.folder_token:
            state["folder"] = {"name": folder.get("name"), "url": folder.get("url")}
        elif folder_error:
            state["folder_error"] = folder_error
        save_published(session_dir, state)
    if not hermes:
        return state

    if meta.visibility == "tim" and not state.get("shared"):
        member = {"member_type": "openchat", "member_id": config.chat_id, "perm": "view"}
        lark(lark_bin, ["drive", "permission.members", "create", "--as", "user",
                        "--params", json.dumps({"token": state["doc_id"], "type": "docx", "need_notification": False}),
                        "--data", json.dumps(member)], run=run)
        state["shared"] = True
        save_published(session_dir, state)

    mentions = state.setdefault("mentions", [])
    if not mentions or again:
        key = f"meetrec-{meta.id}-{len(mentions) + 1}"
        text = mention_text(meta, config.hermes_open_id, config.hermes_name, state["doc_url"], title, again=bool(mentions))
        sent = lark(lark_bin, ["im", "+messages-send", "--as", "user", "--chat-id", config.chat_id,
                               "--idempotency-key", key, "--text", text], run=run)
        mentions.append({"message_id": sent["message_id"], "sent_at": _now()})
        state["ack"] = None
        save_published(session_dir, state)
    return state


def write_routine(session_dir: Path, lark_bin: str, run: Run = subprocess.run) -> dict:
    """Append the reviewed per-category notes to the team's running doc (append-only, idempotent).

    Raises LookupError/LarkError/ValueError with a readable message; progress is saved after every insert.
    """
    meta = load_meta(session_dir)
    if meta.visibility != "tim":
        raise ValueError("meeting privat tidak pernah ditulis ke doc tim")
    summary = load_summary(session_dir) or {}
    info = summary.get("routine")
    if not info or not info.get("doc_id"):
        raise ValueError((info or {}).get("error") or "meeting ini tidak cocok dengan aturan doc rutin")
    state = load_published(session_dir)
    target = state.setdefault("routine", {"doc_id": info["doc_id"], "doc_url": info.get("doc_url"),
                                          "doc_title": info["doc_title"], "date_heading": info["date_heading"],
                                          "written": [], "error": None})
    sections = list(info.get("sections") or [])
    link_category = info.get("link_category")
    if state.get("doc_url") and link_category and norm(link_category).lower() in {norm(c).lower() for c in info["categories"]}:
        sections.append({"category": link_category, "items": [
            {"text": f"Catatan lengkap & transkrip (MeetRecorder): {state['doc_url']}", "include": True}]})

    def on_written(entries: list[dict]) -> None:
        target["written"] = entries
        save_published(session_dir, state)

    try:
        write_sections(lark_bin, info["doc_id"], info["date_heading"], sections, target["written"], on_written, run=run)
        target["error"] = None
    except (LookupError, LarkError) as exc:
        target["error"] = str(exc)[:300]
        raise
    finally:
        target["written_at"] = _now()
        save_published(session_dir, state)
    return target


def find_ack(messages: list[dict], meeting_id: str, mentions: list[dict], hermes_app_id: str) -> dict | None:
    """Hermes answered the *latest* mention: a reply to it, or a message carrying `meetrec:<id>` sent after it.

    Earlier replies (e.g. to the first mention before a "Mention ulang") must not count.
    `create_time` from lark-cli is local wall time with minute precision ("2026-10-01 21:22").
    """
    if not mentions:
        return None
    latest = mentions[-1]
    since = datetime.fromisoformat(latest["sent_at"]).astimezone().strftime("%Y-%m-%d %H:%M")
    tag = f"meetrec:{meeting_id}"
    for m in messages:
        if (m.get("sender") or {}).get("id") != hermes_app_id:
            continue
        replied = m.get("reply_to") == latest["message_id"]
        tagged_after = tag in str(m.get("content", "")) and str(m.get("create_time", "")) >= since
        if replied or tagged_after:
            return {"message_id": m["message_id"], "at": m.get("create_time"),
                    "preview": str(m.get("content", ""))[:200]}
    return None


def check_ack(session_dir: Path, lark_bin: str, config: LarkConfig, run: Run = subprocess.run) -> dict | None:
    state = load_published(session_dir)
    mentions = state.get("mentions") or []
    if not mentions or state.get("ack"):
        return state.get("ack")
    data = lark(lark_bin, ["im", "+chat-messages-list", "--as", "user", "--chat-id", config.chat_id,
                           "--page-size", "50"], run=run)
    ack = find_ack(data.get("messages") or data.get("items") or [], load_meta(session_dir).id, mentions,
                   config.hermes_app_id)
    if ack:
        state["ack"] = ack
        save_published(session_dir, state)
    return ack
