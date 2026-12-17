"""Questions over the library ("Tanya tentang meeting Anda") and follow-up drafts ("Tulis follow-up").

Both go through the summary engine chosen in Settings and follow the same privacy rules as a summary: sensitive data is
masked before it leaves the Mac and restored in the answer, lines marked off the record are never included, and private
meetings are left out of questions unless the caller asks for them. Nothing here sends a message or changes a meeting:
the window shows the result, and the user copies or sends it.

New module on purpose: the recording / summary / publish path does not import it.
"""

import json
import os
import subprocess
import tempfile
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Callable

from meetworker import history
from meetworker.session import load_meta
from meetworker.redact import Redactor
from meetworker.summarize import (FALLBACK_MODELS, MODEL, Engine, codex_cmd, is_auth_error, openai_compat_request,
                                   strict_schema)

Run = Callable[..., subprocess.CompletedProcess]
MAX_CONTEXT_CHARS = 60_000

ASK_SCHEMA = {
    "type": "object",
    "required": ["answer", "sources"],
    "properties": {
        "answer": {"type": "string"},
        "sources": {"type": "array", "items": {
            "type": "object", "required": ["meeting_id", "note"],
            "properties": {"meeting_id": {"type": "string"}, "note": {"type": "string"}}}},
    },
}
DRAFT_SCHEMA = {"type": "object", "required": ["message"], "properties": {"message": {"type": "string"}}}

ASK_PROMPT = """Anda asisten untuk catatan meeting pengguna ({user}). Jawab pertanyaan pengguna HANYA dari data meeting di bawah.
- Jawab singkat dan konkret dalam Bahasa Indonesia (kecuali pengguna bertanya dalam bahasa lain), maksimal sekitar 120 kata.
- Sebut judul meeting dan tanggalnya saat mengutip. Jangan mengarang; kalau datanya tidak ada, katakan terus terang.
- sources: meeting yang Anda pakai, meeting_id persis seperti di data, note = satu frasa pendek tentang bagiannya.
- Transkrip dibuat mesin; "Peserta N" berarti pembicara yang belum diberi nama."""

DRAFT_PROMPT = """Anda membantu {user} menulis pesan follow-up singkat di chat kerja (Lark/WhatsApp) setelah sebuah meeting.
- Tujuan: menanyakan atau mengingatkan satu hal pada {owner}, sesuai tugas di bawah. Sopan, hangat, langsung ke inti.
- Panjang 2 sampai 3 kalimat, tanpa salam pembuka berlebihan, tanpa emoji, tanpa tanda tangan.
- Sebut konteksnya (meeting apa) dan tenggatnya bila ada. Jangan menambah fakta yang tidak ada di data.
- Tulis dalam {language}.
{variant}"""

MASKING_NOTE = """
Beberapa data diganti kode seperti [RAHASIA_1], [EMAIL_1]. Tulis kode itu persis apa adanya (dengan kurung siku) di tempat
nilainya disebut; kode otomatis diganti kembali di Mac pengguna. Jangan menyebut bahwa data disamarkan."""


@dataclass(frozen=True)
class Reply:
    status: str                 # ok | failed | auth_expired
    data: dict | None = None
    error: str | None = None


def _claude_cmd(engine: Engine, system: str, schema: dict) -> list[str]:
    return [engine.claude_bin, "-p", "--model", MODEL, "--output-format", "json", "--no-session-persistence",
            "--setting-sources", "project", "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
            "--tools", "", "--disable-slash-commands", "--system-prompt", system, "--json-schema", json.dumps(schema)]


def _check(output: object, schema: dict) -> dict:
    if not isinstance(output, dict):
        raise ValueError("output kosong")
    for key in schema["required"]:
        if key not in output:
            raise ValueError(f"field {key!r} tidak ada")
    return output


def structured(engine: Engine, system: str, prompt: str, schema: dict, workdir: Path, run: Run = subprocess.run) -> Reply:
    """One structured answer from the chosen engine (same three engines as a summary)."""
    workdir.mkdir(parents=True, exist_ok=True)
    try:
        if engine.kind == "codex":
            with tempfile.TemporaryDirectory(dir=workdir) as tmp:
                schema_file, out_file = Path(tmp) / "schema.json", Path(tmp) / "last.json"
                schema_file.write_text(json.dumps(strict_schema(schema)), encoding="utf-8")
                out = run(codex_cmd(engine.codex_bin, schema_file, out_file), input=f"{system}\n\n{prompt}",
                          capture_output=True, text=True, timeout=600, cwd=workdir)
                message = (out.stderr or out.stdout or "").strip()
                if out.returncode != 0:
                    return Reply("auth_expired" if is_auth_error(message) else "failed", error=message[-400:] or "codex gagal")
                return Reply("ok", _check(json.loads(out_file.read_text(encoding="utf-8")), schema))
        if engine.kind == "api":
            return _api(engine, system, prompt, schema)
        if engine.kind == "openai_compat":
            status, data, error = openai_compat_request(engine, system, prompt, schema, timeout=300)
            if status != "ok":
                return Reply(status, error=error)
            return Reply("ok", _check(data, schema))
        out = run(_claude_cmd(engine, system, schema), input=prompt, capture_output=True, text=True, timeout=300, cwd=workdir)
        data = json.loads(out.stdout[out.stdout.find("{"):])
        if data.get("is_error"):
            message = str(data.get("result") or data.get("subtype") or "error")
            return Reply("auth_expired" if is_auth_error(message) else "failed", error=message[:400])
        return Reply("ok", _check(data.get("structured_output"), schema))
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        return Reply("failed", error=str(exc)[:400])


def _api(engine: Engine, system: str, prompt: str, schema: dict) -> Reply:
    import anthropic

    key = engine.api_key()
    if not key:
        return Reply("auth_expired", error="Belum ada API key Anthropic — isi di Pengaturan › Koneksi.")
    client = engine.api_client(key) if engine.api_client else anthropic.Anthropic(api_key=key, timeout=300)
    extra = ({"betas": ["server-side-fallback-2026-07-01"], "fallbacks": "default"}
             if engine.api_model in FALLBACK_MODELS else {})
    try:
        response = client.beta.messages.create(
            model=engine.api_model, max_tokens=4000, system=system, messages=[{"role": "user", "content": prompt}],
            output_config={"format": {"type": "json_schema", "schema": strict_schema(schema)}}, **extra)
    except anthropic.AuthenticationError:
        return Reply("auth_expired", error="API key Anthropic ditolak — periksa di Pengaturan › Koneksi.")
    except anthropic.APIStatusError as exc:
        return Reply("failed", error=f"API error {exc.status_code}: {exc.message}"[:400])
    except anthropic.APIConnectionError as exc:
        return Reply("failed", error=f"tidak bisa menghubungi API Anthropic: {exc}"[:400])
    text = next((b.text for b in response.content if b.type == "text"), "")
    return Reply("ok", _check(json.loads(text), schema))


def _context(found: list[history.Meeting], question: str, include_private: bool, state_dir: Path | None = None) -> str:
    """Summaries of the recent meetings, then transcript lines that match the question's words."""
    blocks = []
    for m in found:
        s = m.summary if m.summary and m.summary.get("status") == "ok" else None
        head = f"## {m.title} | id={m.meta.id} | {m.meta.started_at.astimezone():%Y-%m-%d %H:%M}"
        if not s:
            blocks.append(head + "\n(belum ada ringkasan)")
            continue
        lines = [head, *(f"- {p}" for p in s.get("summary", []))]
        lines += [f"- Keputusan: {d}" for d in s.get("decisions", [])]
        for item in s.get("action_items", []):
            if item.get("include", True):
                done = " (selesai)" if item.get("done") else ""
                lines.append(f"- Tugas{done}: {item.get('title')} | untuk {item.get('mentioned_owner') or '-'} "
                             f"| tenggat {item.get('due') or '-'}")
        blocks.append("\n".join(lines))
    text = "\n\n".join(blocks)
    hits = [h for h in history.search(found, question, limit=12, state_dir=state_dir, include_private=include_private)
            if h["where"] == "transkrip"]
    if hits:
        text += "\n\n## Kutipan transkrip yang cocok\n" + "\n".join(
            f"- {h['title']} (id={h['meeting_id']}, {h['date']}) [{h['at']}] {h['speaker']}: {h['text']}" for h in hits)
    return text[:MAX_CONTEXT_CHARS]


def ask(roots: tuple[Path, ...], question: str, engine: Engine, user_name: str, workdir: Path, days: int = 60,
        include_private: bool = False, redact: bool = True, secret_words: list[str] | None = None,
        language: str = "id", run: Run = subprocess.run, now: datetime | None = None,
        state_dir: Path | None = None) -> dict:
    found = history.meetings(roots, days, include_private, now=now)[:40]
    if not found:
        return {"ok": True, "answer": "Belum ada meeting dengan transkrip dalam %d hari terakhir." % days, "sources": []}
    redactor = Redactor(secret_words) if redact else None
    context = _context(found, question, include_private, state_dir=state_dir)
    prompt = f"Pertanyaan: {question}\n\nData meeting:\n{context}"
    system = ASK_PROMPT.format(user=user_name)
    if language == "en":
        system += "\nAnswer in English."
    if redactor:
        prompt = redactor.redact(prompt)
        if redactor.counts:
            system += MASKING_NOTE
    reply = structured(engine, system, prompt, ASK_SCHEMA, workdir, run)
    if reply.status != "ok":
        return {"ok": False, "status": reply.status, "error": reply.error}
    data = redactor.restore(reply.data) if redactor else reply.data
    titles = {m.meta.id: m for m in found}
    sources = []
    for src in data.get("sources", []):
        m = titles.get(src.get("meeting_id"))
        if m:
            sources.append({"meeting_id": m.meta.id, "title": m.title, "date": m.meta.started_at.astimezone().date().isoformat(),
                            "note": src.get("note", "")})
    return {"ok": True, "answer": data["answer"], "sources": sources}


def draft_followup(session_dir: Path, item_id: str, engine: Engine, user_name: str, workdir: Path, previous: str = "",
                   redact: bool = True, secret_words: list[str] | None = None, language: str = "id",
                   run: Run = subprocess.run) -> dict:
    summary = history._json(session_dir / "summary.json") or {}
    if summary.get("status") != "ok":
        return {"ok": False, "status": "failed", "error": "meeting ini belum punya ringkasan"}
    item = next((i for i in summary.get("action_items", []) if i.get("id") == item_id), None)
    if not item:
        return {"ok": False, "status": "failed", "error": f"action item {item_id} tidak ditemukan"}
    transcript = history._json(session_dir / "transcript.json") or {}
    owner = (item.get("mentioned_owner") or "").strip() or "yang bersangkutan"
    evidence = item.get("evidence") or {}
    started = load_meta(session_dir).started_at.astimezone()
    prompt = "\n".join([
        f"Meeting: {transcript.get('title') or summary.get('title') or session_dir.name} ({started:%Y-%m-%d})",
        f"Tugas: {item.get('title')}", f"Rincian: {item.get('description') or '-'}",
        f"Untuk: {owner}", f"Tenggat: {item.get('due') or '-'}",
        f"Kutipan dari meeting: \"{evidence.get('quote', '')}\"",
        "Ringkasan meeting:", *(f"- {p}" for p in summary.get("summary", [])),
    ])
    variant = (f"\nTulis ulang dengan kata-kata yang berbeda dari draf ini:\n\"{previous}\"" if previous.strip() else "")
    system = DRAFT_PROMPT.format(user=user_name, owner=owner, variant=variant,
                                 language="English" if language == "en" else "Bahasa Indonesia")
    redactor = Redactor(secret_words) if redact else None
    if redactor:
        prompt, system = redactor.redact(prompt), redactor.redact(system)
        if redactor.counts:
            system += MASKING_NOTE
    reply = structured(engine, system, prompt, DRAFT_SCHEMA, workdir, run)
    if reply.status != "ok":
        return {"ok": False, "status": reply.status, "error": reply.error}
    message = (redactor.restore(reply.data["message"]) if redactor else reply.data["message"]).strip()
    return {"ok": True, "message": message, "owner": owner}


def write_result(path: Path, result: dict) -> None:
    """Atomic: the window reads this file as soon as the command exits."""
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, path)
