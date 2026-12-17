"""Sensitive data stays on the Mac: masked before the transcript goes to the summary engine, restored after.

Pattern data (email, phone, ID/account/card numbers, NPWP, links) and the user's own secret words
(`<state>/secret-words.txt`: client names, project codes, amounts) become `[EMAIL_1]`, `[RAHASIA_2]`, …; the same
value always gets the same code within one meeting, so the summary still reads naturally. The summary that comes back
has the codes swapped back to the real values on this Mac.
"""

import re
from pathlib import Path

SECRET_WORDS = "secret-words.txt"
SECRET_TEMPLATE = """# Kata rahasia: tidak pernah dikirim ke mesin ringkasan (diganti kode, dikembalikan di Mac Anda).
# Satu kata atau frasa per baris, mis. nama klien, nama proyek, nilai kontrak. Baris diawali # diabaikan.
"""

# Order matters: the more specific patterns first, so an NPWP is not taken for a phone number.
PATTERNS: list[tuple[str, re.Pattern]] = [
    ("EMAIL", re.compile(r"\b[\w.+-]+@[\w-]+(?:\.[\w-]+)+\b")),
    ("LINK", re.compile(r"\bhttps?://\S+|\bwww\.\S+", re.IGNORECASE)),
    ("NPWP", re.compile(r"\b\d{2}\.\d{3}\.\d{3}\.\d-\d{3}\.\d{3}\b")),
    ("TELEPON", re.compile(r"(?<![\w.])(?:\+62|62|0)8\d{1,3}(?:[\s.-]?\d{2,4}){2,4}(?![\w])")),
    ("NOMOR", re.compile(r"(?<![\w.,])\d(?:[\s-]?\d){9,}(?![\w])")),   # NIK, account and card numbers: 10+ digits
]
TOKEN = re.compile(r"\[?\b(EMAIL|LINK|NPWP|TELEPON|NOMOR|RAHASIA)_(\d+)\b\]?")


def load_secret_words(state_dir: Path) -> list[str]:
    path = state_dir / SECRET_WORDS
    if not path.exists():
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(SECRET_TEMPLATE, encoding="utf-8")
        except OSError:
            pass
        return []
    words = []
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            words.append(line)
    return sorted(set(words), key=len, reverse=True)   # longest first: "PT Sinar Maju" before "Sinar"


class Redactor:
    def __init__(self, secret_words: list[str] | None = None):
        self.secrets = [w for w in (secret_words or []) if w]
        self._codes: dict[tuple[str, str], str] = {}     # (kind, normalised value) -> code
        self._values: dict[str, str] = {}                 # code -> original text
        self._counts: dict[str, int] = {}

    def _code(self, kind: str, value: str) -> str:
        key = (kind, value.casefold() if kind == "RAHASIA" else re.sub(r"[\s.-]", "", value))
        if key not in self._codes:
            self._counts[kind] = self._counts.get(kind, 0) + 1
            code = f"[{kind}_{self._counts[kind]}]"
            self._codes[key] = code
            self._values[code] = value
        return self._codes[key]

    def redact(self, text: str) -> str:
        for word in self.secrets:
            text = re.sub(rf"(?<!\w){re.escape(word)}(?!\w)", lambda m: self._code("RAHASIA", m.group(0)), text,
                          flags=re.IGNORECASE)
        for kind, pattern in PATTERNS:
            text = pattern.sub(lambda m, k=kind: self._code(k, m.group(0)), text)
        return text

    def restore(self, value):
        """Codes back to the real values, in every string of a (nested) summary."""
        if isinstance(value, str):
            return TOKEN.sub(lambda m: self._values.get(f"[{m.group(1)}_{m.group(2)}]", m.group(0)), value)
        if isinstance(value, list):
            return [self.restore(v) for v in value]
        if isinstance(value, dict):
            return {k: self.restore(v) for k, v in value.items()}
        return value

    @property
    def counts(self) -> dict[str, int]:
        return dict(self._counts)
