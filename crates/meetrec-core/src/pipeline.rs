//! Pure-Rust session processing pipeline:
//! - WAV header repair, 16 kHz mono resampling, acoustic echo gating
//! - Local Whisper transcription (`stt::transcribe_wav`) with glossary & alias corrections
//! - Chronological segment merging, `transcript.json` / `transcript.md` / `worker.json` output
//! - Incremental FTS5 `search.sqlite` sync
//! - WAV import (`import_wav`) and audio retention cleanup (`retention_cleanup`)

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use chrono::{DateTime, Duration, Local, Utc};
use serde::{Deserialize, Serialize};

use crate::audio::echo_gate::apply_echo_gate;
use crate::audio::wav::{read_wav_mono, repair_wav_header, resample_linear, write_wav_mono_i16};
use crate::history::fmt_ts;
use crate::models::catalog;
use crate::search::{SearchIndex, INDEX_FILENAME};
use crate::session::{load_meta, scan_meetings, Segment, SessionMeta, TranscriptDoc};
use crate::settings::Settings;
use crate::stt::{
    build_prompt, default_prompt_for, load_corrections, load_vocabulary, transcribe_wav,
    CorrectionRule,
};

pub const WORKER_FILENAME: &str = "worker.json";
const TARGET_SAMPLE_RATE: u32 = 16_000;
const ECHO_GATE_MARGIN_DB: f32 = 8.0;
const RETENTION_AUDIO_FILES: [&str; 4] = ["mic.wav", "system.wav", "mic.m4a", "system.m4a"];

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WorkerStatus {
    pub stage: String,
    pub updated_at: String,
    pub error: Option<String>,
}

pub fn write_worker_status(session_dir: &Path, stage: &str, error: Option<String>) -> Result<()> {
    let status = WorkerStatus {
        stage: stage.to_string(),
        updated_at: Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
        error,
    };
    let path = session_dir.join(WORKER_FILENAME);
    let tmp = session_dir.join("worker.json.tmp");
    fs::write(&tmp, serde_json::to_string_pretty(&status)?)?;
    fs::rename(&tmp, &path)?;
    Ok(())
}

pub fn read_worker_status(session_dir: &Path) -> Option<WorkerStatus> {
    let raw = fs::read_to_string(session_dir.join(WORKER_FILENAME)).ok()?;
    serde_json::from_str(&raw).ok()
}

struct TempDirGuard {
    path: PathBuf,
}

impl TempDirGuard {
    fn new(prefix: &str) -> Result<Self> {
        let path = std::env::temp_dir().join(format!("{prefix}-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&path)?;
        Ok(Self { path })
    }
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

/// Locate an installed Whisper GGML model in `settings.resolved_models_dir(state_dir)`.
pub fn resolve_whisper_model(state_dir: &Path, settings: &Settings) -> Result<PathBuf> {
    let models_dir = settings.resolved_models_dir(state_dir);
    for spec in catalog() {
        if spec.group == "whisper" {
            let candidate = models_dir.join(&spec.rel_path);
            if candidate.is_file() {
                return Ok(candidate);
            }
        }
    }
    if let Ok(entries) = fs::read_dir(&models_dir) {
        let mut fallback: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| {
                p.is_file()
                    && p.extension().and_then(|s| s.to_str()) == Some("bin")
                    && p.file_name()
                        .and_then(|s| s.to_str())
                        .is_some_and(|n| n.starts_with("ggml-") && !n.contains("silero"))
            })
            .collect();
        fallback.sort();
        if let Some(first) = fallback.into_iter().next() {
            return Ok(first);
        }
    }
    bail!(
        "No Whisper model found in {}. Download one with `meetrec models --download whisper-compact`.",
        models_dir.display()
    )
}

/// Merge and chronologically sort segments from mic and system tracks.
pub fn merge_segments(tracks: Vec<Vec<Segment>>) -> Vec<Segment> {
    let mut all: Vec<Segment> = tracks
        .into_iter()
        .flatten()
        .filter(|s| !s.text.trim().is_empty())
        .collect();
    all.sort_by(|a, b| {
        a.start
            .total_cmp(&b.start)
            .then_with(|| a.end.total_cmp(&b.end))
            .then_with(|| a.speaker.cmp(&b.speaker))
    });
    for (idx, seg) in all.iter_mut().enumerate() {
        seg.id = Some(idx);
    }
    all
}

/// Coalesce consecutive segments by the same speaker separated by at most `max_gap` seconds.
fn coalesce_segments(segments: &[Segment], max_gap: f64) -> Vec<Segment> {
    let mut blocks: Vec<Segment> = Vec::new();
    for seg in segments {
        if let Some(last) = blocks.last_mut() {
            if last.speaker == seg.speaker && (seg.start - last.end) <= max_gap {
                last.end = last.end.max(seg.end);
                last.text = format!("{} {}", last.text.trim_end(), seg.text.trim_start());
                continue;
            }
        }
        blocks.push(seg.clone());
    }
    blocks
}

/// Render `transcript.md` for a session and its segments.
pub fn render_transcript_markdown(meta: &SessionMeta, segments: &[Segment]) -> String {
    let heading = meta
        .title
        .as_deref()
        .filter(|t| !t.trim().is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| format!("Transcript {}", meta.id));
    let mut lines = vec![
        format!("# {heading}"),
        String::new(),
        format!("- Session: {}", meta.id),
        format!("- Started: {}", meta.started_at.to_rfc3339()),
        format!(
            "- Ended: {}",
            meta.ended_at
                .map(|t| t.to_rfc3339())
                .unwrap_or_else(|| "-".to_string())
        ),
        format!("- App: {}", meta.app),
        format!(
            "- Visibility: {}",
            meta.visibility.as_deref().unwrap_or("-")
        ),
        String::new(),
    ];
    for block in coalesce_segments(segments, 2.0) {
        lines.push(format!(
            "**[{}] {}:** {}",
            fmt_ts(block.start),
            block.speaker,
            block.text
        ));
        lines.push(String::new());
    }
    lines.join("\n")
}

/// Process a recorded session directory: repair WAV headers, resample to 16 kHz mono,
/// apply echo gate when both tracks exist, transcribe via Whisper, write `transcript.json`,
/// `transcript.md`, `worker.json`, and incrementally sync `search.sqlite`.
pub fn process_session(
    session_dir: &Path,
    state_dir: &Path,
    settings: &Settings,
) -> Result<TranscriptDoc> {
    let model_path = match resolve_whisper_model(state_dir, settings) {
        Ok(p) => p,
        Err(e) => {
            let _ = write_worker_status(session_dir, "failed", Some(e.to_string()));
            return Err(e);
        }
    };
    process_session_with_transcriber(session_dir, state_dir, settings, |wav, lang, prompt, speaker, rules| {
        transcribe_wav(wav, &model_path, lang, prompt, speaker, rules)
    })
}

/// Core pipeline implementation parameterized by the STT transcriber for deterministic testing.
pub fn process_session_with_transcriber<F>(
    session_dir: &Path,
    state_dir: &Path,
    settings: &Settings,
    mut transcribe_fn: F,
) -> Result<TranscriptDoc>
where
    F: FnMut(&Path, &str, &str, &str, &[CorrectionRule]) -> Result<Vec<Segment>>,
{
    write_worker_status(session_dir, "processing", None)?;
    match process_session_inner(session_dir, state_dir, settings, &mut transcribe_fn) {
        Ok(doc) => {
            write_worker_status(session_dir, "transcribed", None)?;
            Ok(doc)
        }
        Err(e) => {
            let _ = write_worker_status(session_dir, "failed", Some(e.to_string()));
            Err(e)
        }
    }
}

fn process_session_inner<F>(
    session_dir: &Path,
    state_dir: &Path,
    settings: &Settings,
    transcribe_fn: &mut F,
) -> Result<TranscriptDoc>
where
    F: FnMut(&Path, &str, &str, &str, &[CorrectionRule]) -> Result<Vec<Segment>>,
{
    let meta = load_meta(session_dir)
        .with_context(|| format!("Failed to load meta.json from {}", session_dir.display()))?;
    let mic_path = session_dir.join("mic.wav");
    let sys_path = session_dir.join("system.wav");
    if !mic_path.is_file() && !sys_path.is_file() {
        bail!(
            "No mic.wav or system.wav found in {}",
            session_dir.display()
        );
    }

    let sys_16k = if sys_path.is_file() {
        repair_wav_header(&sys_path)?;
        let (samples, rate) = read_wav_mono(&sys_path)?;
        Some(resample_linear(&samples, rate, TARGET_SAMPLE_RATE))
    } else {
        None
    };

    let mic_16k = if mic_path.is_file() {
        repair_wav_header(&mic_path)?;
        let (samples, rate) = read_wav_mono(&mic_path)?;
        let resampled = resample_linear(&samples, rate, TARGET_SAMPLE_RATE);
        if let Some(ref sys) = sys_16k {
            let (gated, _muted_frac) =
                apply_echo_gate(&resampled, sys, TARGET_SAMPLE_RATE, ECHO_GATE_MARGIN_DB);
            Some(gated)
        } else {
            Some(resampled)
        }
    } else {
        None
    };

    let vocab_path = state_dir.join("vocabulary.txt");
    let terms = load_vocabulary(&vocab_path);
    let corrections = load_corrections(&vocab_path);
    let lang = settings.effective_stt_language();
    let prompt = build_prompt(default_prompt_for(lang), &terms, 600);

    let work = TempDirGuard::new("meetrec-stt")?;
    let mut tracks = Vec::new();

    if let Some(ref sys_samples) = sys_16k {
        if sys_samples.iter().any(|&s| s.abs() > 1e-6) {
            let tmp_sys = work.path.join("system_16k.wav");
            write_wav_mono_i16(&tmp_sys, sys_samples, TARGET_SAMPLE_RATE)?;
            tracks.push(transcribe_fn(
                &tmp_sys,
                lang,
                &prompt,
                "Speaker 1",
                &corrections,
            )?);
        }
    }

    if let Some(ref mic_samples) = mic_16k {
        if mic_samples.iter().any(|&s| s.abs() > 1e-6) {
            let tmp_mic = work.path.join("mic_16k.wav");
            write_wav_mono_i16(&tmp_mic, mic_samples, TARGET_SAMPLE_RATE)?;
            tracks.push(transcribe_fn(
                &tmp_mic,
                lang,
                &prompt,
                settings.effective_user_name(),
                &corrections,
            )?);
        }
    }

    let segments = merge_segments(tracks);
    let doc = TranscriptDoc {
        schema: "meetrec.transcript.v1".to_string(),
        session_id: meta.id.clone(),
        title: meta.title.clone(),
        attendees: Vec::new(),
        segments,
    };

    let json_path = session_dir.join("transcript.json");
    let json_tmp = session_dir.join("transcript.json.tmp");
    fs::write(&json_tmp, serde_json::to_string_pretty(&doc)?)?;
    fs::rename(&json_tmp, &json_path)?;

    let md_path = session_dir.join("transcript.md");
    let md_tmp = session_dir.join("transcript.md.tmp");
    fs::write(&md_tmp, render_transcript_markdown(&meta, &doc.segments))?;
    fs::rename(&md_tmp, &md_path)?;

    // Incrementally sync search.sqlite
    let mut roots = settings.session_roots(state_dir);
    if let Some(parent) = session_dir.parent() {
        let parent_buf = parent.to_path_buf();
        if !roots.contains(&parent_buf) {
            roots.push(parent_buf);
        }
    }
    let meetings = scan_meetings(&roots, None, true, None);
    let mut idx = SearchIndex::open(&state_dir.join(INDEX_FILENAME))?;
    idx.sync(&meetings, true)?;

    Ok(doc)
}

/// Import an existing WAV file into a new `recorded` session folder (`system.wav` + `meta.json`).
pub fn import_wav(
    src_wav: &Path,
    sessions_root: &Path,
    visibility: &str,
    title: Option<&str>,
) -> Result<PathBuf> {
    if !src_wav.is_file() {
        bail!("WAV file not found: {}", src_wav.display());
    }
    let vis = match visibility.trim() {
        "tim" | "privat" => visibility.trim(),
        other => bail!("Invalid visibility {other:?} (expected 'tim' or 'privat')"),
    };
    let (samples, sample_rate) = read_wav_mono(src_wav)?;
    if samples.is_empty() || sample_rate == 0 {
        bail!("WAV file contains no audio samples: {}", src_wav.display());
    }

    let duration_ms = ((samples.len() as f64 / sample_rate as f64) * 1000.0).round() as i64;
    let ended_at: DateTime<Utc> = fs::metadata(src_wav)
        .and_then(|m| m.modified())
        .map(DateTime::<Utc>::from)
        .unwrap_or_else(|_| Utc::now());
    let started_at = ended_at - Duration::milliseconds(duration_ms.max(0));

    fs::create_dir_all(sessions_root)?;
    let stamp = started_at
        .with_timezone(&Local)
        .format("%Y-%m-%dT%H-%M-%S")
        .to_string();
    let mut id = format!("{stamp}_import");
    let mut session_dir = sessions_root.join(&id);
    let mut suffix = 2u32;
    while session_dir.exists() {
        id = format!("{stamp}_import{suffix}");
        session_dir = sessions_root.join(&id);
        suffix += 1;
    }
    fs::create_dir_all(&session_dir)?;

    let res = (|| -> Result<()> {
        write_wav_mono_i16(&session_dir.join("system.wav"), &samples, sample_rate)?;
        let resolved_title = title
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .or_else(|| {
                src_wav
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
            });
        let meta = SessionMeta {
            schema: 1,
            id,
            app: "import".to_string(),
            visibility: Some(vis.to_string()),
            status: "recorded".to_string(),
            started_at,
            ended_at: Some(ended_at),
            title: resolved_title,
        };
        let tmp = session_dir.join("meta.json.tmp");
        fs::write(&tmp, serde_json::to_string_pretty(&meta)?)?;
        fs::rename(&tmp, session_dir.join("meta.json"))?;
        Ok(())
    })();

    if let Err(e) = res {
        let _ = fs::remove_dir_all(&session_dir);
        return Err(e);
    }

    Ok(session_dir)
}

/// Delete expired audio files (`mic.wav`, `system.wav`, `mic.m4a`, `system.m4a`) only from
/// sessions that already have `transcript.json` and are older than `retention_days`,
/// keeping transcripts, summaries, and annotations intact.
pub fn retention_cleanup(
    roots: &[PathBuf],
    retention_days: u32,
    now: Option<DateTime<Utc>>,
) -> Result<Vec<PathBuf>> {
    let now_utc = now.unwrap_or_else(Utc::now);
    let cutoff = now_utc - Duration::days(i64::from(retention_days));
    let mut deleted = Vec::new();

    for root in roots {
        let Ok(entries) = fs::read_dir(root) else {
            continue;
        };
        for entry in entries.flatten() {
            let dir = entry.path();
            if !dir.is_dir() || !dir.join("transcript.json").is_file() {
                continue;
            }
            let Ok(meta) = load_meta(&dir) else {
                continue;
            };
            let ref_time = meta.ended_at.unwrap_or(meta.started_at);
            if ref_time >= cutoff {
                continue;
            }
            for filename in RETENTION_AUDIO_FILES {
                let audio_path = dir.join(filename);
                if audio_path.is_file() {
                    fs::remove_file(&audio_path)?;
                    deleted.push(audio_path);
                }
            }
        }
    }

    deleted.sort();
    Ok(deleted)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::audio::capture::{begin_session, finish_session};
    use crate::search::search_meetings;
    use crate::stt::apply_corrections;
    use tempfile::tempdir;

    #[test]
    fn import_wav_creates_recorded_session_with_system_wav_and_meta() {
        let tmp = tempdir().unwrap();
        let src_wav = tmp.path().join("client_call.wav");
        let samples: Vec<f32> = (0..24_000).map(|i| (i as f32 * 0.02).sin() * 0.4).collect();
        write_wav_mono_i16(&src_wav, &samples, 48_000).unwrap();

        let sessions_root = tmp.path().join("sessions");
        let session_dir =
            import_wav(&src_wav, &sessions_root, "privat", Some("Client Sync")).unwrap();

        assert!(session_dir.join("system.wav").is_file());
        assert!(session_dir.join("meta.json").is_file());
        let meta = load_meta(&session_dir).unwrap();
        assert_eq!(meta.app, "import");
        assert_eq!(meta.status, "recorded");
        assert_eq!(meta.visibility.as_deref(), Some("privat"));
        assert_eq!(meta.title.as_deref(), Some("Client Sync"));
        assert!(meta.ended_at.is_some());

        let (imported_samples, rate) = read_wav_mono(&session_dir.join("system.wav")).unwrap();
        assert_eq!(rate, 48_000);
        assert_eq!(imported_samples.len(), 24_000);
    }

    #[test]
    fn retention_cleanup_deletes_only_expired_transcribed_audio() {
        let tmp = tempdir().unwrap();
        let root = tmp.path().join("sessions");
        fs::create_dir_all(&root).unwrap();
        let now = Utc::now();

        let make_dir = |name: &str, age_days: i64, has_transcript: bool| -> PathBuf {
            let dir = root.join(name);
            fs::create_dir_all(&dir).unwrap();
            let meta = SessionMeta {
                schema: 1,
                id: name.into(),
                app: "manual".into(),
                visibility: Some("tim".into()),
                status: "recorded".into(),
                started_at: now - Duration::days(age_days) - Duration::minutes(30),
                ended_at: Some(now - Duration::days(age_days)),
                title: Some(name.into()),
            };
            fs::write(dir.join("meta.json"), serde_json::to_string(&meta).unwrap()).unwrap();
            fs::write(dir.join("mic.wav"), b"dummy-mic").unwrap();
            fs::write(dir.join("system.wav"), b"dummy-sys").unwrap();
            fs::write(dir.join("mic.m4a"), b"dummy-m4a").unwrap();
            fs::write(dir.join("summary.json"), r#"{"status":"ok"}"#).unwrap();
            fs::write(dir.join("annotations.json"), r#"{"schema":1}"#).unwrap();
            if has_transcript {
                fs::write(dir.join("transcript.json"), r#"{"segments":[]}"#).unwrap();
            }
            dir
        };

        let expired_transcribed = make_dir("old_done", 45, true);
        let expired_untranscribed = make_dir("old_pending", 45, false);
        let fresh_transcribed = make_dir("recent_done", 5, true);

        let deleted = retention_cleanup(&[root], 30, Some(now)).unwrap();
        assert_eq!(deleted.len(), 3);
        assert!(!expired_transcribed.join("mic.wav").exists());
        assert!(!expired_transcribed.join("system.wav").exists());
        assert!(!expired_transcribed.join("mic.m4a").exists());
        assert!(expired_transcribed.join("transcript.json").is_file());
        assert!(expired_transcribed.join("summary.json").is_file());
        assert!(expired_transcribed.join("annotations.json").is_file());

        // Untranscribed old session and fresh transcribed session must keep their audio
        assert!(expired_untranscribed.join("mic.wav").is_file());
        assert!(fresh_transcribed.join("mic.wav").is_file());
    }

    #[test]
    fn merge_segments_and_render_transcript_orders_and_coalesces() {
        let meta = SessionMeta {
            schema: 1,
            id: "2026-12-17_manual".into(),
            app: "manual".into(),
            visibility: Some("tim".into()),
            status: "recorded".into(),
            started_at: Utc::now(),
            ended_at: Some(Utc::now()),
            title: Some("Architecture Review".into()),
        };
        let mic = vec![
            Segment {
                id: None,
                start: 12.0,
                end: 15.0,
                text: "Let's ship it.".into(),
                speaker: "You".into(),
            },
            Segment {
                id: None,
                start: 1.0,
                end: 3.0,
                text: "Hello".into(),
                speaker: "You".into(),
            },
            Segment {
                id: None,
                start: 4.0,
                end: 6.0,
                text: "everyone!".into(),
                speaker: "You".into(),
            },
        ];
        let sys = vec![Segment {
            id: None,
            start: 7.5,
            end: 10.0,
            text: "Sounds good.".into(),
            speaker: "Speaker 1".into(),
        }];

        let merged = merge_segments(vec![mic, sys]);
        assert_eq!(merged.len(), 4);
        assert_eq!(merged[0].text, "Hello");
        assert_eq!(merged[1].text, "everyone!");
        assert_eq!(merged[2].text, "Sounds good.");
        assert_eq!(merged[3].text, "Let's ship it.");
        assert_eq!(merged[0].id, Some(0));
        assert_eq!(merged[3].id, Some(3));

        let md = render_transcript_markdown(&meta, &merged);
        assert!(md.contains("# Architecture Review"));
        assert!(md.contains("**[00:00:01] You:** Hello everyone!"));
        assert!(md.contains("**[00:00:07] Speaker 1:** Sounds good."));
    }

    #[test]
    fn process_session_pipeline_writes_transcript_worker_status_and_syncs_search() {
        let tmp = tempdir().unwrap();
        let state_dir = tmp.path().join("state");
        let sessions_root = state_dir.join("sessions");
        let settings = Settings {
            user_name: Some("Yuda".into()),
            stt_language: Some("en".into()),
            ..Default::default()
        };

        fs::create_dir_all(&state_dir).unwrap();
        fs::write(state_dir.join("vocabulary.txt"), "MeetRecorder <= meet recorder\n").unwrap();

        let (session_dir, _) =
            begin_session(&sessions_root, "manual", "tim", Some("Rust Pipeline Sync".into()))
                .unwrap();
        // Write 48 kHz WAVs: first 0.5s is quiet bleed on mic, next 0.5s is strong user speech.
        let sys_tone: Vec<f32> = (0..48_000).map(|i| (i as f32 * 0.01).sin() * 0.4).collect();
        let mic_tone: Vec<f32> = (0..48_000)
            .map(|i| {
                let amp = if i < 24_000 { 0.04 } else { 0.9 };
                (i as f32 * 0.03).sin() * amp
            })
            .collect();
        write_wav_mono_i16(&session_dir.join("system.wav"), &sys_tone, 48_000).unwrap();
        write_wav_mono_i16(&session_dir.join("mic.wav"), &mic_tone, 48_000).unwrap();
        finish_session(&session_dir).unwrap();

        let doc = process_session_with_transcriber(
            &session_dir,
            &state_dir,
            &settings,
            |wav, lang, prompt, speaker, rules| {
                let (samples, rate) = read_wav_mono(wav)?;
                assert_eq!(rate, 16_000);
                assert!(!samples.is_empty());
                assert_eq!(lang, "en");
                assert!(prompt.contains("MeetRecorder"));
                let raw = if speaker == "Yuda" {
                    "We built meet recorder in Rust"
                } else {
                    "Looks super fast"
                };
                Ok(vec![Segment {
                    id: Some(0),
                    start: if speaker == "Yuda" { 2.0 } else { 5.0 },
                    end: if speaker == "Yuda" { 4.0 } else { 6.5 },
                    text: apply_corrections(raw, rules),
                    speaker: speaker.to_string(),
                }])
            },
        )
        .unwrap();

        assert_eq!(doc.schema, "meetrec.transcript.v1");
        assert_eq!(doc.segments.len(), 2);
        assert_eq!(doc.segments[0].speaker, "Yuda");
        assert_eq!(doc.segments[0].text, "We built MeetRecorder in Rust");
        assert_eq!(doc.segments[1].speaker, "Speaker 1");

        assert!(session_dir.join("transcript.json").is_file());
        assert!(session_dir.join("transcript.md").is_file());
        let worker = read_worker_status(&session_dir).unwrap();
        assert_eq!(worker.stage, "transcribed");
        assert_eq!(worker.error, None);

        // Verify search.sqlite was incrementally synced
        let meetings = scan_meetings(&[sessions_root], None, true, None);
        let hits = search_meetings(&meetings, "MeetRecorder", 10, Some(&state_dir), true).unwrap();
        assert!(!hits.is_empty());

        // Verify failed worker status on error
        let bad_dir = tmp.path().join("bad_session");
        fs::create_dir_all(&bad_dir).unwrap();
        let err = process_session_with_transcriber(&bad_dir, &state_dir, &settings, |_, _, _, _, _| {
            Ok(vec![])
        })
        .unwrap_err();
        assert!(!err.to_string().is_empty());
        let failed_worker = read_worker_status(&bad_dir).unwrap();
        assert_eq!(failed_worker.stage, "failed");
        assert!(failed_worker.error.is_some());
    }
}
