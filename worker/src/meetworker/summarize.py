"""Summary + action items → `<session>/summary.json`, by the engine chosen in Settings:
`claude -p` (Claude CLI, the user's Claude subscription), `codex exec` (Codex CLI, the user's ChatGPT/OpenAI sign-in)
or the Anthropic API with the user's own key (BYOK).

Input is the *corrected* transcript (annotations applied). A failed summary never fails the transcript:
it is stored with status `failed` / `auth_expired` and shown in the window.
"""

import json
import os
import re
import subprocess
import tempfile
import urllib.error
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable

from meetworker.annotations import apply, is_off_record, load_annotations
from meetworker.redact import Redactor
from meetworker.segments import Segment
from meetworker.session import SessionMeta, load_meta
from meetworker.templates import Template, choose
from meetworker.transcript import fmt_ts, load_segments

Run = Callable[..., subprocess.CompletedProcess]
FILENAME = "summary.json"
SENT = "summary-prompt.json"   # exactly what went to the engine (after masking), for "Lihat yang dikirim ke AI"
MODEL = "claude-sonnet-5-5"
ENGINES = ("claude", "codex", "api", "openai_compat")
API_MODELS = ("claude-sonnet-5-5", "claude-haiku-5-5", "claude-opus-5-5")
# Server-side refusal fallback; Haiku has none.
FALLBACK_MODELS = ("claude-sonnet-5-5", "claude-opus-5-5")


@dataclass(frozen=True)
class Engine:
    kind: str = "claude"                    # claude | codex | api | openai_compat
    claude_bin: str = "/opt/homebrew/bin/claude"
    codex_bin: str = "/opt/homebrew/bin/codex"
    api_model: str = MODEL
    api_key: Callable[[], str | None] = lambda: None
    api_client: Callable[[str], object] | None = None   # tests: key → fake client
    openai_base_url: str = "http://localhost:11434/v1"
    openai_model: str = "llama3.1"
    openai_api_key: Callable[[], str | None] = lambda: None
    openai_opener: Callable[..., object] | None = None  # tests: fake urllib opener

    @property
    def label(self) -> str:
        return {"claude": MODEL, "codex": "codex", "api": self.api_model,
                "openai_compat": self.openai_model}[self.kind]

SCHEMA = {
    "type": "object",
    "required": ["title", "summary", "summary_at", "decisions", "action_items", "chapters"],
    "properties": {
        "title": {"type": "string"},
        "summary": {"type": "array", "items": {"type": "string"}},
        "summary_at": {"type": "array", "items": {"type": "string"}},
        "decisions": {"type": "array", "items": {"type": "string"}},
        "chapters": {
            "type": "array",
            "items": {
                "type": "object",
                "required": ["title", "start", "end", "summary"],
                "properties": {
                    "title": {"type": "string"},
                    "start": {"type": "string"},
                    "end": {"type": "string"},
                    "summary": {"type": "string"},
                },
            },
        },
        "action_items": {
            "type": "array",
            "items": {
                "type": "object",
                "required": ["id", "title", "description", "target", "confidence", "evidence"],
                "properties": {
                    "id": {"type": "string"},
                    "title": {"type": "string"},
                    "description": {"type": "string"},
                    "mentioned_owner": {"type": ["string", "null"]},
                    "due": {"type": ["string", "null"]},
                    "target": {"enum": ["sprint", "pribadi"]},
                    "priority": {"enum": ["High", "Medium", "Low", None]},
                    "confidence": {"type": "number"},
                    "evidence": {
                        "type": "object",
                        "required": ["quote", "at"],
                        "properties": {"quote": {"type": "string"}, "at": {"type": "string"}},
                    },
                },
            },
        },
    },
}

SYSTEM_PROMPT = """Anda merangkum rapat kerja berbahasa Indonesia (sering bercampur istilah Inggris) dari transkrip otomatis.

Tentang transkrip:
- "{user}" adalah pemilik rekaman. Baris berlabel "Saya" atau "{user}" adalah ucapannya.
- "Peserta N" adalah peserta lain yang namanya belum diketahui. Nama orang yang DISEBUT di dalam kalimat belum tentu pembicara baris itu.
- Transkrip dibuat mesin: bisa ada salah dengar dan pengulangan. Jangan mengarang isi yang tidak ada.

Tugas — isi semua field sesuai schema:
- title: judul singkat (≤ 8 kata) yang menggambarkan isi rapat.
- summary: 3–7 poin ringkas, bahasa Indonesia yang rapi.
- summary_at: untuk tiap poin summary (urutan sama, jumlah sama), timestamp HH:MM:SS dari baris transkrip yang paling mendasari poin itu.
- chapters: 2–6 bab topik secara kronologis (untuk rapat singkat boleh 1–2):
  - title: judul topik singkat (≤ 6 kata).
  - start: timestamp HH:MM:SS awal topik di transkrip.
  - end: timestamp HH:MM:SS akhir topik di transkrip.
  - summary: 1 kalimat ringkas tentang bahasan di bab itu.
- decisions: keputusan yang benar-benar disepakati (boleh kosong).
- action_items: HANYA komitmen konkret ("nanti aku kerjain X", "tolong Y sebelum Jumat"), bukan wacana atau ide.
  - id: "A1", "A2", … berurutan.
  - target: "pribadi" bila tugas milik {user} sendiri dan bukan pekerjaan pengembangan produk tim (follow-up, administrasi, menghubungi orang); selain itu "sprint".
  - mentioned_owner: nama orang yang disebut bertanggung jawab, null bila tidak jelas.
  - due: tanggal YYYY-MM-DD hanya bila tenggat disebut; hitung relatif dari tanggal rapat. Selain itu null.
  - priority: High/Medium/Low hanya bila tersirat jelas, selain itu null.
  - evidence.quote: kutipan persis (potongan pendek) dari transkrip; evidence.at: timestamp barisnya (HH:MM:SS).
  - confidence: 0–1, seberapa yakin ini memang tugas yang disepakati.
"""


def transcript_for_prompt(meta: SessionMeta, segments: list[Segment], raw: dict) -> str:
    started = meta.started_at.astimezone()
    lines = [
        f"Judul kalender: {raw.get('title') or '-'}",
        f"Tanggal rapat: {started:%Y-%m-%d} ({started:%A}), mulai {started:%H:%M}",
        f"Undangan: {', '.join(raw.get('attendees') or []) or '-'}",
        "",
        "Transkrip:",
    ]
    lines += [f"[{fmt_ts(s.start)}] {s.speaker}: {s.text}" for s in segments]
    return "\n".join(lines)


ROUTINE_PROMPT = """
Rapat ini adalah rapat rutin "{name}". Tim mencatatnya di doc bersama dengan kategori: {categories}.
Isi juga doc_sections: untuk tiap kategori yang relevan, poin-poin singkat (satu kalimat, gaya notulen tim,
tanpa nama "Saya") tentang hal yang dibahas di rapat ini. Kategori yang tidak dibahas: jangan dicantumkan.
Jangan mengulang hal yang sama di dua kategori.
"""


def schema_for(categories: list[str] | None) -> dict:
    if not categories:
        return SCHEMA
    schema = json.loads(json.dumps(SCHEMA))
    schema["required"] = schema["required"] + ["doc_sections"]
    schema["properties"]["doc_sections"] = {
        "type": "array",
        "items": {"type": "object", "required": ["category", "items"], "properties": {
            "category": {"enum": categories},
            "items": {"type": "array", "items": {"type": "string"}}}},
    }
    return schema


MASKING_PROMPT = """
Beberapa data di transkrip diganti kode seperti [RAHASIA_1], [EMAIL_1], [TELEPON_1], [NOMOR_1]. Setelah ringkasan
selesai, kode itu otomatis diganti kembali ke nilai aslinya. Perlakukan kode seperti nama atau angka biasa dan tulis
persis apa adanya (dengan kurung siku) di tempat nilai itu disebut, termasuk di judul dan action item. Jangan menyebut
bahwa data disamarkan, dan jangan menebak isinya.
"""

TEMPLATE_PROMPT = """
Jenis rapat: {name}. Sesuaikan isi field dengan arahan berikut (schema tetap sama):
{instructions}
"""


def system_prompt(user_name: str, routine: dict | None = None, template: Template | None = None) -> str:
    categories = (routine or {}).get("categories") or None
    system = SYSTEM_PROMPT.format(user=user_name)
    if template and template.instructions:
        system += TEMPLATE_PROMPT.format(name=template.name, instructions=template.instructions)
    if categories:
        system += ROUTINE_PROMPT.format(name=routine["rule"], categories=", ".join(categories))
    return system


def strict_schema(schema: dict) -> dict:
    """The schema as strict structured outputs want it (OpenAI/Codex and the Anthropic API): every object closed
    (`additionalProperties: false`) with all its properties required (optional ones are already nullable), and
    every enum typed."""
    node = json.loads(json.dumps(schema))

    def visit(n: object) -> None:
        if not isinstance(n, dict):
            return
        if "enum" in n and "type" not in n:
            kinds = ["null" if v is None else "string" for v in n["enum"]]
            n["type"] = kinds[0] if len(set(kinds)) == 1 else sorted(set(kinds), key=kinds.index)
        if n.get("type") == "object":
            n["additionalProperties"] = False
            n["required"] = list(n.get("properties", {}))
        for value in n.values():   # properties, items and each property schema
            visit(value)

    visit(node)
    return node


def claude_cmd(claude_bin: str, user_name: str, routine: dict | None = None,
               template: Template | None = None, system: str | None = None) -> list[str]:
    """`system`: the full system prompt when the caller already built it (same text for every engine)."""
    categories = (routine or {}).get("categories") or None
    system = system or system_prompt(user_name, routine, template)
    return [
        claude_bin, "-p", "--model", MODEL, "--output-format", "json", "--no-session-persistence",
        "--setting-sources", "project", "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
        "--tools", "", "--disable-slash-commands",
        "--system-prompt", system,
        "--json-schema", json.dumps(schema_for(categories)),
    ]


def _hhmmss_seconds(value: object) -> int | None:
    if not isinstance(value, str) or not re.fullmatch(r"\d{2}:\d{2}:\d{2}", value):
        return None
    hh, mm, ss = (int(p) for p in value.split(":"))
    if mm >= 60 or ss >= 60:
        return None
    return hh * 3600 + mm * 60 + ss


def validate(output: object) -> dict:
    """Minimal structural check of `structured_output` (claude already validates against the schema)."""
    if not isinstance(output, dict):
        raise ValueError("structured_output missing")
    for key, kind in (("title", str), ("summary", list), ("decisions", list), ("action_items", list)):
        if not isinstance(output.get(key), kind):
            raise ValueError(f"field {key!r} missing or wrong type")
    # Where each summary point comes from in the audio; dropped (not fatal) when it does not line up.
    at = output.get("summary_at")
    if not (isinstance(at, list) and len(at) == len(output["summary"])
            and all(_hhmmss_seconds(a) is not None for a in at)):
        output.pop("summary_at", None)
    # Chronological chapters; malformed entries dropped cleanly, absent in older outputs stays valid.
    if "chapters" in output:
        raw_chapters = output.get("chapters")
        if isinstance(raw_chapters, list):
            cleaned = []
            for ch in raw_chapters:
                if not isinstance(ch, dict):
                    continue
                title = ch.get("title")
                start = ch.get("start")
                end = ch.get("end")
                summary_text = ch.get("summary", "")
                start_sec = _hhmmss_seconds(start)
                end_sec = _hhmmss_seconds(end)
                if (isinstance(title, str) and title.strip()
                        and start_sec is not None and end_sec is not None and end_sec >= start_sec
                        and isinstance(summary_text, str)):
                    cleaned.append({
                        "title": title.strip(),
                        "start": start,
                        "end": end,
                        "summary": summary_text.strip(),
                    })
            output["chapters"] = cleaned
        else:
            output.pop("chapters", None)
    for item in output["action_items"]:
        for key in ("id", "title", "target", "evidence"):
            if key not in item:
                raise ValueError(f"action item without {key!r}")
        if item["target"] not in ("sprint", "pribadi"):
            raise ValueError(f"bad target {item['target']!r}")
    return output


def is_auth_error(message: str) -> bool:
    lower = message.lower()
    return "401" in message or "authenticat" in lower or "not logged in" in lower


def codex_cmd(codex_bin: str, schema_file: Path, out_file: Path) -> list[str]:
    """Read-only, no session files, outside a git repo; the prompt comes on stdin ("-")."""
    return [codex_bin, "exec", "--skip-git-repo-check", "--ephemeral", "--sandbox", "read-only", "--color", "never",
            "--output-schema", str(schema_file), "--output-last-message", str(out_file), "-"]


def run_codex(engine: Engine, system: str, prompt: str, schema: dict, workdir: Path,
              run: Run) -> tuple[str, dict | None, str | None]:
    with tempfile.TemporaryDirectory(dir=workdir) as tmp:
        schema_file, out_file = Path(tmp) / "schema.json", Path(tmp) / "last.json"
        schema_file.write_text(json.dumps(strict_schema(schema)), encoding="utf-8")
        out = run(codex_cmd(engine.codex_bin, schema_file, out_file), input=f"{system}\n\n{prompt}",
                  capture_output=True, text=True, timeout=900, cwd=workdir)
        message = (out.stderr or out.stdout or "").strip()
        if out.returncode != 0:
            return ("auth_expired" if is_auth_error(message) else "failed"), None, message[-500:] or f"codex exit {out.returncode}"
        try:
            return "ok", validate(json.loads(out_file.read_text(encoding="utf-8"))), None
        except (OSError, ValueError) as exc:
            return "failed", None, f"output codex tidak terbaca: {exc}"


def run_api(engine: Engine, system: str, prompt: str, schema: dict) -> tuple[str, dict | None, str | None]:
    import anthropic

    key = engine.api_key()
    if not key:
        return "auth_expired", None, "Belum ada API key Anthropic — isi di Pengaturan › Koneksi."
    client = engine.api_client(key) if engine.api_client else anthropic.Anthropic(api_key=key, timeout=600)
    extra = ({"betas": ["server-side-fallback-2026-07-01"], "fallbacks": "default"}
             if engine.api_model in FALLBACK_MODELS else {})
    try:
        response = client.beta.messages.create(
            model=engine.api_model, max_tokens=16000, system=system,
            messages=[{"role": "user", "content": prompt}],
            output_config={"format": {"type": "json_schema", "schema": strict_schema(schema)}}, **extra)
    except anthropic.AuthenticationError:
        return "auth_expired", None, "API key Anthropic ditolak — periksa atau ganti key di Pengaturan › Koneksi."
    except anthropic.PermissionDeniedError as exc:
        return "failed", None, f"API key tidak punya akses: {exc.message}"[:500]
    except anthropic.RateLimitError:
        return "failed", None, "Batas pemakaian API tercapai — coba lagi nanti."
    except anthropic.APIStatusError as exc:
        return "failed", None, f"API error {exc.status_code}: {exc.message}"[:500]
    except anthropic.APIConnectionError as exc:
        return "failed", None, f"tidak bisa menghubungi API Anthropic: {exc}"[:500]
    if response.stop_reason == "refusal":
        return "failed", None, "Claude menolak merangkum transkrip ini."
    if response.stop_reason == "max_tokens":
        return "failed", None, "ringkasan terpotong (max_tokens)"
    text = next((b.text for b in response.content if b.type == "text"), "")
    try:
        return "ok", validate(json.loads(text)), None
    except ValueError as exc:
        return "failed", None, f"output API tidak terbaca: {exc}"


def _extract_json_object(text: str) -> dict:
    """Parse JSON from an OpenAI-compatible response, tolerating markdown code fences."""
    cleaned = text.strip()
    fenced = re.search(r"```(?:json)?\s*(\{.*\})\s*```", cleaned, re.DOTALL)
    if fenced:
        cleaned = fenced.group(1)
    elif not cleaned.startswith("{") and "{" in cleaned and "}" in cleaned:
        cleaned = cleaned[cleaned.find("{"):cleaned.rfind("}") + 1]
    data = json.loads(cleaned)
    if not isinstance(data, dict):
        raise ValueError("output bukan objek JSON")
    return data


def openai_compat_request(engine: Engine, system: str, prompt: str, schema: dict,
                          timeout: int = 300) -> tuple[str, dict | None, str | None]:
    """POST `{base_url}/chat/completions` for OpenAI, OpenRouter, Ollama, or LM Studio (pure stdlib urllib)."""
    base = (engine.openai_base_url or "").strip().rstrip("/")
    model = (engine.openai_model or "").strip()
    if not base or not model:
        return "failed", None, "Base URL atau nama model OpenAI-compatible belum diisi di Pengaturan › Koneksi."
    url = base if base.endswith("/chat/completions") else f"{base}/chat/completions"
    headers = {"Content-Type": "application/json"}
    key = engine.openai_api_key()
    if key:
        headers["Authorization"] = f"Bearer {key}"
    opener = engine.openai_opener or urllib.request.urlopen
    strict = strict_schema(schema)

    def send(payload: dict) -> dict:
        req = urllib.request.Request(url, data=json.dumps(payload).encode("utf-8"), headers=headers, method="POST")
        with opener(req, timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8"))

    first_payload = {
        "model": model,
        "temperature": 0.2,
        "messages": [{"role": "system", "content": system}, {"role": "user", "content": prompt}],
        "response_format": {
            "type": "json_schema",
            "json_schema": {"name": "meetrecorder_output", "strict": True, "schema": strict},
        },
    }
    try:
        try:
            body = send(first_payload)
        except urllib.error.HTTPError as exc:
            if exc.code not in (400, 422):
                raise
            # Many local servers (older Ollama / LM Studio models) support json_object but reject json_schema.
            fallback_system = f"{system}\n\nBalas HANYA dengan objek JSON valid sesuai schema ini:\n{json.dumps(strict)}"
            fallback_payload = {
                "model": model,
                "temperature": 0.2,
                "messages": [{"role": "system", "content": fallback_system}, {"role": "user", "content": prompt}],
                "response_format": {"type": "json_object"},
            }
            body = send(fallback_payload)
    except urllib.error.HTTPError as exc:
        detail = ""
        try:
            detail = exc.read().decode("utf-8", errors="replace")[:300]
        except Exception:
            pass
        if exc.code in (401, 403):
            return "auth_expired", None, f"API key ditolak ({exc.code}) — periksa key di Pengaturan › Koneksi."
        return "failed", None, f"Server error {exc.code}: {detail or exc.reason}"[:500]
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        return "failed", None, f"Tidak dapat menghubungi server {base}: {exc}"[:500]
    except ValueError as exc:
        return "failed", None, f"Respons server tidak terbaca: {exc}"[:500]

    choices = body.get("choices") if isinstance(body, dict) else None
    if not choices or not isinstance(choices, list):
        return "failed", None, f"Respons server kosong: {str(body)[:200]}"
    message = (choices[0] or {}).get("message") or {}
    content = message.get("content") or ""
    if isinstance(content, list):
        content = "".join(str(part.get("text", "")) for part in content if isinstance(part, dict))
    try:
        return "ok", _extract_json_object(str(content)), None
    except ValueError as exc:
        return "failed", None, f"Output JSON model tidak valid: {exc}"[:500]


def run_openai_compat(engine: Engine, system: str, prompt: str, schema: dict) -> tuple[str, dict | None, str | None]:
    status, parsed, error = openai_compat_request(engine, system, prompt, schema, timeout=600)
    if status != "ok":
        return status, None, error
    try:
        return "ok", validate(parsed), None
    except ValueError as exc:
        return "failed", None, f"output model tidak sesuai schema: {exc}"


def interpret(stdout: str) -> tuple[str, dict | None, str | None]:
    """→ (status, summary fields, error). status: ok | failed | auth_expired"""
    try:
        data = json.loads(stdout[stdout.find("{"):])
    except ValueError:
        return "failed", None, f"output claude tidak terbaca: {stdout[:200]!r}"
    if data.get("is_error"):
        message = str(data.get("result") or data.get("subtype") or "error")
        return ("auth_expired" if is_auth_error(message) else "failed"), None, message[:500]
    try:
        return "ok", validate(data.get("structured_output")), None
    except ValueError as exc:
        return "failed", None, str(exc)


def write_summary(session_dir: Path, record: dict) -> None:
    path = session_dir / FILENAME
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(record, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, path)


def write_sent(session_dir: Path, record: dict) -> None:
    record = dict(record, generated_at=datetime.now(timezone.utc).isoformat(timespec="seconds"))
    path = session_dir / SENT
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(record, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, path)


def load_summary(session_dir: Path) -> dict | None:
    path = session_dir / FILENAME
    return json.loads(path.read_text(encoding="utf-8")) if path.exists() else None


def keep_written(session_dir: Path, sections: list[dict]) -> list[dict]:
    """Once notes are in the team doc, a regenerated summary must not offer them again in new words:
    the written notes come back exactly as written (published.json), new notes start unticked."""
    try:
        state = json.loads((session_dir / "published.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return sections
    written = (state.get("routine") or {}).get("written") or []
    if not written:
        return sections
    out: dict[str, list[dict]] = {}
    for w in written:
        out.setdefault(w["category"], []).append({"text": w["text"], "include": True})
    for section in sections:
        items = out.setdefault(section["category"], [])
        for item in section["items"]:
            if all(i["text"] != item["text"] for i in items):
                items.append({"text": item["text"], "include": False})
    return [{"category": c, "items": items} for c, items in out.items()]


def summarize_session(session_dir: Path, claude_bin: str, user_name: str, workdir: Path,
                      run: Run = subprocess.run, routine: dict | None = None, engine: Engine | None = None,
                      state_dir: Path | None = None, redact: bool = False, secret_words: list[str] | None = None,
                      language: str = "id") -> dict:
    """`routine` (from routines.routine_context) adds per-category notes for the team's running doc."""
    meta = load_meta(session_dir)
    raw = json.loads((session_dir / "transcript.json").read_text(encoding="utf-8"))
    annotations = load_annotations(session_dir)
    raw_segments = load_segments(session_dir / "transcript.json")
    off = [is_off_record(s, annotations.off_record) for s in raw_segments]
    # Edits are matched by line number, so apply them to the whole transcript before leaving lines out.
    segments = [s for s, hidden in zip(apply(raw_segments, annotations), off) if not hidden]
    skipped = sum(off)
    redactor = Redactor(secret_words) if redact else None
    prompt = transcript_for_prompt(meta, segments, raw)
    if redactor:
        prompt = redactor.redact(prompt)
    workdir.mkdir(parents=True, exist_ok=True)
    engine = engine or Engine(claude_bin=claude_bin)
    schema = schema_for((routine or {}).get("categories") or None)
    template, auto = choose(state_dir, session_dir, raw.get("title"), routine=bool(routine)) if state_dir else (None, True)
    system = system_prompt(user_name, routine, template)
    if redactor and redactor.counts:
        system += MASKING_PROMPT
    if language == "en":
        system += "\nWrite every field (title, summary, decisions, action items, chapters, notes) in English, whatever language the meeting was in.\n"
    try:
        if engine.kind == "codex":
            status, fields, error = run_codex(engine, system, prompt, schema, workdir, run)
        elif engine.kind == "api":
            status, fields, error = run_api(engine, system, prompt, schema)
        elif engine.kind == "openai_compat":
            status, fields, error = run_openai_compat(engine, system, prompt, schema)
        else:
            out = run(claude_cmd(engine.claude_bin, user_name, routine, template, system), input=prompt, capture_output=True,
                      text=True, timeout=600, cwd=workdir)
            status, fields, error = interpret(out.stdout)
    except (OSError, subprocess.SubprocessError) as exc:
        status, fields, error = "failed", None, repr(exc)
    if fields and redactor:
        fields = redactor.restore(fields)
    privacy = {"redacted": sum((redactor.counts if redactor else {}).values()),
               "by_kind": redactor.counts if redactor else {}, "skipped_lines": skipped, "masking": bool(redactor)}
    write_sent(session_dir, {"schema": "meetrec.summary-prompt.v1", "engine": engine.kind, "model": engine.label,
                             "template": template.name if template else None, "privacy": privacy,
                             "system": system, "prompt": prompt})
    record = {
        "schema": "meetrec.summary.v1",
        "status": status,
        "error": error,
        "model": engine.label,
        "engine": engine.kind,
        "privacy": privacy,
        "template": {"id": template.id, "name": template.name, "auto": auto} if template else None,
        "generated_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
    }
    if fields:
        previous = load_summary(session_dir) or {}
        done = {str(i.get("title", "")).casefold() for i in previous.get("action_items", []) if i.get("done")}
        for item in fields["action_items"]:
            item.setdefault("include", True)
            if str(item.get("title", "")).casefold() in done:
                item["done"] = True
        sections = fields.pop("doc_sections", None)
        record.update(fields)
        if routine:
            record["routine"] = dict(routine, sections=keep_written(session_dir, [
                {"category": s["category"], "items": [{"text": t, "include": True} for t in s.get("items", []) if t.strip()]}
                for s in (sections or []) if s.get("items")]))
    elif routine:
        record["routine"] = dict(routine, sections=keep_written(session_dir, []))
    write_summary(session_dir, record)
    return record
