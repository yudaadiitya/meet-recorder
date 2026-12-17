#!/usr/bin/env bash
# Every string the UI can show must have an English translation: compile with -emit-localized-strings and compare
# the keys with Resources/Localization/en.json. Exits 1 and lists what is missing.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="$(mktemp -d)"
swift build -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$OUT" >/dev/null
python3 - "$OUT" <<'PY'
import glob, json, sys
keys = {}
for f in glob.glob(sys.argv[1] + "/*.stringsdata"):
    d = json.load(open(f))
    for e in d.get("tables", {}).get("Localizable", []):
        if e["key"].strip():
            keys.setdefault(e["key"], d["source"].split("/Sources/")[-1] + ":" + str(e["location"]["startingLine"]))
en = json.load(open("Resources/Localization/en.json", encoding="utf-8"))
missing = sorted(k for k in keys if k not in en)
unused = sorted(k for k in en if k not in keys)
for k in missing:
    print(f"MISSING  {keys[k]}  {k!r}")
print(f"{len(keys)} strings, {len(missing)} without English, {len(unused)} unused in en.json")
sys.exit(1 if missing else 0)
PY
