#!/usr/bin/env bash
# Build MeetRecorder.app without Xcode and sign it with a stable identity (keeps TCC grants across rebuilds).
set -euo pipefail
cd "$(dirname "$0")/.."
IDENTITY="${SIGN_IDENTITY:-MeetRecorder Dev}"
# A kit must not carry the builder's folder names (swift embeds source paths); map them away.
EXTRA=()
if [ "${KIT:-0}" = "1" ]; then EXTRA=(-Xswiftc -file-prefix-map -Xswiftc "$(cd .. && pwd)=/src"); fi
swift build -c release --product MeetRecorder ${EXTRA[@]+"${EXTRA[@]}"}
APP=build/MeetRecorder.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/MeetRecorder "$APP/Contents/MacOS/MeetRecorder"
# Debug symbols carry the builder's folder names; a kit has no use for them.
if [ "${KIT:-0}" = "1" ]; then strip -S "$APP/Contents/MacOS/MeetRecorder"; fi
cp Resources/Info.plist "$APP/Contents/Info.plist"
# A kit gets a neutral bundle id (the development build keeps its own, so macOS keeps its permissions).
# EDITION=personal: the shared build (no Hermes, no routine docs).
if [ -n "${EDITION:-}" ]; then
  /usr/libexec/PlistBuddy -c "Delete :MeetRecorderEdition" "$APP/Contents/Info.plist" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :MeetRecorderEdition string $EDITION" "$APP/Contents/Info.plist"
fi
if [ -n "${BUNDLE_ID:-}" ]; then /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Contents/Info.plist"; fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# UI translations: Indonesian source, English from Resources/Localization/en.json.
python3 scripts/make-strings.py "$APP/Contents/Resources"
# The worker travels inside the app; its virtualenv is created in ~/Library/Application Support/MeetRecorder/venv.
rsync -a --delete --exclude .venv --exclude __pycache__ --exclude .pytest_cache --exclude .ruff_cache --exclude tests --exclude launchd \
  ../worker/ "$APP/Contents/Resources/worker/"
# A kit for other people starts from a generic vocabulary, not the author's team terms.
if [ "${KIT:-0}" = "1" ]; then
  cp ../worker/vocabulary.example.txt "$APP/Contents/Resources/worker/vocabulary.txt"
fi
# Zero-friction distribution: bundle uv, whisper-cli, whisper-server, ffmpeg, ffprobe + relocated dylibs inside the app.
if [ "${BUNDLE_TOOLS:-0}" = "1" ]; then
  python3 scripts/bundle-helpers.py "$APP" --sign "$IDENTITY"
fi
SIGN_OPTS=()
if [[ "$IDENTITY" == "Developer ID Application:"* ]]; then SIGN_OPTS=(--options runtime --timestamp); fi
codesign --force --sign "$IDENTITY" ${SIGN_OPTS[@]+"${SIGN_OPTS[@]}"} "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
echo "Built $APP (signed with: $IDENTITY)"
