//! Local Speech-to-Text (Whisper) with glossary prompt building, alias corrections (`Term <= alias1, alias2`),
//! and dual backend support:
//! - `embedded-whisper` Cargo feature: runs `whisper-rs` directly in-process (zero subprocesses)
//! - default: runs bundled/system `whisper-cli` cleanly on 16 kHz mono WAV

use std::fs;
use std::path::Path;
#[cfg(not(feature = "embedded-whisper"))]
use std::process::Command;

use anyhow::{bail, Result};
use regex::Regex;
use serde_json::Value;

use crate::audio::echo_gate::{collapse_repeats, is_noise_text};
use crate::session::Segment;
#[cfg(not(feature = "embedded-whisper"))]
use crate::settings::find_tool;

#[derive(Debug, Clone)]
pub struct CorrectionRule {
    pub pattern: Regex,
    pub term: String,
}

fn vocabulary_lines(path: &Path) -> Vec<String> {
    let Ok(text) = fs::read_to_string(path) else {
        return Vec::new();
    };
    text.lines()
        .map(|l| l.split('#').next().unwrap_or("").trim().to_string())
        .filter(|l| !l.is_empty())
        .collect()
}

pub fn load_vocabulary(path: &Path) -> Vec<String> {
    vocabulary_lines(path)
        .into_iter()
        .map(|l| l.split("<=").next().unwrap_or("").trim().to_string())
        .filter(|l| !l.is_empty())
        .collect()
}

pub fn load_corrections(path: &Path) -> Vec<CorrectionRule> {
    let mut rules = Vec::new();
    for line in vocabulary_lines(path) {
        let Some((term_raw, aliases_raw)) = line.split_once("<=") else {
            continue;
        };
        let term = term_raw.trim().to_string();
        if term.is_empty() {
            continue;
        }
        for alias in aliases_raw.split(',').map(str::trim).filter(|a| !a.is_empty()) {
            let escaped = alias
                .split_whitespace()
                .map(regex::escape)
                .collect::<Vec<_>>()
                .join(r"[\s,.;:!?]+");
            let pat = format!(r"(?i)\b{escaped}\b");
            if let Ok(re) = Regex::new(&pat) {
                rules.push(CorrectionRule {
                    pattern: re,
                    term: term.clone(),
                });
            }
        }
    }
    rules
}

pub fn apply_corrections(text: &str, rules: &[CorrectionRule]) -> String {
    let mut out = text.to_string();
    for rule in rules {
        out = rule.pattern.replace_all(&out, rule.term.as_str()).into_owned();
    }
    out
}

pub fn default_prompt_for(language: &str) -> &'static str {
    match language {
        "id" => "Halo semua, kita mulai rapat kerja hari ini.",
        "en" => "Hello everyone, let's get started with today's meeting.",
        _ => "",
    }
}

pub fn build_prompt(base: &str, terms: &[String], max_chars: usize) -> String {
    if terms.is_empty() {
        return base.to_string();
    }
    if base.is_empty() {
        let mut out = String::new();
        for (i, t) in terms.iter().enumerate() {
            let sep = if i == 0 { "" } else { ", " };
            if out.len() + sep.len() + t.len() > max_chars {
                break;
            }
            out.push_str(sep);
            out.push_str(t);
        }
        return out;
    }
    let mut out = format!("{base} Topics:");
    for (i, t) in terms.iter().enumerate() {
        let sep = if i == 0 { " " } else { ", " };
        if out.len() + sep.len() + t.len() + 1 > max_chars {
            break;
        }
        out.push_str(sep);
        out.push_str(t);
    }
    out.push('.');
    out
}

/// Transcribe a 16 kHz mono WAV file using embedded `whisper-rs` (when enabled) or `whisper-cli`.
pub fn transcribe_wav(
    wav_path: &Path,
    model_path: &Path,
    language: &str,
    prompt: &str,
    speaker: &str,
    corrections: &[CorrectionRule],
) -> Result<Vec<Segment>> {
    if !model_path.is_file() {
        bail!("Whisper model not found at {}", model_path.display());
    }

    #[cfg(feature = "embedded-whisper")]
    {
        return transcribe_embedded(wav_path, model_path, language, prompt, speaker, corrections);
    }

    #[cfg(not(feature = "embedded-whisper"))]
    {
        transcribe_via_cli(wav_path, model_path, language, prompt, speaker, corrections)
    }
}

#[cfg(feature = "embedded-whisper")]
fn transcribe_embedded(
    wav_path: &Path,
    model_path: &Path,
    language: &str,
    prompt: &str,
    speaker: &str,
    corrections: &[CorrectionRule],
) -> Result<Vec<Segment>> {
    use whisper_rs::{FullParams, SamplingStrategy, WhisperContext, WhisperContextParameters};

    let (samples, rate) = crate::audio::wav::read_wav_mono(wav_path)?;
    let pcm16k = crate::audio::wav::resample_linear(&samples, rate, 16_000);
    let ctx = WhisperContext::new_with_params(
        &model_path.to_string_lossy(),
        WhisperContextParameters::default(),
    )
    .map_err(|e| anyhow::anyhow!("whisper-rs init failed: {e:?}"))?;
    let mut state = ctx
        .create_state()
        .map_err(|e| anyhow::anyhow!("whisper-rs state failed: {e:?}"))?;
    let mut params = FullParams::new(SamplingStrategy::Greedy { best_of: 1 });
    if language != "auto" && !language.is_empty() {
        params.set_language(Some(language));
    }
    if !prompt.is_empty() {
        params.set_initial_prompt(prompt);
    }
    params.set_print_progress(false);
    params.set_print_realtime(false);
    params.set_print_timestamps(false);
    state
        .full(params, &pcm16k)
        .map_err(|e| anyhow::anyhow!("whisper-rs transcription failed: {e:?}"))?;
    let count = state
        .full_n_segments()
        .map_err(|e| anyhow::anyhow!("whisper-rs segment count failed: {e:?}"))?;
    let mut out = Vec::new();
    for i in 0..count {
        let raw = state
            .full_get_segment_text(i)
            .map_err(|e| anyhow::anyhow!("whisper-rs text failed: {e:?}"))?;
        let cleaned = apply_corrections(&collapse_repeats(raw.trim(), 6, 3), corrections);
        if is_noise_text(&cleaned) {
            continue;
        }
        let start = state.full_get_segment_t0(i).unwrap_or(0) as f64 / 100.0;
        let end = state.full_get_segment_t1(i).unwrap_or(0) as f64 / 100.0;
        out.push(Segment {
            id: Some(out.len()),
            start,
            end,
            text: cleaned,
            speaker: speaker.to_string(),
        });
    }
    Ok(out)
}

#[cfg(not(feature = "embedded-whisper"))]
fn transcribe_via_cli(
    wav_path: &Path,
    model_path: &Path,
    language: &str,
    prompt: &str,
    speaker: &str,
    corrections: &[CorrectionRule],
) -> Result<Vec<Segment>> {
    let Some(bin) = find_tool("whisper-cli") else {
        bail!("whisper-cli not found (build with `--features embedded-whisper` or install whisper-cpp)");
    };
    let out_base = std::env::temp_dir().join(format!("meetrec-stt-{}", uuid::Uuid::new_v4()));
    let mut cmd = Command::new(bin);
    cmd.args([
        "-m",
        &model_path.to_string_lossy(),
        "-f",
        &wav_path.to_string_lossy(),
        "-l",
        language,
        "-oj",
        "-of",
        &out_base.to_string_lossy(),
        "-np",
    ]);
    if !prompt.is_empty() {
        cmd.args(["--carry-initial-prompt", "--prompt", prompt]);
    }
    let output = cmd.output()?;
    let json_path = Path::new(&format!("{}.json", out_base.display())).to_path_buf();
    if !output.status.success() {
        let _ = fs::remove_file(&json_path);
        bail!(
            "whisper-cli failed: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    let raw = fs::read_to_string(&json_path)?;
    let _ = fs::remove_file(&json_path);
    let data: Value = serde_json::from_str(&raw)?;
    let mut out = Vec::new();
    for item in data
        .get("transcription")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let text = item.get("text").and_then(Value::as_str).unwrap_or("").trim();
        let cleaned = apply_corrections(&collapse_repeats(text, 6, 3), corrections);
        if is_noise_text(&cleaned) {
            continue;
        }
        let from_ms = item
            .pointer("/offsets/from")
            .and_then(Value::as_f64)
            .unwrap_or(0.0);
        let to_ms = item
            .pointer("/offsets/to")
            .and_then(Value::as_f64)
            .unwrap_or(from_ms);
        out.push(Segment {
            id: Some(out.len()),
            start: from_ms / 1000.0,
            end: to_ms / 1000.0,
            text: cleaned,
            speaker: speaker.to_string(),
        });
    }
    Ok(out)
}
