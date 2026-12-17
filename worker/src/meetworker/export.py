"""One meeting as a file to keep or share: Markdown, HTML (also the PDF source for the window) or Word (.docx).

Contains the title, date, attendees, summary, decisions, the kept action items and (optionally) the transcript with
speaker names and corrections applied. Lines marked off the record are kept, labelled as such: the export is the
user's own file. Word is made from the HTML with macOS `textutil`, so no extra library is needed.
"""

import html
import json
import subprocess
import tempfile
from pathlib import Path
from typing import Callable

from meetworker.annotations import apply, is_off_record, load_annotations
from meetworker.history import parse_time
from meetworker.session import load_meta
from meetworker.transcript import fmt_ts, load_segments

Run = Callable[..., subprocess.CompletedProcess]
FORMATS = ("md", "html", "docx")
MONTHS = ["Januari", "Februari", "Maret", "April", "Mei", "Juni", "Juli", "Agustus", "September", "Oktober",
          "November", "Desember"]
DAYS = ["Senin", "Selasa", "Rabu", "Kamis", "Jumat", "Sabtu", "Minggu"]


def _json(path: Path) -> dict:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def build(session_dir: Path, include_transcript: bool = True, chapter: int | None = None) -> dict:
    meta = load_meta(session_dir)
    raw = _json(session_dir / "transcript.json")
    summary = _json(session_dir / "summary.json")
    ok = summary.get("status") == "ok"
    start = meta.started_at.astimezone()
    end = meta.ended_at.astimezone() if meta.ended_at else None
    when = f"{DAYS[start.weekday()]}, {start.day} {MONTHS[start.month - 1]} {start.year} · {start:%H:%M}" + (
        f"–{end:%H:%M}" if end else "")
    raw_chapters = summary.get("chapters", []) if ok and isinstance(summary.get("chapters"), list) else []
    chapters: list[dict] = []
    for c in raw_chapters:
        if not isinstance(c, dict):
            continue
        ch_title = str(c.get("title") or "").strip()
        ch_start = str(c.get("start") or "").strip()
        ch_end = str(c.get("end") or "").strip()
        ch_summary = str(c.get("summary") or "").strip()
        if not (ch_title or ch_start or ch_end or ch_summary):
            continue
        chapters.append({
            "index": len(chapters) + 1,
            "title": ch_title,
            "start": ch_start,
            "end": ch_end,
            "summary": ch_summary,
        })
    from_sec: float | None = None
    to_sec: float | None = None
    exclusive_end = False
    if chapter is not None and chapter != 0:
        if chapter < 1 or chapter > len(chapters):
            raise ValueError(f"Chapter {chapter} tidak ditemukan")
        chosen = chapters[chapter - 1]
        from_sec = parse_time(chosen["start"]) if chosen["start"] else None
        to_sec = parse_time(chosen["end"]) if chosen["end"] else None
        exclusive_end = chapter < len(chapters) and chosen["end"] == chapters[chapter]["start"]

    doc = {
        "title": raw.get("title") or (summary.get("title") if ok else None) or _json(session_dir / "meta.json").get("title") or meta.id,
        "summary_title": summary.get("title") if ok else None,
        "when": when,
        "attendees": raw.get("attendees") or [],
        "template": (summary.get("template") or {}).get("name") if ok else None,
        "summary": summary.get("summary", []) if ok else [],
        "chapters": chapters,
        "decisions": summary.get("decisions", []) if ok else [],
        "action_items": [i for i in summary.get("action_items", []) if i.get("include", True)] if ok else [],
        "has_summary": ok,
        "lines": [],
    }
    if include_transcript and raw:
        annotations = load_annotations(session_dir)
        segments = load_segments(session_dir / "transcript.json")
        lines_out = []
        for s, o in zip(apply(segments, annotations), segments):
            if from_sec is not None:
                seg_start = s.start if not float(from_sec).is_integer() else float(int(s.start))
                if seg_start < from_sec:
                    continue
            if to_sec is not None:
                seg_end_ref = s.start if not float(to_sec).is_integer() else float(int(s.start))
                if (seg_end_ref >= to_sec) if exclusive_end else (seg_end_ref > to_sec):
                    continue
            lines_out.append({"at": fmt_ts(s.start), "speaker": s.speaker, "text": s.text,
                              "off": is_off_record(o, annotations.off_record)})
        doc["lines"] = lines_out
    return doc


def _chapter_span(ch: dict) -> str:
    start, end = ch.get("start") or "", ch.get("end") or ""
    if start and end:
        return f"[{start}–{end}]"
    return f"[{start or end}]" if (start or end) else ""


def _item_meta(item: dict) -> str:
    parts = [p for p in (item.get("mentioned_owner"), item.get("due") and f"tenggat {item['due']}",
                         item.get("priority")) if p]
    return " · ".join(parts)


def to_markdown(doc: dict) -> str:
    out = [f"# {doc['title']}", "", f"_{doc['when']}_"]
    if doc["attendees"]:
        out.append(f"_Peserta: {', '.join(doc['attendees'])}_")
    if doc["has_summary"]:
        if doc["summary_title"] and doc["summary_title"] != doc["title"]:
            out += ["", f"**{doc['summary_title']}**"]
        out += ["", "## Ringkasan", ""] + [f"- {p}" for p in doc["summary"]]
        if doc.get("chapters"):
            out += ["", "## Bab", ""]
            for ch in doc["chapters"]:
                span = _chapter_span(ch)
                prefix = f"{span} " if span else ""
                desc = f" — {ch['summary']}" if ch.get("summary") else ""
                out.append(f"- {prefix}**{ch['title']}**{desc}")
        out += ["", "## Keputusan", ""] + ([f"- {p}" for p in doc["decisions"]] or ["Tidak ada."])
        out += ["", "## Action item", ""]
        for item in doc["action_items"] or []:
            done = "x" if item.get("done") else " "
            extra = _item_meta(item)
            out.append(f"- [{done}] {item['title']}" + (f" — {extra}" if extra else ""))
        if not doc["action_items"]:
            out.append("Tidak ada.")
    if doc["lines"]:
        out += ["", "## Transkrip", ""]
        for line in doc["lines"]:
            note = " _(off the record)_" if line["off"] else ""
            out.append(f"**[{line['at']}] {line['speaker']}:** {line['text']}{note}  ")
    return "\n".join(out).rstrip() + "\n"


CSS = """body{font-family:-apple-system,Helvetica,Arial,sans-serif;font-size:11pt;line-height:1.45;color:#1d1d1f;max-width:44em}
h1{font-size:18pt;margin:0 0 4pt}h2{font-size:13pt;margin:16pt 0 6pt;border-bottom:1px solid #ddd;padding-bottom:2pt}
.meta{color:#666;font-size:9.5pt;margin:0}ul{padding-left:18pt;margin:4pt 0}li{margin:2pt 0}
.who{color:#666;font-size:9.5pt}.line{margin:3pt 0}.ts{color:#888;font-size:9pt}.off{color:#999;font-style:italic}"""


def to_html(doc: dict) -> str:
    e = html.escape
    out = [f"<!doctype html><html><head><meta charset='utf-8'><title>{e(doc['title'])}</title><style>{CSS}</style></head><body>",
           f"<h1>{e(doc['title'])}</h1>", f"<p class='meta'>{e(doc['when'])}</p>"]
    if doc["attendees"]:
        out.append(f"<p class='meta'>Peserta: {e(', '.join(doc['attendees']))}</p>")
    if doc["has_summary"]:
        if doc["summary_title"] and doc["summary_title"] != doc["title"]:
            out.append(f"<p><b>{e(doc['summary_title'])}</b></p>")
        out.append("<h2>Ringkasan</h2><ul>" + "".join(f"<li>{e(p)}</li>" for p in doc["summary"]) + "</ul>")
        if doc.get("chapters"):
            chap_items = []
            for ch in doc["chapters"]:
                span = _chapter_span(ch)
                ts = f"<span class='ts'>{e(span)}</span> " if span else ""
                desc = f" — {e(ch['summary'])}" if ch.get("summary") else ""
                chap_items.append(f"<li>{ts}<b>{e(ch['title'])}</b>{desc}</li>")
            out.append("<h2>Bab</h2><ul>" + "".join(chap_items) + "</ul>")
        out.append("<h2>Keputusan</h2>" + ("<ul>" + "".join(f"<li>{e(p)}</li>" for p in doc["decisions"]) + "</ul>"
                                           if doc["decisions"] else "<p>Tidak ada.</p>"))
        items = "".join(f"<li>{'☑' if i.get('done') else '☐'} {e(i['title'])}"
                        + (f" <span class='who'>— {e(_item_meta(i))}</span>" if _item_meta(i) else "") + "</li>"
                        for i in doc["action_items"])
        out.append("<h2>Action item</h2>" + (f"<ul>{items}</ul>" if items else "<p>Tidak ada.</p>"))
    if doc["lines"]:
        out.append("<h2>Transkrip</h2>")
        for line in doc["lines"]:
            cls = "line off" if line["off"] else "line"
            note = " (off the record)" if line["off"] else ""
            out.append(f"<p class='{cls}'><span class='ts'>[{line['at']}]</span> <b>{e(line['speaker'])}:</b> "
                       f"{e(line['text'])}{note}</p>")
    out.append("</body></html>")
    return "\n".join(out)


def export(session_dir: Path, fmt: str, out: Path, include_transcript: bool = True, run: Run = subprocess.run,
           chapter: int | None = None) -> Path:
    if fmt not in FORMATS:
        raise ValueError(f"format tidak dikenal: {fmt}")
    doc = build(session_dir, include_transcript, chapter=chapter)
    out.parent.mkdir(parents=True, exist_ok=True)
    if fmt == "md":
        out.write_text(to_markdown(doc), encoding="utf-8")
    elif fmt == "html":
        out.write_text(to_html(doc), encoding="utf-8")
    else:
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "meeting.html"
            source.write_text(to_html(doc), encoding="utf-8")
            result = run(["/usr/bin/textutil", "-convert", "docx", "-output", str(out), str(source)],
                         capture_output=True, text=True, timeout=120)
            if result.returncode != 0 or not out.exists():
                raise OSError(f"textutil gagal: {(result.stderr or '').strip()[:200]}")
    return out
