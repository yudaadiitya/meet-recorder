# Contributing to MeetRecorder

Contributions are welcome!

## Development Setup
- macOS 15+ with Swift 6 (Command Line Tools or Xcode)
- `uv`, `ffmpeg`, and `whisper-cpp` (for local worker development / bundling)

## Running Checks Before Opening a PR
```bash
uv run --project worker pytest
swift test --package-path recorder
./recorder/scripts/check-strings.sh
```

## Guidelines
- Keep UI strings localized (`recorder/Resources/Localization/en.json`) so `check-strings.sh` reports 0 missing keys.
- Preserve all privacy invariants (`off_record` exclusion, `privat` visibility isolation, local-only voiceprints, redaction).
- Never commit personal transcripts, API keys, calendar IDs, or machine-specific paths.
