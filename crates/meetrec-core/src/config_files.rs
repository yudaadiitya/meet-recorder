//! Atomic persistence helpers for user-editable plain-text config files (`secrets.txt`, `vocabulary.txt`).

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Result;

use crate::redact::SECRET_WORDS_FILENAME;

pub const SECRETS_FILENAME: &str = "secrets.txt";
pub const VOCABULARY_FILENAME: &str = "vocabulary.txt";

/// Write UTF-8 text atomically via a sibling `.tmp` file + rename.
pub fn atomic_write_text(path: &Path, content: &str) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut tmp_os = path.as_os_str().to_os_string();
    tmp_os.push(".tmp");
    let tmp = PathBuf::from(tmp_os);
    fs::write(&tmp, content)?;
    fs::rename(&tmp, path)?;
    Ok(())
}

/// Read `<state_dir>/secrets.txt`, falling back to legacy `<state_dir>/secret-words.txt` if present.
pub fn read_secrets_text(state_dir: &Path) -> String {
    let primary = state_dir.join(SECRETS_FILENAME);
    if let Ok(text) = fs::read_to_string(&primary) {
        return text;
    }
    let legacy = state_dir.join(SECRET_WORDS_FILENAME);
    fs::read_to_string(legacy).unwrap_or_default()
}

/// Write `<state_dir>/secrets.txt` atomically.
pub fn write_secrets_text(state_dir: &Path, content: &str) -> Result<()> {
    atomic_write_text(&state_dir.join(SECRETS_FILENAME), content)
}

/// Read `<state_dir>/vocabulary.txt`.
pub fn read_vocabulary_text(state_dir: &Path) -> String {
    fs::read_to_string(state_dir.join(VOCABULARY_FILENAME)).unwrap_or_default()
}

/// Write `<state_dir>/vocabulary.txt` atomically.
pub fn write_vocabulary_text(state_dir: &Path, content: &str) -> Result<()> {
    atomic_write_text(&state_dir.join(VOCABULARY_FILENAME), content)
}

#[cfg(test)]
mod tests {
    use tempfile::tempdir;

    use super::*;
    use crate::redact::load_secret_words;
    use crate::stt::{apply_corrections, load_corrections, load_vocabulary};

    #[test]
    fn secrets_txt_roundtrip_and_redactor_integration() {
        let tmp = tempdir().unwrap();
        assert_eq!(read_secrets_text(tmp.path()), "");

        let sample = "# Client names\nPT Sinar Maju\nProject Titan\n\n";
        write_secrets_text(tmp.path(), sample).unwrap();
        assert_eq!(read_secrets_text(tmp.path()), sample);
        assert!(tmp.path().join(SECRETS_FILENAME).is_file());
        assert!(!tmp.path().join("secrets.txt.tmp").exists());

        let words = load_secret_words(tmp.path());
        assert_eq!(words, vec!["PT Sinar Maju", "Project Titan"]);
    }

    #[test]
    fn vocabulary_txt_roundtrip_and_stt_integration() {
        let tmp = tempdir().unwrap();
        assert_eq!(read_vocabulary_text(tmp.path()), "");

        let sample = "Kubernetes <= kuber netis, cubernetes\nMeetRecorder <= meet recorder\n";
        write_vocabulary_text(tmp.path(), sample).unwrap();
        assert_eq!(read_vocabulary_text(tmp.path()), sample);
        assert!(tmp.path().join(VOCABULARY_FILENAME).is_file());
        assert!(!tmp.path().join("vocabulary.txt.tmp").exists());

        let vocab_path = tmp.path().join(VOCABULARY_FILENAME);
        let terms = load_vocabulary(&vocab_path);
        assert_eq!(terms, vec!["Kubernetes", "MeetRecorder"]);

        let rules = load_corrections(&vocab_path);
        assert_eq!(
            apply_corrections("deploy kuber netis with meet recorder", &rules),
            "deploy Kubernetes with MeetRecorder"
        );
    }
}
