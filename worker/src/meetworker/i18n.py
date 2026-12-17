"""The worker speaks the app's language in what the window and notifications show.

The window passes MEETREC_LANG ("id" or "en"); the background agent inherits nothing, so it falls back to the
saved app choice in settings (ui_language) and then to Indonesian. Text is written in Indonesian in the code and
translated here at the edges (setup.json, connections.json, notifications), so the logic and its tests stay as they are.
"""

import os
import re

EN = {
    # setup.json
    "Mengubah audio untuk transkripsi": "Converts audio for transcription",
    "Mesin transkripsi (jalan di Mac Anda)": "Transcription engine (runs on your Mac)",
    "Ringkasan dan action item": "Summaries and action items",
    "Doc Lark, kalender Lark, Hermes": "Lark docs, Lark calendar, Hermes",
    "Judul dan peserta dari Google Calendar": "Titles and attendees from Google Calendar",
    "Pemasang alat di Mac": "Installs tools on the Mac",
    "Belum ada. Dipasang sekali; Terminal akan meminta password admin Mac Anda.":
        "Not installed. Installed once; Terminal will ask for your Mac admin password.",
    "Pasang": "Install",
    "Menyimpan catatan ke Lark Docs, kalender Lark": "Saves notes to Lark Docs, Lark calendar",
    "Belum terpasang": "Not installed",
    "Belum terpasang (opsional)": "Not installed (optional)",
    "Transkripsi": "Transcription",
    "Memperbaiki hasil": "Improves results",
    "Lanjutkan": "Resume",
    "Unduh": "Download",
    "Worker otomatis": "Background worker",
    "Memproses rekaman di latar belakang tiap menit": "Processes recordings in the background every minute",
    "Aktif": "Active",
    "Belum aktif": "Not active",
    "Aktifkan": "Turn on",
    "Nama Anda": "Your name",
    "Dipakai sebagai \"Saya\" di transkrip dan ringkasan": "Used as \"Me\" in transcripts and summaries",
    "Belum diisi": "Not set",
    "Isi": "Set",
    "Whisper large-v3-turbo (transkripsi)": "Whisper large-v3-turbo (transcription)",
    "Whisper large-v3-turbo q5_0 (transkripsi)": "Whisper large-v3-turbo q5_0 (transcription)",
    "Silero VAD (deteksi suara)": "Silero VAD (voice detection)",
    "pyannote segmentation (pemisah pembicara)": "pyannote segmentation (speaker separation)",
    "3D-Speaker embedding (pembeda suara)": "3D-Speaker embedding (voice recognition)",
    "uv (penjalan Python)": "uv (Python runner)",
    # connections.json
    "Ringkasan & action item": "Summaries & action items",
    "Ringkasan & action item lewat Codex CLI": "Summaries & action items through Codex CLI",
    "Ringkasan & action item, ditagih per pemakaian ke akun API Anda": "Summaries & action items, billed per use to your API account",
    "Doc, mention Hermes, doc rutin, kalender Lark": "Docs, Hermes mentions, routine docs, Lark calendar",
    "Menyimpan catatan meeting ke Lark Docs, kalender Lark": "Saves meeting notes to Lark Docs, Lark calendar",
    "Judul & peserta meeting Google Meet": "Google Meet titles & attendees",
    "Terhubung": "Connected",
    "Belum login": "Not signed in",
    "Login kedaluwarsa": "Sign-in expired",
    "Login kedaluwarsa atau belum login": "Sign-in expired or not signed in",
    "Kurang izin kalender": "Missing calendar permission",
    "Codex CLI belum terpasang": "Codex CLI not installed",
    "Belum ada API key — isi di bagian Mesin ringkasan di atas": "No API key yet: enter it under Summary engine above",
    "API key ditolak — ganti key-nya": "API key rejected: replace it",
    "API key tidak punya akses ke model ini": "API key has no access to this model",
    # notifications
    "Login Claude CLI kedaluwarsa — buka Pengaturan › Koneksi": "Claude CLI sign-in expired: open Settings › Connections",
    "Login Codex CLI kedaluwarsa — buka Pengaturan › Koneksi": "Codex CLI sign-in expired: open Settings › Connections",
    "API key Anthropic belum ada atau ditolak — buka Pengaturan › Koneksi": "Anthropic API key missing or rejected: open Settings › Connections",
    "Belum ada API key Anthropic — isi di Pengaturan › Koneksi.": "No Anthropic API key yet: enter it in Settings › Connections.",
}

MONTHS = {"Jan": "Jan", "Feb": "Feb", "Mar": "Mar", "Apr": "Apr", "Mei": "May", "Jun": "Jun", "Jul": "Jul",
          "Agu": "Aug", "Sep": "Sep", "Okt": "Oct", "Nov": "Nov", "Des": "Dec"}


def _month(m: re.Match) -> str:
    return f"{m.group(1)} {MONTHS.get(m.group(2), m.group(2))}"


PATTERNS = [
    (re.compile(r"^Belum diunduh · (.+)$"), lambda m: f"Not downloaded · {m.group(1)}"),
    (re.compile(r"^Terputus \((.+)\) — lanjutkan unduhan$"), lambda m: f"Interrupted ({m.group(1)}): resume the download"),
    (re.compile(r"^Berlaku s/d (\d+) (\w+)$"), lambda m: "Valid until " + _month(m)),
    (re.compile(r"^Segera habis \((\d+) (\w+)\) — login ulang$"),
     lambda m: f"Expires soon ({m.group(1)} {MONTHS.get(m.group(2), m.group(2))}): sign in again"),
    (re.compile(r"^Kurang izin: (.+)$"), lambda m: f"Missing permissions: {m.group(1)}"),
    (re.compile(r"^Tidak bisa mengecek: (.+)$"), lambda m: f"Could not check: {m.group(1)}"),
    (re.compile(r"^Model (.+) tidak tersedia untuk akun ini$"), lambda m: f"Model {m.group(1)} is not available for this account"),
    (re.compile(r"^Transkrip siap: (.+)$"), lambda m: f"Transcript ready: {m.group(1)}"),
    (re.compile(r"^Gagal memproses (.+?): (.+)$"), lambda m: f"Could not process {m.group(1)}: {m.group(2)}"),
    (re.compile(r"^Ringkasan siap: (.+)$"), lambda m: f"Summary ready: {m.group(1)}"),
    (re.compile(r"^Ringkasan gagal: (.+)$"), lambda m: f"Summary failed: {m.group(1)}"),
    (re.compile(r"^Tersimpan ke Lark: (.+)$"), lambda m: f"Saved to Lark: {m.group(1)}"),
    (re.compile(r"^Gagal menyimpan otomatis ke Lark: (.+)$"), lambda m: f"Could not auto-save to Lark: {m.group(1)}"),
    (re.compile(r"^Hermes membalas: (.+)$"), lambda m: f"Hermes replied: {m.group(1)}"),
    (re.compile(r"^(.+): perlu login — buka Pengaturan › Koneksi$"), lambda m: f"{m.group(1)}: sign in needed, open Settings › Connections"),
]


def language() -> str:
    lang = os.environ.get("MEETREC_LANG", "")
    if not lang:
        try:
            from meetworker.config import default_config
            from meetworker.settings import load_settings
            lang = load_settings(default_config().state_dir).ui_language or ""
        except Exception:  # noqa: BLE001 (any failure means: default language)
            lang = ""
    return "en" if lang.startswith("en") else "id"


def tr(text: str, lang: str | None = None) -> str:
    if (lang or language()) != "en" or not isinstance(text, str):
        return text
    if text in EN:
        return EN[text]
    for pattern, render in PATTERNS:
        m = pattern.match(text)
        if m:
            # The parts inside can be translatable too ("Claude: Login kedaluwarsa").
            return render(m)
    head, sep, tail = text.partition(": ")
    if sep and tail in EN:
        return f"{head}: {EN[tail]}"
    return text


def localize_items(record: dict, lang: str | None = None, fields=("name", "purpose", "detail")) -> dict:
    """setup.json / connections.json: translate the human fields of every item (and action labels)."""
    lang = lang or language()
    if lang != "en":
        return record
    out = dict(record)
    items = []
    for item in record.get("items", []):
        item = dict(item)
        for f in fields:
            if f in item:
                item[f] = tr(item[f], lang)
        if isinstance(item.get("action"), dict) and "label" in item["action"]:
            item["action"] = dict(item["action"], label=tr(item["action"]["label"], lang))
        items.append(item)
    out["items"] = items
    return out
