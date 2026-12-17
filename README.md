# MeetRecorder

**Local-first, bot-free meeting recorder and AI assistant built with Pure Rust + Tauri v2 for macOS, Windows, and Linux.**

MeetRecorder captures your microphone (`mic.wav`) and system audio (`system.wav`) locally with zero meeting bots joining your calls, transcribes on-device with Whisper (`whisper.cpp` / `whisper-rs`), indexes every word in SQLite FTS5, and generates structured summaries, topic chapters, decisions, action items, and follow-up drafts using your choice of AI engine — including 100% offline **Ollama / LM Studio**, **OpenAI / OpenRouter**, **Claude CLI**, **Codex CLI**, or the **Anthropic API**.

## Architecture

- **`crates/meetrec-core`**: Pure-Rust core library (zero Python runtime) handling dual-stream audio capture (`cpal`), crash-safe streaming WAV writing, acoustic echo gating, Whisper transcription, local summarization/Q&A, PII redaction, SQLite FTS5 + BM25 search, and JSON-RPC 2.0 MCP server.
- **`crates/meetrec-cli` (`meetrec`)**: Standalone cross-platform CLI & stdio MCP server binary.
- **`desktop/` (`MeetRecorder` Tauri v2 app)**: Lightweight tray-first desktop shell (~20 MB idle RAM when window is closed) with a React + TypeScript Glass UI, live RMS audio meters, local audio playback with chapter/transcript timestamp seeking, and cross-meeting Ask AI.

## Cross-Platform Audio Capture

- **Windows:** Microphone (`cpal`) + **WASAPI Loopback** (`system.wav` from default output device).
- **Linux:** Microphone (`cpal`) + **PipeWire / PulseAudio monitor source** (`.monitor` / `Monitor of` input device).
- **macOS:** Microphone (`cpal`) + virtual loopback/aggregate device detection (BlackHole, Loopback, Soundflower, Aggregate) with a clean CoreAudio Process Tap status hook.
- **Graceful Fallback:** If system loopback is unavailable on any host, recording continues seamlessly in mic-only mode with clear status feedback.

## Features

- **Dual-stream capture & live RMS meters:** Separate `mic.wav` and `system.wav` tracks with crash-safe WAV header flushing, built-in acoustic echo gating, and live UI level monitoring.
- **Integrated audio playback & seeking:** Play recorded `system.wav` / `mic.wav` tracks directly in Meeting Detail and click any chapter or transcript timestamp to seek and play from that exact second.
- **Zero-Python CLI & MCP server:** Browse, search, transcribe, summarize, import, and export meetings from `meetrec`, or expose read-only meeting memory to AI coding tools over stdio (`meetrec mcp`).
- **Flexible AI engines:** Works out of the box with local **Ollama** (`http://localhost:11434/v1`), **LM Studio**, any OpenAI-compatible API, **Anthropic API**, **Claude CLI**, or **Codex CLI**.
- **Ranked search & triage:** Incremental SQLite FTS5 + BM25 prefix and typo-tolerant search across transcripts, summaries, chapters, and action items.

## Configuring the AI Engine (Ollama / OpenAI-Compatible)

MeetRecorder defaults to `openai_compat` pointing at local Ollama (`http://localhost:11434/v1`, model `llama3.1`):

```bash
# 1. Start Ollama locally and pull a model
ollama pull llama3.1

# 2. Configure and verify via CLI (or in Desktop Settings)
meetrec settings \
  --summary-engine openai_compat \
  --openai-base-url http://localhost:11434/v1 \
  --openai-model llama3.1 \
  --check
```

For cloud OpenAI-compatible endpoints (OpenAI, OpenRouter, etc.), export `OPENAI_API_KEY` in your environment and set `--openai-base-url` / `--openai-model`. For Anthropic API, set `--summary-engine api` and `ANTHROPIC_API_KEY`.

## Standalone CLI (`meetrec`) & MCP Server Setup

Build or install the `meetrec` CLI from source:

```bash
cargo build --release -p meetrec-cli
# Binary at: target/release/meetrec (or target\release\meetrec.exe on Windows)
```

Common CLI commands:

```bash
meetrec models --download whisper-compact   # Download local Whisper model
meetrec import call.wav --title "Sync"      # Import an existing WAV file
meetrec transcribe <session_dir>            # Transcribe locally with Whisper
meetrec summarize <session_dir>             # Generate summary, chapters & action items
meetrec meetings list                       # List recent meetings
meetrec meetings search "roadmap"           # FTS5 + BM25 ranked search
meetrec ask "What did we decide on Q3?"     # Cross-meeting Q&A
meetrec export latest --format md --out notes.md
meetrec retention                           # Clean expired audio (keeps transcripts)
```

### MCP Server (`meetrec mcp`)

`meetrec mcp` exposes read-only tools (`list_meetings`, `get_meeting`, `get_transcript`, `get_chapters`, `search_meetings`, `list_action_items`) over stdio JSON-RPC 2.0. Private meetings (`visibility = "privat"`) and `off_record` lines are excluded by default unless `--include-private` is explicitly passed.

Add to **Claude Code / Cursor / OpenCode** MCP configuration:

```json
{
  "mcpServers": {
    "meetrecorder": {
      "command": "/path/to/meetrec",
      "args": ["mcp"]
    }
  }
}
```

## Building & Verifying from Source

### Prerequisites

- **Rust** (stable toolchain via `rustup`)
- **Node.js 22+** and **pnpm 9+**
- **Linux only:** `libwebkit2gtk-4.1-dev libappindicator3-dev librsvg2-dev patchelf libasound2-dev`

### Commands

```bash
# Run all Rust workspace tests
cargo test --workspace

# Lint with zero warnings
cargo clippy --workspace -- -D warnings

# Install & build the desktop frontend
pnpm --dir desktop install --frozen-lockfile
pnpm --dir desktop build

# Run the Tauri v2 desktop app in dev mode or build an OS installer
pnpm --dir desktop tauri dev
pnpm --dir desktop tauri build
```

## Privacy Guarantees

- **100% local audio & indexing:** Audio (`mic.wav`, `system.wav`), transcripts, summaries, and `search.sqlite` stay on your machine under your OS app data directory (`MEETREC_STATE_DIR` override supported).
- **Private session isolation (`privat`):** Sessions marked `privat` are excluded from search, Ask AI, and MCP queries unless explicitly requested.
- **Off-the-record segments:** Any transcript segment toggled `off_record` is excluded from AI summaries, Ask AI context, exports, and FTS5 indexing.
- **Automatic PII redaction:** When `redact` is enabled (default `true`), emails, URLs, phone numbers, tax/ID numbers, and custom `secret-words.txt` entries are masked into tokens before leaving the machine and restored locally.
- **Audio retention cleanup:** `meetrec retention` deletes expired WAV/M4A files older than `retention_days` only after `transcript.json` exists, keeping transcripts and summaries intact.

See [PRIVACY.md](PRIVACY.md) for full details.

## License

[MIT](LICENSE)
