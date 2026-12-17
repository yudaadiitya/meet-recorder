"""Summary templates per kind of meeting (standup, 1-on-1, client call, …).

A template adds instructions to the summary prompt; the output schema stays the same, so every template works with
every engine, with the summary pane and with Lark. Built-in templates live here; the user's own templates live in
`<state>/templates.json`. Which template a meeting gets: the one chosen for that meeting (`<session>/template.json`),
else the first whose keyword appears in the meeting title (own templates first), else "umum".
"""

import json
import os
import re
from dataclasses import asdict, dataclass
from pathlib import Path

FILENAME = "templates.json"
CATALOG = "templates-all.json"     # built-in + own, written for the window
CHOICE = "template.json"           # per session: {"template": id}
SCHEMA = "meetrec.templates.v1"
DEFAULT = "umum"


@dataclass(frozen=True)
class Template:
    id: str
    name: str
    instructions: str
    keywords: tuple[str, ...] = ()
    builtin: bool = False


BUILTIN = (
    Template("umum", "Umum", "", (), True),
    Template("standup", "Daily standup", """- summary: satu poin per orang, format "Nama — kemarin: …; hari ini: …; hambatan: …" (lewati bagian yang tidak disebut).
- decisions: hanya keputusan yang benar-benar diambil; standup biasanya sedikit.
- action_items: terutama hambatan yang perlu ditindaklanjuti dan siapa yang membantu.""",
             ("standup", "stand-up", "daily", "harian", "daily sync", "scrum"), True),
    Template("1on1", "1-on-1", """- summary: kelompokkan per topik: kabar dan kondisi, progres pekerjaan, kendala, umpan balik (dua arah), rencana pengembangan diri.
- Tulis dengan netral dan hormat; jangan menilai di luar yang diucapkan.
- action_items: komitmen kedua pihak, sebut siapa yang berjanji.""",
             ("1:1", "1on1", "1-on-1", "one on one", "one-on-one", "catch up", "catch-up", "coaching", "mentoring"), True),
    Template("klien", "Klien / sales", """- summary: kebutuhan dan tujuan klien, masalah yang mereka hadapi, keberatan atau kekhawatiran, anggaran/harga/jadwal yang disebut, dan posisi kesepakatan saat ini.
- decisions: hal yang disetujui klien atau tim (lingkup, harga, jadwal).
- action_items: tindak lanjut ke klien (kirim proposal, demo, penawaran) dengan tenggat bila disebut.""",
             ("klien", "client", "customer", "sales", "prospek", "prospect", "vendor", "partner", "penawaran", "pitch"), True),
    Template("interview", "Interview / rekrutmen", """- summary: posisi yang dibahas, latar belakang dan pengalaman relevan kandidat, kekuatan yang terlihat, hal yang perlu didalami, pertanyaan kandidat, serta ekspektasi (gaji, waktu mulai) bila disebut.
- Tulis berdasarkan ucapan, bukan penilaian pribadi; jangan menyimpulkan lolos/tidak kecuali benar-benar diputuskan.
- action_items: langkah rekrutmen berikutnya (tes, interview lanjutan, kirim penawaran).""",
             ("interview", "wawancara", "rekrutmen", "recruitment", "kandidat", "candidate", "hiring"), True),
    Template("brainstorm", "Brainstorm / ide", """- summary: ide-ide yang muncul, dikelompokkan per tema; tandai ide yang paling didukung; sertakan pertanyaan yang masih terbuka.
- decisions: hanya ide yang benar-benar dipilih untuk dijalankan.
- action_items: eksperimen atau riset lanjutan yang disepakati.""",
             ("brainstorm", "brainstorming", "ideation", "workshop", "diskusi ide", "sharing session"), True),
    Template("retro", "Retrospektif", """- summary: tiga kelompok: yang berjalan baik, yang perlu diperbaiki, dan ide perbaikan; satu poin per hal yang dibahas.
- decisions: perubahan cara kerja yang disepakati.
- action_items: aksi perbaikan untuk sprint/periode berikutnya beserta penanggung jawab.""",
             ("retro", "retrospective", "retrospektif", "post-mortem", "postmortem", "evaluasi sprint"), True),
)


def _slug(name: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-") or "template"


def load_own(state_dir: Path) -> list[Template]:
    try:
        raw = json.loads((state_dir / FILENAME).read_text(encoding="utf-8"))
        if raw.get("schema") != SCHEMA:
            return []
        return [Template(str(t["id"]), str(t["name"]), str(t.get("instructions") or ""),
                         tuple(str(k) for k in t.get("keywords") or []), False) for t in raw.get("templates") or []]
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        return []


def _write(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, path)


def save_own(state_dir: Path, templates: list[Template]) -> None:
    _write(state_dir / FILENAME, {"schema": SCHEMA, "templates": [
        {"id": t.id, "name": t.name, "instructions": t.instructions, "keywords": list(t.keywords)} for t in templates]})
    write_catalog(state_dir)


def all_templates(state_dir: Path) -> list[Template]:
    return [*BUILTIN, *load_own(state_dir)]


def write_catalog(state_dir: Path) -> None:
    _write(state_dir / CATALOG, {"schema": SCHEMA, "templates": [asdict(t) for t in all_templates(state_dir)]})


def upsert(state_dir: Path, name: str, instructions: str, keywords: list[str], template_id: str | None = None) -> Template:
    own = load_own(state_dir)
    taken = {t.id for t in all_templates(state_dir)} - {template_id}
    new_id = template_id or _slug(name)
    if template_id is None:
        base, n = new_id, 2
        while new_id in taken:
            new_id, n = f"{base}-{n}", n + 1
    if any(t.id == new_id for t in BUILTIN):
        raise ValueError("template bawaan tidak bisa diubah — buat salinannya")
    template = Template(new_id, name.strip() or "Template", instructions.strip(),
                        tuple(k.strip() for k in keywords if k.strip()), False)
    save_own(state_dir, [t for t in own if t.id != new_id] + [template])
    return template


def remove(state_dir: Path, template_id: str) -> None:
    save_own(state_dir, [t for t in load_own(state_dir) if t.id != template_id])


def choose(state_dir: Path, session_dir: Path, title: str | None, routine: bool = False) -> tuple[Template, bool]:
    """→ (template, chosen automatically). A missing chosen template falls back to automatic. A meeting that has a
    team-doc routine keeps the general format unless a template is chosen for it by hand."""
    templates = {t.id: t for t in all_templates(state_dir)}
    try:
        chosen = json.loads((session_dir / CHOICE).read_text(encoding="utf-8")).get("template")
    except (OSError, ValueError, AttributeError):
        chosen = None
    if chosen in templates:
        return templates[chosen], False
    if routine:
        return templates[DEFAULT], True
    text = (title or "").casefold()
    for template in [*load_own(state_dir), *BUILTIN]:
        if any(re.search(rf"(?<![\w]){re.escape(k.casefold())}(?![\w])", text) for k in template.keywords):
            return template, True
    return templates[DEFAULT], True


def set_choice(session_dir: Path, template_id: str | None) -> None:
    """None = back to automatic."""
    path = session_dir / CHOICE
    if template_id is None:
        path.unlink(missing_ok=True)
    else:
        _write(path, {"template": template_id})
