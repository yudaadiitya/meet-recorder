//! Tauri v2 shell for MeetRecorder — thin IPC layer over `meetrec-core` (pure Rust, zero Python).
//! Keeps a lightweight tray process alive when the main window is closed (destroying the WebView to save RAM).

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::Instant;

use meetrec_core::assist::{ask, draft_followup, AskResult, DraftResult};
use meetrec_core::audio::capture::{
    begin_session, finish_session, platform_capabilities, AudioCaptureBackend, CaptureCapabilities,
    DualStreamRecorder,
};
use meetrec_core::config_files::{
    read_secrets_text, read_vocabulary_text, write_secrets_text, write_vocabulary_text,
};
use meetrec_core::detector::{detect_running_meetings, DetectedMeetingApp};
use meetrec_core::doctor::{check_system_health, SystemHealth};
use meetrec_core::export::{build_export, to_html, to_markdown};
use meetrec_core::history::{
    action_items, chapters, fmt_ts, meeting_row, ActionItemRow, IndexedChapter, MeetingRow,
};
use meetrec_core::llm::{probe_openai_compat, EngineConfig};
use meetrec_core::mcp::mcp_client_snippet;
use meetrec_core::models::{download_model_with_progress, models_status, ModelStatus};
use meetrec_core::paths::default_state_dir;
use meetrec_core::pipeline::{import_wav, process_session};
use meetrec_core::redact::load_secret_words;
use meetrec_core::routines::{
    delete_routine as remove_routine, load_routines, match_routines, run_routines_for_meeting,
    upsert_routine, RoutineRule, RoutineRunReport,
};
use meetrec_core::schedule::{load_upcoming_schedule, CalendarEvent};
use meetrec_core::search::{search_meetings, SearchHit};
use meetrec_core::session::{
    load_meta, load_summary, save_summary, scan_meetings, Anchor, Annotations, SummaryDoc,
    TranscriptDoc,
};
use meetrec_core::settings::{find_tool, load_settings, save_settings, Settings};
use meetrec_core::summarize::summarize_session_with_template;
use meetrec_core::templates::{
    delete_template as remove_template, get_template, list_templates as core_list_templates,
    upsert_template, SummaryTemplate,
};
use meetrec_core::voices::{load_forgotten, suggest_speakers, VoiceSuggestion};
use serde::Serialize;
use tauri::menu::{Menu, MenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIcon, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter, Manager, State, WebviewUrl, WebviewWindowBuilder, Wry};
use tauri_plugin_global_shortcut::{GlobalShortcutExt, ShortcutState};

#[derive(Default)]
pub struct ActiveRecording {
    session_dir: Option<PathBuf>,
    session_id: Option<String>,
    started_at: Option<Instant>,
    recorder: Option<DualStreamRecorder>,
}

pub struct TrayControls {
    toggle_item: MenuItem<Wry>,
    tray: TrayIcon<Wry>,
}

#[derive(Debug, Clone, Serialize)]
pub struct RecordingChangedPayload {
    pub recording: bool,
    pub session_id: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct ModelDownloadProgressPayload {
    pub model_id: String,
    pub downloaded: u64,
    pub total: u64,
    pub percent: u8,
}

static TOGGLE_IN_FLIGHT: AtomicBool = AtomicBool::new(false);

#[derive(Debug, Serialize)]
pub struct RecordingStatusPayload {
    pub recording: bool,
    pub session_id: Option<String>,
    pub elapsed_secs: u64,
    pub mic_level: f32,
    pub system_level: f32,
    pub system_audio_active: bool,
    pub system_audio_note: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct MeetingAudioFiles {
    pub mic_path: Option<String>,
    pub system_path: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct DisplayLine {
    pub id: usize,
    pub at: String,
    pub start: f64,
    pub end: f64,
    pub label: String,
    pub speaker: String,
    pub text: String,
    pub off_record: bool,
}

#[derive(Debug, Serialize)]
pub struct MeetingDetailPayload {
    pub row: MeetingRow,
    pub attendees: Vec<String>,
    pub summary: Option<SummaryDoc>,
    pub chapters: Vec<IndexedChapter>,
    pub lines: Vec<DisplayLine>,
    pub labels: Vec<String>,
    pub voice_suggestions: Vec<VoiceSuggestion>,
}

#[derive(Debug, Serialize)]
pub struct ProbePayload {
    pub state: String,
    pub detail: String,
}

fn state_dir() -> PathBuf {
    default_state_dir()
}

fn find_meeting(
    meeting_id: &str,
    include_private: bool,
) -> Result<(PathBuf, Settings, Vec<meetrec_core::session::Meeting>, meetrec_core::session::Meeting), String> {
    let dir = state_dir();
    let settings = load_settings(&dir);
    let roots = settings.session_roots(&dir);
    let all = scan_meetings(&roots, None, include_private, None);
    let found = all
        .iter()
        .find(|m| m.meta.id == meeting_id)
        .cloned()
        .ok_or_else(|| format!("Meeting {meeting_id} not found"))?;
    Ok((dir, settings, all, found))
}

fn find_session_dir(roots: &[PathBuf], meeting_id: &str) -> Result<PathBuf, String> {
    for root in roots {
        let direct = root.join(meeting_id);
        if direct.is_dir() && direct.join("meta.json").is_file() {
            return Ok(direct);
        }
        let Ok(entries) = std::fs::read_dir(root) else {
            continue;
        };
        for entry in entries.flatten() {
            let dir = entry.path();
            if dir.is_dir() {
                if let Ok(meta) = load_meta(&dir) {
                    if meta.id == meeting_id {
                        return Ok(dir);
                    }
                }
            }
        }
    }
    Err(format!("Session {meeting_id} not found"))
}

fn sync_tray_recording_ui(app: &AppHandle, recording: bool) {
    if let Some(controls) = app.try_state::<TrayControls>() {
        let label = if recording {
            "Stop Recording"
        } else {
            "Start Recording"
        };
        let tooltip = if recording {
            "MeetRecorder — Recording in progress"
        } else {
            "MeetRecorder — Local-first meeting assistant"
        };
        let _ = controls.toggle_item.set_text(label);
        let _ = controls.tray.set_tooltip(Some(tooltip));
    }
}

fn start_recording_inner(
    app: &AppHandle,
    title: Option<String>,
    visibility: Option<String>,
) -> Result<String, String> {
    let state = app.state::<Mutex<ActiveRecording>>();
    let mut active = state
        .lock()
        .map_err(|_| "Recorder state lock poisoned".to_string())?;
    if active.recorder.as_ref().is_some_and(|r| r.is_recording()) {
        return Err("Recording is already in progress".to_string());
    }

    let dir = state_dir();
    let settings = load_settings(&dir);
    let sessions_root = settings.active_sessions_root(&dir);
    let vis = visibility
        .as_deref()
        .map(str::trim)
        .filter(|v| *v == "tim" || *v == "privat")
        .unwrap_or("tim");
    let clean_title = title
        .map(|t| t.trim().to_string())
        .filter(|t| !t.is_empty());

    let (session_dir, meta) =
        begin_session(&sessions_root, "manual", vis, clean_title).map_err(|e| e.to_string())?;

    let mut recorder = DualStreamRecorder::new();
    if let Err(e) = recorder.start(&session_dir) {
        let _ = std::fs::remove_dir_all(&session_dir);
        return Err(e.to_string());
    }

    let id = meta.id;
    active.session_dir = Some(session_dir);
    active.session_id = Some(id.clone());
    active.started_at = Some(Instant::now());
    active.recorder = Some(recorder);
    drop(active);

    sync_tray_recording_ui(app, true);
    let _ = app.emit(
        "recording-changed",
        RecordingChangedPayload {
            recording: true,
            session_id: Some(id.clone()),
        },
    );
    Ok(id)
}

fn stop_recording_inner(app: &AppHandle) -> Result<String, String> {
    let state = app.state::<Mutex<ActiveRecording>>();
    let mut active = state
        .lock()
        .map_err(|_| "Recorder state lock poisoned".to_string())?;
    let mut recorder = active
        .recorder
        .take()
        .ok_or_else(|| "No recording in progress".to_string())?;
    let session_dir = active
        .session_dir
        .take()
        .ok_or_else(|| "No active session directory".to_string())?;
    let session_id = active.session_id.take().unwrap_or_default();
    active.started_at = None;
    drop(active);

    let stop_res = recorder.stop();
    let finish_res = finish_session(&session_dir);
    sync_tray_recording_ui(app, false);
    stop_res.map_err(|e| e.to_string())?;
    let meta = finish_res.map_err(|e| e.to_string())?;
    let resolved_id = if session_id.is_empty() {
        meta.id
    } else {
        session_id
    };
    let _ = app.emit(
        "recording-changed",
        RecordingChangedPayload {
            recording: false,
            session_id: Some(resolved_id.clone()),
        },
    );
    Ok(resolved_id)
}

fn toggle_recording_inner(app: &AppHandle) -> Result<String, String> {
    if TOGGLE_IN_FLIGHT
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return Err("Recording toggle already in progress".to_string());
    }
    struct ResetGuard;
    impl Drop for ResetGuard {
        fn drop(&mut self) {
            TOGGLE_IN_FLIGHT.store(false, Ordering::SeqCst);
        }
    }
    let _guard = ResetGuard;

    let is_recording = app
        .state::<Mutex<ActiveRecording>>()
        .lock()
        .map(|active| active.recorder.as_ref().is_some_and(|r| r.is_recording()))
        .unwrap_or(false);
    if is_recording {
        stop_recording_inner(app)
    } else {
        start_recording_inner(app, None, None)
    }
}

#[tauri::command]
fn start_recording(
    app: AppHandle,
    title: Option<String>,
    visibility: Option<String>,
) -> Result<String, String> {
    start_recording_inner(&app, title, visibility)
}

#[tauri::command]
fn stop_recording(app: AppHandle) -> Result<String, String> {
    stop_recording_inner(&app)
}

#[tauri::command]
async fn detect_running_meetings_cmd() -> Result<Vec<DetectedMeetingApp>, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let settings = load_settings(&state_dir());
        detect_running_meetings(&settings.detect_apps)
    })
    .await
    .map_err(|e| e.to_string())
}

#[tauri::command]
fn recording_status(state: State<'_, Mutex<ActiveRecording>>) -> RecordingStatusPayload {
    let empty = RecordingStatusPayload {
        recording: false,
        session_id: None,
        elapsed_secs: 0,
        mic_level: 0.0,
        system_level: 0.0,
        system_audio_active: false,
        system_audio_note: None,
    };
    let Ok(active) = state.lock() else {
        return empty;
    };
    let Some(recorder) = active.recorder.as_ref().filter(|r| r.is_recording()) else {
        return empty;
    };
    let status = recorder.status();
    RecordingStatusPayload {
        recording: true,
        session_id: active.session_id.clone(),
        elapsed_secs: active.started_at.map(|t| t.elapsed().as_secs()).unwrap_or(0),
        mic_level: status.mic_level,
        system_level: status.system_level,
        system_audio_active: status.system_audio_active,
        system_audio_note: status.system_audio_note,
    }
}

#[tauri::command]
fn get_meeting_audio_files(app: AppHandle, meeting_id: String) -> Result<MeetingAudioFiles, String> {
    let dir = state_dir();
    let settings = load_settings(&dir);
    let roots = settings.session_roots(&dir);
    let session_dir = find_session_dir(&roots, &meeting_id)?;

    let _ = app.asset_protocol_scope().allow_directory(&session_dir, true);

    let pick = |candidates: [&str; 2]| -> Option<String> {
        candidates
            .into_iter()
            .map(|name| session_dir.join(name))
            .find(|p| p.is_file())
            .map(|p| p.to_string_lossy().into_owned())
    };

    Ok(MeetingAudioFiles {
        mic_path: pick(["mic.wav", "mic.m4a"]),
        system_path: pick(["system.wav", "system.m4a"]),
    })
}

#[tauri::command]
async fn summarize_meeting(
    meeting_id: String,
    template_id: Option<String>,
) -> Result<SummaryDoc, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let (dir, settings, _, mut m) = find_meeting(&meeting_id, true)?;
        let explicit_tpl = template_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());

        let routines = load_routines(&dir);
        let matched = match_routines(&routines, &m);

        let template_instructions = if let Some(ref tid) = explicit_tpl {
            let tpl = get_template(&dir, tid)
                .ok_or_else(|| format!("Unknown summary template: {tid}"))?;
            Some(tpl.instructions)
        } else if let Some(tid) = matched.iter().find_map(|r| {
            r.template_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
        }) {
            get_template(&dir, tid).map(|t| t.instructions)
        } else {
            None
        };

        let engine = EngineConfig::from_settings(&settings, None, None);
        let doc = summarize_session_with_template(
            &m.dir,
            &engine,
            settings.effective_user_name(),
            settings.redact,
            load_secret_words(&dir),
            &settings.summary_language,
            template_instructions.as_deref(),
        )
        .map_err(|e| e.to_string())?;

        if doc.is_ok() {
            m.summary = Some(doc.clone());
            let _ = run_routines_for_meeting(&dir, &m);
        }
        Ok(doc)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
fn list_templates() -> Vec<SummaryTemplate> {
    core_list_templates(&state_dir())
}

#[tauri::command]
fn save_template(template: SummaryTemplate) -> Result<SummaryTemplate, String> {
    upsert_template(&state_dir(), template).map_err(|e| e.to_string())
}

#[tauri::command]
fn delete_template(id: String) -> Result<(), String> {
    remove_template(&state_dir(), &id)
        .map(|_| ())
        .map_err(|e| e.to_string())
}

#[tauri::command]
fn list_routines() -> Vec<RoutineRule> {
    load_routines(&state_dir())
}

#[tauri::command]
fn save_routine(rule: RoutineRule) -> Result<RoutineRule, String> {
    upsert_routine(&state_dir(), rule).map_err(|e| e.to_string())
}

#[tauri::command]
fn delete_routine(id: String) -> Result<(), String> {
    remove_routine(&state_dir(), &id)
        .map(|_| ())
        .map_err(|e| e.to_string())
}

#[tauri::command]
async fn run_routines_cmd(meeting_id: String) -> Result<RoutineRunReport, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let (dir, _, _, m) = find_meeting(&meeting_id, true)?;
        run_routines_for_meeting(&dir, &m).map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn transcribe_meeting(meeting_id: String) -> Result<TranscriptDoc, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let dir = state_dir();
        let settings = load_settings(&dir);
        let roots = settings.session_roots(&dir);
        let session_dir = find_session_dir(&roots, &meeting_id)?;
        process_session(&session_dir, &dir, &settings).map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn import_wav_cmd(
    wav_path: String,
    title: Option<String>,
    visibility: Option<String>,
) -> Result<String, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let trimmed_path = wav_path.trim();
        if trimmed_path.is_empty() {
            return Err("WAV file path is required".to_string());
        }
        let dir = state_dir();
        let settings = load_settings(&dir);
        let sessions_root = settings.active_sessions_root(&dir);
        let vis = visibility
            .as_deref()
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .unwrap_or("tim");
        let clean_title = title
            .as_deref()
            .map(str::trim)
            .filter(|t| !t.is_empty());
        let session_dir = import_wav(Path::new(trimmed_path), &sessions_root, vis, clean_title)
            .map_err(|e| e.to_string())?;
        let meta = load_meta(&session_dir).map_err(|e| e.to_string())?;
        Ok(meta.id)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn download_model_cmd(app: AppHandle, model_id: String) -> Result<ModelStatus, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let dir = state_dir();
        let settings = load_settings(&dir);
        let models_dir = settings.resolved_models_dir(&dir);
        download_model_with_progress(&models_dir, &model_id, |downloaded, total| {
            let percent = if total == 0 {
                0
            } else {
                ((downloaded as f64 / total as f64) * 100.0)
                    .round()
                    .clamp(0.0, 100.0) as u8
            };
            let _ = app.emit(
                "model-download-progress",
                ModelDownloadProgressPayload {
                    model_id: model_id.clone(),
                    downloaded,
                    total,
                    percent,
                },
            );
        })
        .map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
fn list_meetings(days: Option<i64>, query: Option<String>, include_private: Option<bool>) -> Vec<MeetingRow> {
    let dir = state_dir();
    let settings = load_settings(&dir);
    let roots = settings.session_roots(&dir);
    let q = query.unwrap_or_default().trim().to_lowercase();
    scan_meetings(&roots, days, include_private.unwrap_or(false), None)
        .iter()
        .map(meeting_row)
        .filter(|r| q.is_empty() || r.title.to_lowercase().contains(&q))
        .collect()
}

#[tauri::command]
fn get_meeting_detail(meeting_id: String, include_private: Option<bool>) -> Result<MeetingDetailPayload, String> {
    let (dir, settings, all, m) = find_meeting(&meeting_id, include_private.unwrap_or(true))?;
    let tx = m.load_transcript().map_err(|e| e.to_string())?;
    let ann = m.load_annotations();
    let applied = ann.apply(&tx.segments);
    let mut label_set = HashSet::new();
    let mut labels = Vec::new();
    let mut lines = Vec::with_capacity(applied.len());
    for (idx, (seg, orig)) in applied.into_iter().zip(tx.segments.iter()).enumerate() {
        if label_set.insert(orig.speaker.clone()) {
            labels.push(orig.speaker.clone());
        }
        lines.push(DisplayLine {
            id: idx,
            at: fmt_ts(seg.start),
            start: seg.start,
            end: seg.end,
            label: orig.speaker.clone(),
            speaker: seg.speaker,
            text: seg.text,
            off_record: ann.is_off_record(orig),
        });
    }
    let voice_suggestions = if settings.voice_suggest.unwrap_or(false) {
        suggest_speakers(&m.dir, &all, &load_forgotten(&dir))
    } else {
        Vec::new()
    };
    Ok(MeetingDetailPayload {
        row: meeting_row(&m),
        attendees: tx.attendees,
        chapters: chapters(&m),
        summary: m.summary,
        lines,
        labels,
        voice_suggestions,
    })
}

#[tauri::command]
fn search_library(query: String, days: Option<i64>, include_private: Option<bool>) -> Result<Vec<SearchHit>, String> {
    let dir = state_dir();
    let settings = load_settings(&dir);
    let roots = settings.session_roots(&dir);
    let inc = include_private.unwrap_or(false);
    let meetings = scan_meetings(&roots, days, inc, None);
    search_meetings(&meetings, &query, 40, Some(&dir), inc).map_err(|e| e.to_string())
}

#[tauri::command]
fn list_attention(days: Option<i64>, include_done: Option<bool>, include_private: Option<bool>) -> Vec<ActionItemRow> {
    let dir = state_dir();
    let settings = load_settings(&dir);
    let roots = settings.session_roots(&dir);
    let meetings = scan_meetings(&roots, days.or(Some(30)), include_private.unwrap_or(false), None);
    action_items(&meetings, None, include_done.unwrap_or(false), None)
}

#[tauri::command]
async fn ask_ai(
    question: String,
    days: Option<i64>,
    include_private: Option<bool>,
) -> Result<AskResult, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let dir = state_dir();
        let settings = load_settings(&dir);
        let roots = settings.session_roots(&dir);
        let inc = include_private.unwrap_or(false);
        let meetings = scan_meetings(&roots, days.or(Some(60)), inc, None);
        let engine = EngineConfig::from_settings(&settings, None, None);
        ask(
            &meetings,
            &question,
            &engine,
            settings.effective_user_name(),
            Some(&dir),
            inc,
            settings.redact,
            load_secret_words(&dir),
            &settings.summary_language,
        )
    })
    .await
    .map_err(|e| e.to_string())
}

#[tauri::command]
async fn draft_followup_cmd(
    meeting_id: String,
    item_id: String,
    previous: Option<String>,
) -> Result<DraftResult, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let (dir, settings, _, m) = find_meeting(&meeting_id, true)?;
        let engine = EngineConfig::from_settings(&settings, None, None);
        Ok(draft_followup(
            &m.dir,
            &item_id,
            &engine,
            settings.effective_user_name(),
            previous.as_deref(),
            settings.redact,
            load_secret_words(&dir),
            &settings.summary_language,
        ))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
fn toggle_action_done(meeting_id: String, item_id: String, done: bool) -> Result<(), String> {
    let (_, _, _, m) = find_meeting(&meeting_id, true)?;
    let mut summary = load_summary(&m.dir).ok_or_else(|| "Summary missing".to_string())?;
    for item in &mut summary.action_items {
        if item.id == item_id {
            item.done = done;
        }
    }
    save_summary(&m.dir, &summary).map_err(|e| e.to_string())
}

#[tauri::command]
fn rename_speaker(meeting_id: String, label: String, name: String) -> Result<(), String> {
    let (_, _, _, m) = find_meeting(&meeting_id, true)?;
    let mut ann = Annotations::load(&m.dir);
    let trimmed = name.trim();
    if trimmed.is_empty() {
        ann.speakers.remove(&label);
    } else {
        ann.speakers.insert(label, trimmed.to_string());
    }
    ann.save(&m.dir).map_err(|e| e.to_string())
}

#[tauri::command]
fn toggle_off_record(
    meeting_id: String,
    start: f64,
    end: f64,
    text: String,
    off_record: bool,
) -> Result<(), String> {
    let (_, _, _, m) = find_meeting(&meeting_id, true)?;
    let mut ann = Annotations::load(&m.dir);
    ann.off_record
        .retain(|a| (a.start - start).abs() > 0.25 || (a.end - end).abs() > 0.25);
    if off_record {
        ann.off_record.push(Anchor { start, end, text });
    }
    ann.save(&m.dir).map_err(|e| e.to_string())
}

#[tauri::command]
fn export_meeting_text(meeting_id: String, format: String, chapter: Option<usize>) -> Result<String, String> {
    let (_, _, _, m) = find_meeting(&meeting_id, true)?;
    let doc = build_export(&m, true, chapter).map_err(|e| e.to_string())?;
    match format.as_str() {
        "html" => Ok(to_html(&doc)),
        _ => Ok(to_markdown(&doc)),
    }
}

#[tauri::command]
fn get_settings() -> Settings {
    load_settings(&state_dir())
}

#[tauri::command]
fn update_settings(settings: Settings) -> Result<Settings, String> {
    let dir = state_dir();
    save_settings(&dir, &settings).map_err(|e| e.to_string())?;
    Ok(load_settings(&dir))
}

#[tauri::command]
async fn probe_engine() -> Result<ProbePayload, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let settings = load_settings(&state_dir());
        if settings.summary_engine == "openai_compat" {
            let key = std::env::var("OPENAI_API_KEY").ok();
            let (state, detail) =
                probe_openai_compat(&settings.openai_base_url, &settings.openai_model, key.as_deref());
            ProbePayload { state, detail }
        } else {
            ProbePayload {
                state: "ok".into(),
                detail: format!("Active engine: {}", settings.summary_engine),
            }
        }
    })
    .await
    .map_err(|e| e.to_string())
}

#[tauri::command]
fn get_models_status() -> Vec<ModelStatus> {
    let dir = state_dir();
    let settings = load_settings(&dir);
    models_status(&settings.resolved_models_dir(&dir))
}

#[tauri::command]
fn get_platform_info() -> CaptureCapabilities {
    platform_capabilities()
}

#[tauri::command]
fn get_system_health() -> SystemHealth {
    let dir = state_dir();
    let settings = load_settings(&dir);
    check_system_health(&dir, &settings)
}

#[tauri::command]
fn get_secrets_text() -> String {
    read_secrets_text(&state_dir())
}

#[tauri::command]
fn save_secrets_text(content: String) -> Result<(), String> {
    write_secrets_text(&state_dir(), &content).map_err(|e| e.to_string())
}

#[tauri::command]
fn get_vocabulary_text() -> String {
    read_vocabulary_text(&state_dir())
}

#[tauri::command]
fn save_vocabulary_text(content: String) -> Result<(), String> {
    write_vocabulary_text(&state_dir(), &content).map_err(|e| e.to_string())
}

#[tauri::command]
fn get_mcp_config() -> serde_json::Value {
    let resolved = find_tool("meetrec").unwrap_or_else(|| PathBuf::from("meetrec"));
    mcp_client_snippet(&resolved)
}

#[tauri::command]
fn list_upcoming_schedule(days: Option<i64>) -> Vec<CalendarEvent> {
    let settings = load_settings(&state_dir());
    load_upcoming_schedule(settings.calendar_ics_path.as_deref(), days.unwrap_or(7))
}

fn open_or_focus_main(app: &AppHandle) {
    if let Some(win) = app.get_webview_window("main") {
        let _ = win.show();
        let _ = win.set_focus();
        return;
    }
    let _ = WebviewWindowBuilder::new(app, "main", WebviewUrl::App("index.html".into()))
        .title("MeetRecorder")
        .inner_size(1180.0, 760.0)
        .min_inner_size(780.0, 540.0)
        .build();
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .manage(Mutex::new(ActiveRecording::default()))
        .invoke_handler(tauri::generate_handler![
            start_recording,
            stop_recording,
            recording_status,
            detect_running_meetings_cmd,
            summarize_meeting,
            transcribe_meeting,
            import_wav_cmd,
            download_model_cmd,
            list_meetings,
            get_meeting_detail,
            search_library,
            list_attention,
            ask_ai,
            draft_followup_cmd,
            toggle_action_done,
            rename_speaker,
            toggle_off_record,
            export_meeting_text,
            get_settings,
            update_settings,
            probe_engine,
            get_models_status,
            get_platform_info,
            get_system_health,
            get_meeting_audio_files,
            list_templates,
            save_template,
            delete_template,
            list_routines,
            save_routine,
            delete_routine,
            run_routines_cmd,
            get_secrets_text,
            save_secrets_text,
            get_vocabulary_text,
            save_vocabulary_text,
            get_mcp_config,
            list_upcoming_schedule,
        ])
        .setup(|app| {
            let toggle_record =
                MenuItem::with_id(app, "toggle_record", "Start Recording", true, None::<&str>)?;
            let show = MenuItem::with_id(app, "open", "Open MeetRecorder", true, None::<&str>)?;
            let quit = MenuItem::with_id(app, "quit", "Quit", true, None::<&str>)?;
            let menu = Menu::with_items(app, &[&toggle_record, &show, &quit])?;
            let tray = TrayIconBuilder::new()
                .menu(&menu)
                .tooltip("MeetRecorder — Local-first meeting assistant")
                .on_menu_event(|app, event| match event.id.as_ref() {
                    "toggle_record" => {
                        let app_handle = app.clone();
                        tauri::async_runtime::spawn_blocking(move || {
                            if let Err(err) = toggle_recording_inner(&app_handle) {
                                eprintln!("Tray recording toggle failed: {err}");
                            }
                        });
                    }
                    "open" => open_or_focus_main(app),
                    "quit" => {
                        if let Some(state) = app.try_state::<Mutex<ActiveRecording>>() {
                            if let Ok(mut active) = state.lock() {
                                if let Some(mut rec) = active.recorder.take() {
                                    let _ = rec.stop();
                                }
                                if let Some(dir) = active.session_dir.take() {
                                    let _ = finish_session(&dir);
                                }
                            }
                        }
                        app.exit(0);
                    }
                    _ => {}
                })
                .on_tray_icon_event(|tray, event| {
                    if let TrayIconEvent::Click {
                        button: MouseButton::Left,
                        button_state: MouseButtonState::Up,
                        ..
                    } = event
                    {
                        open_or_focus_main(tray.app_handle());
                    }
                })
                .build(app)?;
            app.manage(TrayControls {
                toggle_item: toggle_record,
                tray,
            });

            if let Err(err) = app
                .handle()
                .plugin(tauri_plugin_global_shortcut::Builder::new().build())
            {
                eprintln!("Global shortcut plugin unavailable: {err}");
            } else if let Err(err) = app.global_shortcut().on_shortcut(
                "CommandOrControl+Shift+R",
                |app, _shortcut, event| {
                    if event.state == ShortcutState::Pressed {
                        let app_handle = app.clone();
                        tauri::async_runtime::spawn_blocking(move || {
                            if let Err(err) = toggle_recording_inner(&app_handle) {
                                eprintln!("Global shortcut recording toggle failed: {err}");
                            }
                        });
                    }
                },
            ) {
                eprintln!("Failed to register global shortcut CommandOrControl+Shift+R: {err}");
            }

            Ok(())
        })
        // Destroy WebView on close while keeping the lightweight Rust tray process alive (~20 MB RAM).
        .build(tauri::generate_context!())
        .expect("error building MeetRecorder Tauri app")
        .run(|_app_handle, event| {
            if let tauri::RunEvent::ExitRequested { api, .. } = event {
                api.prevent_exit();
            }
        });
}

/// Expose command handler registration helper (wired into Builder in `run()`).
pub fn invoke_handler_list() -> &'static [&'static str] {
    &[
        "start_recording",
        "stop_recording",
        "recording_status",
        "detect_running_meetings_cmd",
        "summarize_meeting",
        "transcribe_meeting",
        "import_wav_cmd",
        "download_model_cmd",
        "list_meetings",
        "get_meeting_detail",
        "search_library",
        "list_attention",
        "ask_ai",
        "draft_followup_cmd",
        "toggle_action_done",
        "rename_speaker",
        "toggle_off_record",
        "export_meeting_text",
        "get_settings",
        "update_settings",
        "probe_engine",
        "get_models_status",
        "get_platform_info",
        "get_system_health",
        "get_meeting_audio_files",
        "list_templates",
        "save_template",
        "delete_template",
        "list_routines",
        "save_routine",
        "delete_routine",
        "run_routines_cmd",
        "get_secrets_text",
        "save_secrets_text",
        "get_vocabulary_text",
        "save_vocabulary_text",
        "get_mcp_config",
        "list_upcoming_schedule",
    ]
}
