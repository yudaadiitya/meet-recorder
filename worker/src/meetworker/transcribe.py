import json
import re
import subprocess
from pathlib import Path
from typing import Callable

from meetworker.config import Config
from meetworker.segments import Segment

Runner = Callable[..., subprocess.CompletedProcess]

# Whisper's non-speech annotations, e.g. "[Musik]", "(tertawa)".
_ANNOTATION = re.compile(r"^\s*[\[(].*[\])]\s*$")
# Subtitle boilerplate Whisper invents on near-silence (trained on video captions).
_HALLUCINATION = re.compile(
    r"^\W*(terima kasih (telah|sudah|atas) (menonton|menyaksikan)|jangan lupa (like|subscribe)"
    r"|sampai jumpa (di|pada) video|subtitle(s)? (by|oleh)|thanks for watching)", re.IGNORECASE)


def is_noise(text: str) -> bool:
    return not text or bool(_ANNOTATION.match(text)) or bool(_HALLUCINATION.match(text))


def collapse_repeats(text: str, min_run: int = 6, keep: int = 3) -> str:
    """Whisper sometimes loops on one word ("hai hai hai … ×22"). Real speech repeats a word a few times
    ("enggak, enggak, enggak"), so only runs of `min_run`+ identical words are cut, down to `keep`."""
    words, out, i = text.split(), [], 0
    key = lambda w: re.sub(r"\W+", "", w).lower()  # noqa: E731
    while i < len(words):
        j = i
        while j + 1 < len(words) and key(words[j + 1]) == key(words[i]) and key(words[i]):
            j += 1
        out += words[i:j + 1] if j - i + 1 < min_run else words[i:i + keep]
        i = j + 1
    return " ".join(out)


def _vocabulary_lines(path: Path | None) -> list[str]:
    if not path or not path.exists():
        return []
    lines = (line.split("#", 1)[0].strip() for line in path.read_text(encoding="utf-8").splitlines())
    return [line for line in lines if line]


def load_vocabulary(path: Path | None) -> list[str]:
    """One term per line (product names, features, teammates). `#` starts a comment.
    `Term <= alias1, alias2` also rewrites those mis-hearings to Term after transcription."""
    return [line.split("<=", 1)[0].strip() for line in _vocabulary_lines(path)]


Correction = tuple[re.Pattern, str]


def load_corrections(path: Path | None) -> list[Correction]:
    rules = []
    for line in _vocabulary_lines(path):
        if "<=" not in line:
            continue
        term, aliases = (part.strip() for part in line.split("<=", 1))
        for alias in filter(None, (a.strip() for a in aliases.split(","))):
            # "-nya" is possessive ("budinya" = Budi's); other suffixes ("budiin") stay untouched.
            words = r"[\s,.;:!?]+".join(re.escape(w) for w in alias.split())  # "air, interview" too
            rules.append((re.compile(rf"\b{words}(?=(nya)?\b)", re.IGNORECASE), term))
    return rules


def apply_corrections(text: str, rules: list[Correction]) -> str:
    for pattern, term in rules:
        text = pattern.sub(term, text)
    return text


def build_prompt(base: str, terms: list[str], max_chars: int = 600) -> str:
    """Glossary as a natural sentence (Whisper copies the prompt's style). ~224 prompt tokens max."""
    if not terms:
        return base
    if not base:
        prompt = ""
        for i, term in enumerate(terms):
            candidate = f"{prompt}{', ' if i else ''}{term}"
            if len(candidate) > max_chars:
                break
            prompt = candidate
        return prompt
    prompt = f"{base} Hari ini kita bahas"
    for i, term in enumerate(terms):
        candidate = f"{prompt}{',' if i else ''} {term}"
        if len(candidate) + 1 > max_chars:
            break
        prompt = candidate
    return prompt + "."


def build_whisper_cmd(cfg: Config, wav: Path, out_base: Path, prompt: str, full: bool = False) -> list[str]:
    """`full` = per-token JSON for diarization. VAD is off then: whisper.cpp reports token times on the
    VAD-compressed timeline (only segment times are mapped back), which would misalign speaker turns."""
    cmd = [
        cfg.whisper_bin, "-m", str(cfg.whisper_model), "-f", str(wav),
        "-l", cfg.language, "-ojf" if full else "-oj", "-of", str(out_base), "-np",
    ]
    if cfg.vad_model and not full:
        cmd += ["--vad", "--vad-model", str(cfg.vad_model)]
    if prompt:
        # Without carry, whisper.cpp only conditions the first 30 s window on the glossary.
        cmd += ["--carry-initial-prompt", "--prompt", prompt]
    return cmd


def parse_whisper_json(data: dict, speaker: str) -> list[Segment]:
    segments = []
    for item in data.get("transcription", []):
        text = item.get("text", "").strip()
        if is_noise(text):
            continue
        offsets = item["offsets"]
        segments.append(Segment(offsets["from"] / 1000, offsets["to"] / 1000, text, speaker))
    return segments


def run_whisper(cfg: Config, wav: Path, out_base: Path, prompt: str, full: bool = False,
                run: Runner = subprocess.run) -> dict:
    run(build_whisper_cmd(cfg, wav, out_base, prompt, full=full), check=True, capture_output=True)
    return json.loads(Path(f"{out_base}.json").read_text(encoding="utf-8"))
