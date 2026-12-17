//! Per-user settings (`settings.json`, schema `meetrec.settings.v1`) and cross-OS tool lookup.

use std::env;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Result;
use serde::{Deserialize, Serialize};

pub const SETTINGS_FILENAME: &str = "settings.json";
pub const SETTINGS_SCHEMA: &str = "meetrec.settings.v1";
pub const DEFAULT_OPENAI_BASE_URL: &str = "http://localhost:11434/v1";
pub const DEFAULT_OPENAI_MODEL: &str = "llama3.1";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Settings {
    #[serde(default = "default_schema")]
    pub schema: String,
    #[serde(default)]
    pub user_name: Option<String>,
    #[serde(default)]
    pub external_sessions_dir: Option<PathBuf>,
    #[serde(default)]
    pub models_dir: Option<PathBuf>,
    #[serde(default = "default_retention")]
    pub retention_days: u32,
    #[serde(default)]
    pub detect_apps: Vec<String>,
    #[serde(default)]
    pub detect_confirmed: bool,
    /// `openai_compat` (Ollama / LM Studio / OpenAI / OpenRouter) | `api` (Anthropic) | `claude` | `codex`
    #[serde(default = "default_summary_engine")]
    pub summary_engine: String,
    #[serde(default = "default_api_model")]
    pub api_model: String,
    #[serde(default = "default_openai_base_url")]
    pub openai_base_url: String,
    #[serde(default = "default_openai_model")]
    pub openai_model: String,
    #[serde(default = "default_true")]
    pub redact: bool,
    #[serde(default = "default_summary_language")]
    pub summary_language: String,
    /// Whisper language (`auto`, `id`, `en`, `ja`, ...); `None` defaults to `auto`.
    #[serde(default)]
    pub stt_language: Option<String>,
    #[serde(default)]
    pub ui_language: Option<String>,
    /// Optional local `.ics` calendar file path for upcoming meeting schedule.
    #[serde(default)]
    pub calendar_ics_path: Option<String>,
    /// Opt-in local voiceprint suggestions (off by default in the public OSS build).
    #[serde(default)]
    pub voice_suggest: Option<bool>,
}

fn default_schema() -> String {
    SETTINGS_SCHEMA.to_string()
}
fn default_retention() -> u32 {
    30
}
fn default_summary_engine() -> String {
    "openai_compat".to_string()
}
fn default_api_model() -> String {
    "claude-sonnet-5-5".to_string()
}
fn default_openai_base_url() -> String {
    DEFAULT_OPENAI_BASE_URL.to_string()
}
fn default_openai_model() -> String {
    DEFAULT_OPENAI_MODEL.to_string()
}
fn default_true() -> bool {
    true
}
fn default_summary_language() -> String {
    "en".to_string()
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            schema: SETTINGS_SCHEMA.to_string(),
            user_name: None,
            external_sessions_dir: None,
            models_dir: None,
            retention_days: 30,
            detect_apps: Vec::new(),
            detect_confirmed: false,
            summary_engine: default_summary_engine(),
            api_model: default_api_model(),
            openai_base_url: default_openai_base_url(),
            openai_model: default_openai_model(),
            redact: true,
            summary_language: default_summary_language(),
            stt_language: None,
            ui_language: None,
            calendar_ics_path: None,
            voice_suggest: Some(false),
        }
    }
}

impl Settings {
    pub fn effective_stt_language(&self) -> &str {
        self.stt_language
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("auto")
    }

    pub fn effective_user_name(&self) -> &str {
        self.user_name
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("You")
    }

    pub fn session_roots(&self, state_dir: &Path) -> Vec<PathBuf> {
        let mut roots = Vec::new();
        if let Some(ext) = &self.external_sessions_dir {
            roots.push(ext.clone());
        }
        roots.push(crate::paths::internal_sessions_dir(state_dir));
        roots
    }

    pub fn active_sessions_root(&self, state_dir: &Path) -> PathBuf {
        if let Some(ext) = &self.external_sessions_dir {
            if crate::paths::volume_of(ext).is_dir() {
                return ext.clone();
            }
        }
        crate::paths::internal_sessions_dir(state_dir)
    }

    pub fn resolved_models_dir(&self, state_dir: &Path) -> PathBuf {
        self.models_dir
            .clone()
            .unwrap_or_else(|| crate::paths::default_models_dir(state_dir))
    }
}

pub fn load_settings(state_dir: &Path) -> Settings {
    let path = state_dir.join(SETTINGS_FILENAME);
    let Ok(raw) = fs::read_to_string(&path) else {
        return Settings::default();
    };
    let Ok(mut parsed) = serde_json::from_str::<Settings>(&raw) else {
        return Settings::default();
    };
    if parsed.schema != SETTINGS_SCHEMA {
        return Settings::default();
    }
    if parsed.openai_base_url.trim().is_empty() {
        parsed.openai_base_url = DEFAULT_OPENAI_BASE_URL.to_string();
    }
    if parsed.openai_model.trim().is_empty() {
        parsed.openai_model = DEFAULT_OPENAI_MODEL.to_string();
    }
    parsed
}

pub fn save_settings(state_dir: &Path, settings: &Settings) -> Result<()> {
    fs::create_dir_all(state_dir)?;
    let path = state_dir.join(SETTINGS_FILENAME);
    let tmp = state_dir.join("settings.json.tmp");
    let mut normalized = settings.clone();
    normalized.schema = SETTINGS_SCHEMA.to_string();
    fs::write(&tmp, serde_json::to_string_pretty(&normalized)?)?;
    fs::rename(&tmp, &path)?;
    Ok(())
}

/// Find an executable across bundled helpers, PATH, and standard OS install directories.
pub fn find_tool(name: &str) -> Option<PathBuf> {
    let names: Vec<String> = if cfg!(target_os = "windows") && !name.ends_with(".exe") {
        vec![format!("{name}.exe"), name.to_string()]
    } else {
        vec![name.to_string()]
    };

    let mut dirs_to_check: Vec<PathBuf> = Vec::new();
    if let Ok(helpers) = env::var("MEETREC_HELPERS_DIR") {
        if !helpers.trim().is_empty() {
            dirs_to_check.push(PathBuf::from(helpers));
        }
    }
    if let Ok(exe) = env::current_exe() {
        if let Some(parent) = exe.parent() {
            dirs_to_check.push(parent.to_path_buf());
            dirs_to_check.push(parent.join("../Helpers"));
        }
    }
    if let Ok(path_var) = env::var("PATH") {
        dirs_to_check.extend(env::split_paths(&path_var));
    }
    #[cfg(target_os = "macos")]
    {
        dirs_to_check.push(PathBuf::from("/opt/homebrew/bin"));
        dirs_to_check.push(PathBuf::from("/usr/local/bin"));
    }
    if let Some(home) = dirs::home_dir() {
        dirs_to_check.push(home.join(".local/bin"));
        dirs_to_check.push(home.join(".cargo/bin"));
    }

    for dir in dirs_to_check {
        for candidate_name in &names {
            let p = dir.join(candidate_name);
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use tempfile::tempdir;

    use super::*;

    #[test]
    fn settings_deserializes_legacy_json_without_calendar_ics_path() {
        let tmp = tempdir().unwrap();
        let legacy = serde_json::json!({
            "schema": SETTINGS_SCHEMA,
            "summary_engine": "openai_compat",
            "openai_base_url": "http://localhost:11434/v1",
            "openai_model": "llama3.1"
        });
        fs::write(
            tmp.path().join(SETTINGS_FILENAME),
            serde_json::to_string(&legacy).unwrap(),
        )
        .unwrap();
        let loaded = load_settings(tmp.path());
        assert_eq!(loaded.calendar_ics_path, None);
        assert_eq!(loaded.ui_language, None);
    }
}
