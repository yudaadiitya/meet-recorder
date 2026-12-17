#!/usr/bin/env python3
"""Resources/Localization/<lang>.json (Indonesian source string → translation) → <out>/<lang>.lproj/Localizable.strings.

Indonesian is the development language, so id.lproj is an empty table (the keys are the Indonesian text).
Usage: make-strings.py <out dir>
"""
import json
import sys
from pathlib import Path

here = Path(__file__).resolve().parent.parent / "Resources" / "Localization"
out = Path(sys.argv[1])


def esc(s: str) -> str:
    return s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r", "\\r")


for source in sorted(here.glob("*.json")):
    table = json.loads(source.read_text(encoding="utf-8"))
    folder = out / f"{source.stem}.lproj"
    folder.mkdir(parents=True, exist_ok=True)
    lines = [f'"{esc(k)}" = "{esc(v)}";' for k, v in sorted(table.items())]
    (folder / "Localizable.strings").write_text("\n".join(lines) + "\n", encoding="utf-8")
(out / "id.lproj").mkdir(parents=True, exist_ok=True)
(out / "id.lproj" / "Localizable.strings").write_text("/* Indonesian is the source language: keys are shown as written. */\n", encoding="utf-8")
