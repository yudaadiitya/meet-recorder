//! Cross-platform directory resolution (macOS, Windows, Linux).

use std::env;
use std::path::{Path, PathBuf};

/// Default per-user application state directory:
/// - `MEETREC_STATE_DIR` env var if set
/// - macOS: `~/Library/Application Support/MeetRecorder`
/// - Windows: `%APPDATA%\MeetRecorder`
/// - Linux: `$XDG_DATA_HOME/meetrecorder` or `~/.local/share/meetrecorder`
pub fn default_state_dir() -> PathBuf {
    if let Ok(custom) = env::var("MEETREC_STATE_DIR") {
        let trimmed = custom.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed);
        }
    }
    #[cfg(target_os = "macos")]
    {
        if let Some(home) = dirs::home_dir() {
            return home.join("Library/Application Support/MeetRecorder");
        }
    }
    #[cfg(target_os = "windows")]
    {
        if let Some(data) = dirs::config_dir() {
            return data.join("MeetRecorder");
        }
    }
    if let Some(data) = dirs::data_dir() {
        return data.join("meetrecorder");
    }
    PathBuf::from(".meetrecorder")
}

pub fn internal_sessions_dir(state_dir: &Path) -> PathBuf {
    state_dir.join("sessions")
}

pub fn default_models_dir(state_dir: &Path) -> PathBuf {
    state_dir.join("models")
}

/// Mount point used to check if an external sessions directory is currently available.
pub fn volume_of(path: &Path) -> PathBuf {
    #[cfg(target_os = "macos")]
    {
        let comps: Vec<_> = path.components().collect();
        if comps.len() >= 3 && comps[1].as_os_str() == "Volumes" {
            return PathBuf::from("/Volumes").join(comps[2].as_os_str());
        }
    }
    path.parent().map(Path::to_path_buf).unwrap_or_else(|| path.to_path_buf())
}
