//! System health diagnostics for `meetrec doctor` and the desktop Settings summary.

use std::collections::HashSet;
use std::fs;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::audio::capture::platform_capabilities;
use crate::llm::EngineConfig;
use crate::models::models_status;
use crate::settings::{find_tool, Settings};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SystemHealth {
    pub os: String,
    pub audio_backend: String,
    pub supports_system_audio: bool,
    pub whisper_backend: String,
    pub whisper_cli_path: Option<String>,
    pub installed_whisper_models: usize,
    pub ai_engine: String,
    pub ai_model: String,
    pub sessions_root: String,
    pub models_dir: String,
    pub warnings: Vec<String>,
}

/// Count installed Whisper GGML models (catalog models + `ggml-*.bin` excluding VAD).
pub fn count_installed_whisper_models(models_dir: &Path) -> usize {
    let mut paths = HashSet::new();
    for m in models_status(models_dir) {
        if m.group == "whisper" && m.installed {
            paths.insert(m.path);
        }
    }
    if let Ok(entries) = fs::read_dir(models_dir) {
        for entry in entries.flatten() {
            let p = entry.path();
            if p.is_file()
                && p.extension().and_then(|s| s.to_str()) == Some("bin")
                && p.file_name()
                    .and_then(|s| s.to_str())
                    .is_some_and(|n| n.starts_with("ggml-") && !n.contains("silero"))
            {
                paths.insert(p);
            }
        }
    }
    paths.len()
}

/// Inspect runtime environment, audio capture backend, Whisper STT readiness, AI engine, and paths.
pub fn check_system_health(state_dir: &Path, settings: &Settings) -> SystemHealth {
    let caps = platform_capabilities();
    let models_dir = settings.resolved_models_dir(state_dir);
    let sessions_root = settings.active_sessions_root(state_dir);
    let installed_whisper_models = count_installed_whisper_models(&models_dir);

    let (whisper_backend, whisper_cli_path) = if cfg!(feature = "embedded-whisper") {
        ("embedded-whisper".to_string(), None)
    } else {
        (
            "whisper-cli".to_string(),
            find_tool("whisper-cli").map(|p| p.to_string_lossy().into_owned()),
        )
    };

    let engine = EngineConfig::from_settings(settings, None, None);
    let ai_engine = engine.kind.clone();
    let ai_model = engine.model_label().to_string();

    let mut warnings = Vec::new();
    if !cfg!(feature = "embedded-whisper") && whisper_cli_path.is_none() {
        warnings.push(
            "whisper-cli not found on PATH (install whisper-cpp or build with `--features embedded-whisper`)"
                .to_string(),
        );
    }
    if installed_whisper_models == 0 {
        warnings.push(format!(
            "No Whisper model installed in {} (run `meetrec models --download whisper-compact`)",
            models_dir.display()
        ));
    }
    match ai_engine.as_str() {
        "claude" if find_tool("claude").is_none() => {
            warnings.push("`claude` CLI not found on PATH".to_string());
        }
        "codex" if find_tool("codex").is_none() => {
            warnings.push("`codex` CLI not found on PATH".to_string());
        }
        "api"
            if std::env::var("ANTHROPIC_API_KEY")
                .ok()
                .filter(|v| !v.trim().is_empty())
                .is_none() =>
        {
            warnings.push("ANTHROPIC_API_KEY environment variable is not set".to_string());
        }
        _ => {}
    }

    SystemHealth {
        os: caps.os,
        audio_backend: caps.backend_name,
        supports_system_audio: caps.supports_system_audio,
        whisper_backend,
        whisper_cli_path,
        installed_whisper_models,
        ai_engine,
        ai_model,
        sessions_root: sessions_root.to_string_lossy().into_owned(),
        models_dir: models_dir.to_string_lossy().into_owned(),
        warnings,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn check_system_health_reports_paths_models_and_engine() {
        let tmp = tempdir().unwrap();
        let state_dir = tmp.path().join("state");
        let models_dir = state_dir.join("models");
        fs::create_dir_all(&models_dir).unwrap();

        // Non-whisper files must not be counted as Whisper models.
        fs::write(models_dir.join("ggml-silero-v5.1.2.bin"), b"vad").unwrap();
        fs::write(models_dir.join("ggml-large-v3-turbo-q5_0.bin.part"), b"partial").unwrap();
        assert_eq!(count_installed_whisper_models(&models_dir), 0);

        // Create a Whisper GGML model file.
        fs::write(models_dir.join("ggml-tiny.bin"), b"ggml-model").unwrap();
        assert_eq!(count_installed_whisper_models(&models_dir), 1);

        let settings = Settings {
            summary_engine: "openai_compat".into(),
            openai_model: "qwen2.5:14b".into(),
            ..Default::default()
        };

        let health = check_system_health(&state_dir, &settings);
        assert_eq!(health.os, std::env::consts::OS);
        assert!(!health.audio_backend.is_empty());
        assert_eq!(health.installed_whisper_models, 1);
        assert_eq!(health.ai_engine, "openai_compat");
        assert_eq!(health.ai_model, "qwen2.5:14b");
        assert_eq!(
            health.sessions_root,
            state_dir.join("sessions").to_string_lossy()
        );
        assert_eq!(health.models_dir, models_dir.to_string_lossy());
        if cfg!(feature = "embedded-whisper") {
            assert_eq!(health.whisper_backend, "embedded-whisper");
            assert_eq!(health.whisper_cli_path, None);
        } else {
            assert_eq!(health.whisper_backend, "whisper-cli");
        }
    }

    #[test]
    fn check_system_health_uses_available_external_sessions_dir_and_warns_when_no_models() {
        let tmp = tempdir().unwrap();
        let state_dir = tmp.path().join("state");
        let ext_sessions = tmp.path().join("external_sessions");
        fs::create_dir_all(&state_dir).unwrap();
        fs::create_dir_all(&ext_sessions).unwrap();

        let settings = Settings {
            external_sessions_dir: Some(ext_sessions.clone()),
            summary_engine: "codex".into(),
            ..Default::default()
        };

        let health = check_system_health(&state_dir, &settings);
        assert_eq!(health.installed_whisper_models, 0);
        assert_eq!(health.ai_engine, "codex");
        assert_eq!(health.ai_model, "codex");
        assert_eq!(health.sessions_root, ext_sessions.to_string_lossy());
        assert!(health
            .warnings
            .iter()
            .any(|w| w.contains("No Whisper model installed")));
    }
}
