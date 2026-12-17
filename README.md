# MeetRecorder

**Local-first, bot-free meeting recorder and assistant for macOS.**

MeetRecorder captures your microphone and meeting app audio directly at the OS level (CoreAudio Process Tap — no meeting bots joining your calls), transcribes locally with `whisper.cpp`, separates speakers locally with `sherpa-onnx`, and generates structured summaries, chapters, decisions, and action items using your choice of AI engine — including 100% offline **Ollama / LM Studio**, **OpenAI / OpenRouter**, **Claude CLI**, **Codex CLI**, or **Anthropic API**.

## Features

- **Zero-bot dual-track capture:** Records microphone (`You`) and meeting app system audio (`Participants`) separately with built-in acoustic echo gating for laptop speakers.
- **Broad app detection:** Automatically detects calls across Chrome, Arc, Safari, Firefox, Edge, Brave, Zoom, Microsoft Teams, Slack Huddles, Webex, Discord, Lark, and custom bundle IDs.
- **Local transcription & speaker diarization:** Runs `whisper.cpp` (selectable language or automatic detection) and `sherpa-onnx` on-device, plus opt-in local voiceprint suggestions that require explicit one-click confirmation.
- **Native Apple Calendar (EventKit):** Pulls meeting titles and attendees directly from macOS Calendar — no extra calendar CLIs required.
- **Flexible AI summarization:** Choose **Ollama / LM Studio** (100% local & free), any **OpenAI-compatible endpoint** (OpenAI, OpenRouter), **Claude CLI**, **Codex CLI**, or your **Anthropic API key** (stored in macOS Keychain).
- **Chapters, Attention board & Follow-up drafts:** Automatic chronological topic chapters, cross-meeting priority triage, sensitive-data redaction, and `off the record` line exclusion.
- **Ranked search & local MCP server:** Incremental SQLite FTS5 + BM25 + typo-tolerant search across transcripts, summaries, chapters, and action items, plus a read-only local MCP server (`meetworker mcp`) and CLI (`meetworker meetings`).
- **Zero-friction `.dmg` bundle:** Ships with `uv`, `whisper-cli`, `whisper-server`, `ffmpeg`, and `ffprobe` bundled inside `MeetRecorder.app` — no Homebrew or Terminal setup needed.

## Requirements

- macOS 15 (Sequoia) or later
- Apple Silicon (M1 or later recommended)

## Installation

1. Download `MeetRecorder-<version>.dmg` from [Releases](../../releases).
2. Drag **MeetRecorder.app** into `/Applications` and launch it.
3. Open **Settings › Setup** to download the local Whisper speech model and grant Microphone, System Audio, and (optional) Apple Calendar permissions.
4. Pick your summary engine in **Settings › Connections** (e.g., Ollama at `http://localhost:11434/v1` for 100% offline summaries).

## Building from Source

```bash
# Run Swift tests
swift test --package-path recorder

# Run Python worker tests
uv run --project worker pytest

# Build a zero-friction distributable DMG (ad-hoc signed locally)
./recorder/scripts/make-dmg.sh
```

For signed & notarized public releases:

```bash
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="meetrecorder-notary" \
./recorder/scripts/make-dmg.sh
```

## Privacy

See [PRIVACY.md](PRIVACY.md) for full details on local storage, redaction, `off the record` handling, and opt-in voiceprints.

## License

[MIT](LICENSE)
