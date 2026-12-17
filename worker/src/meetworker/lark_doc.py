"""The Lark Doc for a meeting + the machine block Hermes reads (contract: docs/design.md §4.3)."""

import json

from meetworker.segments import Segment
from meetworker.session import SessionMeta
from meetworker.transcript import coalesce, fmt_ts

APP_NAMES = {"arc": "Google Meet (Arc)", "lark": "Lark Meet", "manual": "manual"}


def doc_title(meta: SessionMeta, summary: dict, calendar_title: str | None) -> str:
    """Privat meetings get a neutral title: Lark link previews can show it to people who can't open the doc."""
    started = meta.started_at.astimezone()
    if meta.visibility == "privat":
        return f"Catatan meeting {started:%Y-%m-%d %H:%M}"
    return f"[Meeting] {calendar_title or summary.get('title') or meta.id} — {started:%Y-%m-%d %H:%M}"


def kept_items(summary: dict) -> list[dict]:
    return [item for item in summary.get("action_items", []) if item.get("include", True)]


def machine_block(meta: SessionMeta, summary: dict, calendar_title: str | None, attendees: list[str]) -> dict:
    duration = round((meta.ended_at - meta.started_at).total_seconds() / 60) if meta.ended_at else None
    items = [{k: v for k, v in item.items() if k != "include"} for item in kept_items(summary)]
    return {
        "schema": "meetrec.v1",
        "meeting_id": meta.id,
        "visibility": meta.visibility,
        "title": calendar_title or summary.get("title"),
        "started_at": meta.started_at.isoformat(),
        "duration_min": duration,
        "participants": attendees,
        "action_items": items,
    }


def _cell(text: object) -> str:
    return str(text if text not in (None, "") else "–").replace("|", "/").replace("\n", " ")


def render_doc(meta: SessionMeta, summary: dict, segments: list[Segment], calendar_title: str | None,
               attendees: list[str], user_name: str, edition: str = "full", off_record: int = 0) -> str:
    """Markdown body (the title is passed separately to `docs +create`). The personal edition (no Hermes) leaves
    out the machine block."""
    started = meta.started_at.astimezone()
    end = f"–{meta.ended_at.astimezone():%H:%M}" if meta.ended_at else ""
    duration = f" ({round((meta.ended_at - meta.started_at).total_seconds() / 60)} menit)" if meta.ended_at else ""
    lines = [
        "> Dibuat otomatis oleh MeetRecorder dari rekaman dan transkrip mesin; bisa ada salah dengar.",
        "",
        "## Info",
        "",
        f"- Judul: {calendar_title or summary.get('title') or '-'}",
        f"- Tanggal: {started:%Y-%m-%d} · {started:%H:%M}{end}{duration}",
        f"- Aplikasi: {APP_NAMES.get(meta.app, meta.app)} · Visibilitas: {meta.visibility or '-'}",
        f"- Peserta (undangan): {', '.join(attendees) or '-'}",
        f"- Perekam (\"Saya\"): {user_name}",
        "",
        "## Ringkasan",
        "",
        *[f"- {point}" for point in summary.get("summary", [])],
        "",
        "## Keputusan",
        "",
        *([f"- {d}" for d in summary.get("decisions", [])] or ["- (tidak ada)"]),
        "",
        "## Action items",
        "",
    ]
    items = kept_items(summary)
    if items:
        lines += ["| # | Tugas | Untuk | Jenis | Tenggat | Bukti |", "|---|---|---|---|---|---|"]
        for item in items:
            evidence = item.get("evidence") or {}
            lines.append("| " + " | ".join(_cell(x) for x in (
                item["id"], item["title"], item.get("mentioned_owner"), item["target"], item.get("due"),
                f"[{evidence.get('at', '')}] {evidence.get('quote', '')}")) + " |")
    else:
        lines.append("- (tidak ada)")
    if edition != "personal":
        block = json.dumps(machine_block(meta, summary, calendar_title, attendees), ensure_ascii=False)
        lines += ["", "## Data untuk Hermes", "", "```json", block, "```"]
    lines += ["", "## Transkrip", ""]
    if off_record:
        lines += [f"_{off_record} baris ditandai off the record dan tidak dicantumkan._", ""]
    for seg in coalesce(segments):
        lines += [f"**[{fmt_ts(seg.start)}] {seg.speaker}:** {seg.text}", ""]
    return "\n".join(lines)


def mention_text(meta: SessionMeta, config_hermes_open_id: str, hermes_name: str, doc_url: str,
                 calendar_title: str | None, again: bool = False) -> str:
    """Privat: no meeting title in the group message."""
    what = "" if meta.visibility == "privat" else f" \"{calendar_title}\"" if calendar_title else ""
    lead = "(ulang) " if again else ""
    return (f"🤖 [auto] {lead}<at user_id=\"{config_hermes_open_id}\">{hermes_name}</at> "
            f"tolong proses meeting{what} ini jadi task (skill meetrec-to-tasks). "
            f"meetrec:{meta.id} · visibilitas: {meta.visibility} · {doc_url}")
