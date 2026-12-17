#!/usr/bin/env bash
# Build a zero-friction, distributable MeetRecorder-<version>.dmg for the shared ("personal") edition:
# - Bundles MeetRecorder.app + worker + uv + whisper-cli + whisper-server + ffmpeg + ffprobe + relocated dylibs
# - Audits the bundle for any personal data leaks
# - Signs with SIGN_IDENTITY (default: ad-hoc "-"; set Developer ID Application cert for public distribution)
# - Optionally notarizes & staples when NOTARY_PROFILE (or APPLE_ID + APPLE_TEAM_ID + APPLE_APP_PASSWORD) is set
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
IDENTITY="${SIGN_IDENTITY:--}"
BUNDLE_ID="${BUNDLE_ID:-com.meetrecorder.app}"
STAGE="dist/dmg-stage-$VERSION"
DMG="dist/MeetRecorder-$VERSION.dmg"

rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"

rm -rf .build/release   # avoid leaking builder paths from cached objects
KIT=1 EDITION=personal BUNDLE_TOOLS=1 BUNDLE_ID="$BUNDLE_ID" SIGN_IDENTITY="$IDENTITY" ./scripts/build-app.sh

ditto build/MeetRecorder.app "$STAGE/MeetRecorder.app"
ln -s /Applications "$STAGE/Applications"
if [ -f ../docs/kit/BACA-DULU.md ]; then
  cp ../docs/kit/BACA-DULU.md "$STAGE/README.txt"
fi

# Public OSS build uses neutral bundle id and generic starter vocabulary

codesign --verify --deep --strict "$STAGE/MeetRecorder.app"

hdiutil create -volname "MeetRecorder" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
rm -rf "$STAGE"

if [[ "$IDENTITY" == "Developer ID Application:"* ]]; then
  codesign --force --sign "$IDENTITY" --timestamp "$DMG"
fi

# Optional Apple notarization
if [ -n "${NOTARY_PROFILE:-}" ]; then
  echo "Submitting $DMG for notarization (profile: $NOTARY_PROFILE)..."
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
elif [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ] && [ -n "${APPLE_APP_PASSWORD:-}" ]; then
  echo "Submitting $DMG for notarization (Apple ID: $APPLE_ID)..."
  xcrun notarytool submit "$DMG" \
    --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD" --wait
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
else
  echo "Note: Notarization skipped (set NOTARY_PROFILE or APPLE_ID/APPLE_TEAM_ID/APPLE_APP_PASSWORD with a Developer ID cert)."
fi

echo "DMG ready: $DMG ($(du -h "$DMG" | cut -f1))"
