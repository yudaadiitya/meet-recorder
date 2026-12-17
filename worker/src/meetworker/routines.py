""""Doc rutin": write a recurring meeting's notes into the team's own running doc (e.g. a weekly stand-up).

A rule says which meetings (calendar title) go to which doc (a wiki folder with one doc per month)
and how a meeting's block is found there (a date heading). Mode "categories": the categories are read
from the doc itself (the H2/H3 headings under the newest date heading) and Claude's bullets are added
at the end of each category, prefixed with 🤖.

Safety rules (a doc the team edits live):
- never for privat meetings; never create a missing date block; append-only (no deletes);
- every insert is anchored to a block_id that is re-located right before inserting;
- items already written (published.json → routine.written) are never written twice.
"""

import json
import os
import re
import subprocess
from dataclasses import asdict, dataclass, field
from datetime import datetime
from pathlib import Path

from meetworker.lark import LarkError, Run, lark

FILENAME = "routines.json"
MONTHS_ID = ["Januari", "Februari", "Maret", "April", "Mei", "Juni", "Juli", "Agustus", "September",
             "Oktober", "November", "Desember"]
H1, H2, H3, TEXT, BULLET, ORDERED = 3, 4, 5, 2, 12, 13
KIND = {3: "heading1", 4: "heading2", 5: "heading3", 2: "text", 12: "bullet", 13: "ordered"}
MARK = "🤖 "


@dataclass(frozen=True)
class RoutineRule:
    name: str                  # "Stand-up" (shown in the window)
    match_title: str           # calendar title, case-insensitive substring
    wiki_space_id: str
    wiki_parent_node: str      # folder node whose children are the monthly docs
    doc_title_format: str = "{month} {year}"    # "Oktober 2026"
    date_format: str = "%d/%m/%Y"                # "# 01/10/2026"
    mode: str = "categories"
    link_category: str = "Next"                  # where the "catatan lengkap" link to the MeetRecorder doc goes


def load_routines(state_dir: Path) -> list[RoutineRule]:
    path = state_dir / FILENAME
    if not path.exists():
        return []
    return [RoutineRule(**r) for r in json.loads(path.read_text(encoding="utf-8")).get("rules", [])]


def save_routines(state_dir: Path, rules: list[RoutineRule]) -> None:
    state_dir.mkdir(parents=True, exist_ok=True)
    (state_dir / FILENAME).write_text(json.dumps({"rules": [asdict(r) for r in rules]}, ensure_ascii=False, indent=2),
                                      encoding="utf-8")


def match_rule(rules: list[RoutineRule], calendar_title: str | None, visibility: str | None) -> RoutineRule | None:
    """Privat meetings never go to a team doc, whatever their title."""
    if visibility != "tim" or not calendar_title:
        return None
    title = calendar_title.lower()
    return next((r for r in rules if r.match_title.lower() in title), None)


def doc_title(rule: RoutineRule, day: datetime) -> str:
    return rule.doc_title_format.format(month=MONTHS_ID[day.month - 1], year=day.year)


def date_heading(rule: RoutineRule, day: datetime) -> str:
    return day.strftime(rule.date_format)


# ---------- finding the wiki folder from a pasted link

def suggest_title_format(title: str) -> str | None:
    """"Oktober 2026" → "{month} {year}" (the only monthly-doc naming the app can fill in)."""
    return "{month} {year}" if re.fullmatch(rf"({'|'.join(MONTHS_ID)})\s+\d{{4}}", title.strip(), re.IGNORECASE) else None


def resolve_wiki_link(lark_bin: str, text: str, run: Run = subprocess.run) -> dict:
    """A link to one of the team's monthly docs → the wiki space and the folder that holds the monthly docs."""
    found = re.search(r"/wiki/([A-Za-z0-9]+)", text) or re.fullmatch(r"\s*([A-Za-z0-9]{20,})\s*", text)
    if not found:
        raise ValueError("tempel tautan doc dari wiki Lark (alamatnya berisi /wiki/…)")
    token = found.group(1)
    data = lark(lark_bin, ["api", "GET", "/open-apis/wiki/v2/spaces/get_node", "--as", "user",
                           "--params", json.dumps({"token": token})], run=run)
    node = data.get("node") or {}
    if node.get("obj_type") != "docx":
        raise ValueError("tautan itu bukan doc (docx) di wiki")
    title = str(node.get("title") or "")
    return {"space_id": node["space_id"], "parent_node": node.get("parent_node_token") or "", "title": title,
            "suggested_title_format": suggest_title_format(title)}


# ---------- reading Lark

def resolve_doc(lark_bin: str, rule: RoutineRule, day: datetime, run: Run = subprocess.run) -> dict | None:
    """The monthly doc under the wiki folder → {doc_id, title, url} (None if the team hasn't made it yet)."""
    want, token = doc_title(rule, day), None
    while True:
        params = {"parent_node_token": rule.wiki_parent_node, "page_size": 50} | ({"page_token": token} if token else {})
        data = lark(lark_bin, ["api", "GET", f"/open-apis/wiki/v2/spaces/{rule.wiki_space_id}/nodes", "--as", "user",
                               "--params", json.dumps(params)], run=run)
        for node in data.get("items") or []:
            if node.get("title", "").strip() == want and node.get("obj_type") == "docx":
                return {"doc_id": node["obj_token"], "title": want,
                        "url": f"https://www.larksuite.com/wiki/{node['node_token']}"}
        if not data.get("has_more"):
            return None
        token = data.get("page_token")


@dataclass
class Page:
    """A docx page: `order` is the top-level block order (page.children), `blocks` all blocks by id."""
    doc_id: str
    order: list[str]
    blocks: dict[str, dict] = field(default_factory=dict)


def page_from_api_pages(doc_id: str, pages: list[dict]) -> Page:
    blocks: dict[str, dict] = {}
    for page in pages:
        for block in page["data"]["items"]:
            blocks[block["block_id"]] = block
    root = blocks[doc_id]
    return Page(doc_id, list(root.get("children", [])), blocks)


def fetch_page(lark_bin: str, doc_id: str, run: Run = subprocess.run) -> Page:
    pages, token = [], None
    while True:
        params = {"page_size": 500, "document_revision_id": -1} | ({"page_token": token} if token else {})
        out = run([lark_bin, "api", "GET", f"/open-apis/docx/v1/documents/{doc_id}/blocks", "--as", "user",
                   "--params", json.dumps(params)], capture_output=True, text=True, timeout=120)
        raw = json.loads(out.stdout[out.stdout.find("{"):])
        if raw.get("code") != 0:
            raise LarkError(f"{raw.get('code')}: {raw.get('msg')}")
        pages.append(raw)
        if not raw["data"].get("has_more"):
            return page_from_api_pages(doc_id, pages)
        token = raw["data"]["page_token"]


def block_text(block: dict) -> str:
    body = block.get(KIND.get(block.get("block_type"), ""), {}) or {}
    return "".join(e.get("text_run", {}).get("content", "") for e in body.get("elements", []))


def norm(text: str) -> str:
    """'Project ', 'Next : ' → 'Project', 'Next' — headings carry stray spaces/colons."""
    return re.sub(r"[\s:]+$", "", text.strip()).strip()


# ---------- locating a meeting's block

@dataclass(frozen=True)
class Category:
    name: str            # normalized
    heading_id: str
    style: int           # BULLET or ORDERED (what the team uses in that category)
    anchor_id: str       # insert after this block
    placeholder_only: bool


def date_blocks(page: Page) -> list[tuple[int, str]]:
    """(index, heading text) of every H1 — each H1 is one meeting day."""
    return [(i, norm(block_text(page.blocks[b]))) for i, b in enumerate(page.order) if page.blocks[b]["block_type"] == H1]


def day_range(page: Page, heading: str) -> tuple[int, int] | None:
    heads = date_blocks(page)
    for n, (i, text) in enumerate(heads):
        if text == heading:
            end = heads[n + 1][0] if n + 1 < len(heads) else len(page.order)
            return i, end
    return None


def categories_in(page: Page, start: int, end: int) -> list[Category]:
    out: list[Category] = []
    i = start + 1
    while i < end:
        block = page.blocks[page.order[i]]
        if block["block_type"] in (H2, H3):
            j, items = i + 1, []
            while j < end and page.blocks[page.order[j]]["block_type"] not in (H1, H2, H3):
                if page.blocks[page.order[j]]["block_type"] in (BULLET, ORDERED):
                    items.append(page.order[j])
                j += 1
            filled = [b for b in items if block_text(page.blocks[b]).strip()]
            style = page.blocks[items[0]]["block_type"] if items else BULLET
            # Keep an empty placeholder last for humans: insert before it (i.e. after the heading).
            placeholder_only = bool(items) and not filled
            anchor = page.order[i] if (placeholder_only or not items) else filled[-1]
            out.append(Category(norm(block_text(block)), page.order[i], style, anchor, placeholder_only))
            i = j
        else:
            i += 1
    return out


def template_categories(page: Page) -> list[str]:
    """Category names of the newest day block (the doc's current template)."""
    heads = date_blocks(page)
    if not heads:
        return []
    start = heads[0][0]
    end = heads[1][0] if len(heads) > 1 else len(page.order)
    return [c.name for c in categories_in(page, start, end)]


# ---------- writing

def list_block(style: int, text: str) -> dict:
    key = KIND[style]
    return {"block_type": style, key: {"elements": [{"text_run": {"content": MARK + text}}]}}


def plan(page: Page, heading: str, sections: list[dict], written: list[dict]) -> list[dict]:
    """→ [{category, anchor_id, style, texts}] for included, not-yet-written items. Raises if the day is missing."""
    span = day_range(page, heading)
    if not span:
        raise LookupError(f"blok tanggal '{heading}' belum ada di doc")
    cats = {c.name.lower(): c for c in categories_in(page, *span)}
    done = {(w["category"], w["text"]) for w in written}
    ops = []
    for section in sections:
        cat = cats.get(norm(section["category"]).lower())
        texts = [it["text"].strip() for it in section.get("items", [])
                 if it.get("include", True) and it["text"].strip() and (section["category"], it["text"].strip()) not in done]
        if not texts:
            continue
        if not cat:
            raise LookupError(f"kategori '{section['category']}' tidak ada di blok {heading}")
        ops.append({"category": section["category"], "anchor_id": cat.anchor_id, "style": cat.style, "texts": texts})
    return ops


def insert_after(lark_bin: str, doc_id: str, anchor_id: str, blocks: list[dict], run: Run = subprocess.run) -> list[str]:
    """Re-locate the anchor right now (the team may be editing), then insert directly after it."""
    page = fetch_page(lark_bin, doc_id, run=run)
    if anchor_id not in page.order:
        raise LookupError("posisi tulis berubah (blok acuan hilang) — tidak menulis apa pun")
    index = page.order.index(anchor_id) + 1
    data = lark(lark_bin, ["api", "POST", f"/open-apis/docx/v1/documents/{doc_id}/blocks/{doc_id}/children",
                           "--as", "user", "--params", json.dumps({"document_revision_id": -1}),
                           "--data", json.dumps({"index": index, "children": blocks})], run=run)
    return [c["block_id"] for c in data.get("children", [])]


def write_sections(lark_bin: str, doc_id: str, heading: str, sections: list[dict], written: list[dict],
                   on_written, run: Run = subprocess.run) -> list[dict]:
    """Append each category's new items; `on_written(entries)` persists progress after every insert."""
    ops = plan(fetch_page(lark_bin, doc_id, run=run), heading, sections, written)
    for op in ops:
        ids = insert_after(lark_bin, doc_id, op["anchor_id"], [list_block(op["style"], t) for t in op["texts"]], run=run)
        entries = [{"category": op["category"], "text": t, "block_id": b} for t, b in zip(op["texts"], ids)]
        written = written + entries
        on_written(written)
    return written


def atomic_json(path: Path, data: dict) -> None:
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, path)


# ---------- per-session glue

def can_edit(lark_bin: str, doc_id: str, run: Run = subprocess.run) -> bool:
    try:
        data = lark(lark_bin, ["api", "GET", f"/open-apis/drive/v1/permissions/{doc_id}/members/auth", "--as", "user",
                               "--params", json.dumps({"type": "docx", "action": "edit"})], run=run)
    except LarkError:
        return False
    return bool(data.get("auth_result"))


def routine_context(lark_bin: str, rules: list[RoutineRule], calendar_title: str | None, visibility: str | None,
                    started: datetime, run: Run = subprocess.run) -> dict | None:
    """What the summary needs to know about the team doc (None = not a routine meeting)."""
    rule = match_rule(rules, calendar_title, visibility)
    if not rule:
        return None
    day = started.astimezone()
    info = {"rule": rule.name, "doc_title": doc_title(rule, day), "date_heading": date_heading(rule, day),
            "link_category": rule.link_category, "categories": [], "doc_id": None, "doc_url": None,
            "day_exists": False, "can_edit": False, "error": None}
    try:
        found = resolve_doc(lark_bin, rule, day, run=run)
        if not found:
            info["error"] = f"doc '{info['doc_title']}' belum ada di wiki"
            return info
        info.update(doc_id=found["doc_id"], doc_url=found["url"])
        page = fetch_page(lark_bin, found["doc_id"], run=run)
        info["categories"] = template_categories(page)
        info["day_exists"] = day_range(page, info["date_heading"]) is not None
        info["can_edit"] = can_edit(lark_bin, found["doc_id"], run=run)
    except (LarkError, OSError, subprocess.SubprocessError, ValueError, KeyError) as exc:
        info["error"] = str(exc)[:300]
    return info
