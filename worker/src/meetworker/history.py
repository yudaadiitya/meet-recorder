"""Read-only questions over every meeting in the library: list, read one, search, open action items.

Used by the MCP server (`meetworker mcp`) so Claude Code, Codex or another agent can ask "what did we decide about X
last week?". Speaker names and transcript corrections from the window are applied. Private meetings are left out
unless the caller asks for them (they then carry `visibility: privat`).
"""

import json
import math
import re
import sqlite3
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path

from meetworker.annotations import apply, is_off_record, load_annotations
from meetworker.search_index import INDEX_FILENAME, SearchIndex
from meetworker.session import SessionMeta, load_meta, recorded_sessions
from meetworker.transcript import fmt_ts, load_segments

_TIME_RE = re.compile(r"^\d+(?:\.\d+)?$")


@dataclass(frozen=True)
class Meeting:
    dir: Path
    meta: SessionMeta
    title: str
    summary: dict | None

    @property
    def private(self) -> bool:
        return self.meta.visibility == "privat"

    def row(self) -> dict:
        s = self.summary if self.summary and self.summary.get("status") == "ok" else None
        ended = self.meta.ended_at
        return {"id": self.meta.id, "title": self.title, "date": self.meta.started_at.astimezone().isoformat(timespec="minutes"),
                "duration_min": round((ended - self.meta.started_at).total_seconds() / 60) if ended else None,
                "app": self.meta.app, "visibility": self.meta.visibility,
                "has_summary": s is not None, "action_items": len(s.get("action_items", [])) if s else 0,
                "template": ((s or {}).get("template") or {}).get("name")}


def _json(path: Path) -> dict | None:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def meetings(roots: tuple[Path, ...], days: int | None = None, include_private: bool = False,
             now: datetime | None = None) -> list[Meeting]:
    """Newest first. Only meetings that have a transcript."""
    since = (now or datetime.now().astimezone()) - timedelta(days=days) if days else None
    found = []
    for session_dir in recorded_sessions(roots):
        transcript = _json(session_dir / "transcript.json")
        if transcript is None:
            continue
        try:
            meta = load_meta(session_dir)
        except (OSError, KeyError, ValueError):
            continue
        if since and meta.started_at < since:
            continue
        if meta.visibility == "privat" and not include_private:
            continue
        summary = _json(session_dir / "summary.json")
        title = transcript.get("title") or (summary or {}).get("title") or (_json(session_dir / "meta.json") or {}).get("title") or meta.id
        found.append(Meeting(session_dir, meta, title, summary))
    return sorted(found, key=lambda m: m.meta.started_at, reverse=True)


def parse_time(value: str | int | float) -> float:
    """Parse `ss`, `mm:ss`, or `hh:mm:ss` into seconds."""
    if isinstance(value, bool):
        raise ValueError(f"Format waktu tidak valid: {value!r}")
    if isinstance(value, (int, float)):
        sec = float(value)
        if not math.isfinite(sec) or sec < 0:
            raise ValueError(f"Format waktu tidak valid: {value!r}")
        return sec
    text = str(value).strip()
    if not text:
        raise ValueError("Format waktu tidak boleh kosong")
    if ":" not in text:
        if not _TIME_RE.fullmatch(text):
            raise ValueError(f"Format waktu tidak valid: {value!r}")
        return float(text)
    parts = text.split(":")
    if len(parts) not in (2, 3) or any(not p.isdigit() for p in parts):
        raise ValueError(f"Format waktu tidak valid: {value!r}")
    nums = [int(p) for p in parts]
    if len(nums) == 2:
        mm, ss = nums
        if ss >= 60:
            raise ValueError(f"Detik di luar rentang (0–59): {value!r}")
        return float(mm * 60 + ss)
    hh, mm, ss = nums
    if mm >= 60 or ss >= 60:
        raise ValueError(f"Menit/detik di luar rentang (0–59): {value!r}")
    return float(hh * 3600 + mm * 60 + ss)


def chapters(meeting: Meeting) -> list[dict]:
    """Chronological topic chapters from summary.json (empty list if absent or summary failed)."""
    s = meeting.summary if meeting.summary and meeting.summary.get("status") == "ok" else None
    if not s:
        return []
    raw = s.get("chapters")
    if not isinstance(raw, list):
        return []
    out: list[dict] = []
    for ch in raw:
        if not isinstance(ch, dict):
            continue
        title = str(ch.get("title") or "").strip()
        start = str(ch.get("start") or "").strip()
        end = str(ch.get("end") or "").strip()
        summary = str(ch.get("summary") or "").strip()
        if not (title or start or end or summary):
            continue
        out.append({
            "index": len(out) + 1,
            "title": title,
            "start": start,
            "end": end,
            "summary": summary,
        })
    return out


def lines(meeting: Meeting) -> list[dict]:
    """Lines marked off the record are never handed to an agent either."""
    annotations = load_annotations(meeting.dir)
    raw = load_segments(meeting.dir / "transcript.json")
    return [{"at": fmt_ts(s.start), "speaker": s.speaker, "text": s.text}
            for s, original in zip(apply(raw, annotations), raw) if not is_off_record(original, annotations.off_record)]


def transcript_slice(
    meeting: Meeting,
    from_time: str | float | None = None,
    to_time: str | float | None = None,
    speaker: str | None = None,
    chapter: int | None = None,
) -> list[dict]:
    """Transcript lines filtered by time range, speaker, and/or 1-based chapter (excluding off-record lines)."""
    from_sec = parse_time(from_time) if from_time not in (None, "") else None
    to_sec = parse_time(to_time) if to_time not in (None, "") else None
    exclusive_end = False

    if chapter is not None and chapter != 0:
        chaps = chapters(meeting)
        if chapter < 1 or chapter > len(chaps):
            raise ValueError(f"Chapter {chapter} tidak ditemukan")
        chosen = chaps[chapter - 1]
        if chosen["start"]:
            ch_start = parse_time(chosen["start"])
            from_sec = ch_start if from_sec is None else max(from_sec, ch_start)
        if chosen["end"]:
            ch_end = parse_time(chosen["end"])
            if to_sec is None or ch_end < to_sec:
                to_sec = ch_end
                exclusive_end = chapter < len(chaps) and chosen["end"] == chaps[chapter]["start"]
            elif ch_end == to_sec:
                exclusive_end = chapter < len(chaps) and chosen["end"] == chaps[chapter]["start"]

    who = (speaker or "").casefold().strip()
    annotations = load_annotations(meeting.dir)
    raw = load_segments(meeting.dir / "transcript.json")
    out: list[dict] = []
    for s, original in zip(apply(raw, annotations), raw):
        if is_off_record(original, annotations.off_record):
            continue
        if from_sec is not None:
            seg_start = s.start if not float(from_sec).is_integer() else float(int(s.start))
            if seg_start < from_sec:
                continue
        if to_sec is not None:
            seg_end_ref = s.start if not float(to_sec).is_integer() else float(int(s.start))
            if (seg_end_ref >= to_sec) if exclusive_end else (seg_end_ref > to_sec):
                continue
        if who and who not in s.speaker.casefold():
            continue
        out.append({"at": fmt_ts(s.start), "start": s.start, "end": s.end, "speaker": s.speaker, "text": s.text})
    return out


def detail(meeting: Meeting, include_transcript: bool = False) -> dict:
    out = meeting.row()
    s = meeting.summary or {}
    if s.get("status") == "ok":
        out["summary"] = s.get("summary", [])
        out["decisions"] = s.get("decisions", [])
        out["action_items"] = [_item(i) for i in s.get("action_items", []) if i.get("include", True)]
        chaps = chapters(meeting)
        if chaps:
            out["chapters"] = chaps
    else:
        out["summary_status"] = s.get("status") or "belum ada"
    if include_transcript:
        out["transcript"] = "\n".join(f"[{l['at']}] {l['speaker']}: {l['text']}" for l in lines(meeting))
    return out


def _item(item: dict) -> dict:
    return {"title": item.get("title"), "description": item.get("description"), "owner": item.get("mentioned_owner"),
            "due": item.get("due"), "priority": item.get("priority"), "target": item.get("target"),
            "done": bool(item.get("done"))}


def _linear_search(found: list[Meeting], query: str, limit: int = 30) -> list[dict]:
    """In-memory fallback when SQLite FTS5 cannot be used."""
    words = [w for w in query.casefold().split() if w]
    if not words:
        return []
    hits = []

    def match(text: str) -> bool:
        low = (text or "").casefold()
        return all(w in low for w in words)

    for m in found:
        base = {"meeting_id": m.meta.id, "title": m.title, "date": m.meta.started_at.astimezone().date().isoformat()}
        s = m.summary if m.summary and m.summary.get("status") == "ok" else {}
        if match(m.title):
            hits.append({**base, "where": "judul", "text": m.title})
        for point in s.get("summary", []) + s.get("decisions", []):
            if match(point):
                hits.append({**base, "where": "ringkasan", "text": point})
        for item in s.get("action_items", []):
            if not item.get("include", True):
                continue
            if match(f"{item.get('title')} {item.get('description')}"):
                hits.append({**base, "where": "action item", "text": item.get("title"), "owner": item.get("mentioned_owner")})
        for ch in chapters(m):
            display = f"{ch['title']}: {ch['summary']}" if ch["title"] and ch["summary"] else (ch["title"] or ch["summary"])
            if match(display):
                hit = {**base, "where": "chapter", "text": display}
                if ch["start"]:
                    hit["at"] = ch["start"]
                hits.append(hit)
        for line in lines(m):
            if match(line["text"]):
                hits.append({**base, "where": "transkrip", "at": line["at"], "speaker": line["speaker"], "text": line["text"]})
        if len(hits) >= limit:
            break
    return hits[:limit]


def search(found: list[Meeting], query: str, limit: int = 30, state_dir: Path | None = None,
           include_private: bool | None = None) -> list[dict]:
    """Ranked FTS5 BM25 + prefix + typo-tolerant search; falls back cleanly if search.sqlite cannot be opened."""
    if not query.strip() or not found or limit <= 0:
        return []
    allow_private = any(m.private for m in found) if include_private is None else include_private
    allowed = [m for m in found if allow_private or not m.private]
    if not allowed:
        return []
    session_ids = [m.meta.id for m in allowed]

    if state_dir is not None:
        try:
            with SearchIndex(state_dir / INDEX_FILENAME) as idx:
                idx.sync(allowed, prune=True)
                return idx.search(query, session_ids=session_ids, include_private=allow_private, limit=limit)
        except (sqlite3.Error, OSError):
            pass

    try:
        with SearchIndex(":memory:") as idx:
            idx.sync(allowed, prune=False)
            return idx.search(query, session_ids=session_ids, include_private=allow_private, limit=limit)
    except (sqlite3.Error, OSError):
        return _linear_search(allowed, query, limit)


def action_items(found: list[Meeting], owner: str | None = None, include_done: bool = False) -> list[dict]:
    """Action items kept in the summaries (unticked ones are left out), soonest due first, undated last. Items marked
    done in the window are left out unless asked for."""
    out = []
    who = (owner or "").casefold().strip()
    for m in found:
        s = m.summary if m.summary and m.summary.get("status") == "ok" else {}
        for item in s.get("action_items", []):
            if not item.get("include", True) or (item.get("done") and not include_done):
                continue
            if who and who not in (item.get("mentioned_owner") or "").casefold():
                continue
            out.append({**_item(item), "meeting_id": m.meta.id, "meeting": m.title,
                        "date": m.meta.started_at.astimezone().date().isoformat()})
    return sorted(out, key=lambda i: (i["due"] is None, i["due"] or "", i["date"]))
