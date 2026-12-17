# Privacy & Data Handling

MeetRecorder is designed to be **local-first** and transparent about every byte that leaves your Mac.

## What stays 100% on your Mac
- **Audio recordings** (`mic.m4a`, `system.m4a`): stored locally and automatically deleted after your configured retention period (default: 30 days).
- **Speech-to-text & speaker diarization**: runs completely offline using `whisper.cpp` and `sherpa-onnx`.
- **Search index** (`search.sqlite`): stored locally in `~/Library/Application Support/MeetRecorder/`.
- **Voiceprints (opt-in)**: Speaker embeddings are biometric data. In the public edition, voice suggestions are **off by default**, stored only locally on your Mac, never uploaded to any cloud or AI provider, and can be forgotten per person or wiped completely with one click in **Settings › Connections**. Always inform meeting participants before recording or enabling voice recognition.

## What is sent to your chosen AI engine
Only when you generate a summary, ask a question, or draft a follow-up:
- Lines marked **off the record** are **never** sent to any AI engine or exposed via MCP/search.
- Meetings marked **private** are excluded from cross-meeting search, Q&A, and MCP unless you explicitly opt in.
- **Automatic redaction (on by default)** masks emails, phone numbers, URLs, long ID/account numbers, and custom secret words (`secret-words.txt`) before text leaves your Mac, then restores them locally.
- If you select **Ollama** or **LM Studio** in **Settings › Connections**, even summaries and Q&A remain **100% offline** on your own machine.

## Telemetry
MeetRecorder collects **zero** analytics, telemetry, or crash reports.
