# Contributing to MeetRecorder

Contributions are welcome!

## Development Setup
- **Rust** stable toolchain (`rustup`, edition 2021)
- **Node.js 22+** and **pnpm 9+** (for the Tauri v2 React/TypeScript frontend in `desktop/`)
- **Linux only:** `libwebkit2gtk-4.1-dev libappindicator3-dev librsvg2-dev patchelf libasound2-dev`
- **Optional for local STT testing:** `whisper-cli` (`whisper-cpp`) or build `meetrec-core` with `--features embedded-whisper`

## Running Checks Before Opening a PR
```bash
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings
pnpm --dir desktop build
```

## Guidelines
- Keep UI strings localized in `desktop/src/i18n.ts` (`en` and `id`).
- Keep `cargo clippy --workspace --all-targets -- -D warnings` at zero warnings across macOS, Windows, and Linux.
- Preserve all privacy invariants (`off_record` exclusion, `privat` visibility isolation, local-only voiceprints, PII redaction before LLM calls).
- Never commit personal transcripts, API keys, calendar IDs, or machine-specific paths.
