//! Speech & diarization model catalog with resumable, SHA-256 verified downloads.

use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use anyhow::{bail, Result};
use reqwest::blocking::Client;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

const PROGRESS_STEP_BYTES: u64 = 256 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModelSpec {
    pub id: String,
    pub group: String,
    pub name: String,
    pub url: String,
    pub rel_path: String,
    pub size: u64,
    pub sha256: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModelStatus {
    pub id: String,
    pub group: String,
    pub name: String,
    pub installed: bool,
    pub size: u64,
    pub partial_bytes: u64,
    pub path: PathBuf,
}

pub fn catalog() -> Vec<ModelSpec> {
    vec![
        ModelSpec {
            id: "whisper-compact".into(),
            group: "whisper".into(),
            name: "Whisper large-v3-turbo q5_0 (Recommended, ~574 MB)".into(),
            url: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin".into(),
            rel_path: "ggml-large-v3-turbo-q5_0.bin".into(),
            size: 574_041_195,
            sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2".into(),
        },
        ModelSpec {
            id: "whisper-full".into(),
            group: "whisper".into(),
            name: "Whisper large-v3-turbo full (~1.6 GB)".into(),
            url: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin".into(),
            rel_path: "ggml-large-v3-turbo.bin".into(),
            size: 1_624_555_275,
            sha256: "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69".into(),
        },
        ModelSpec {
            id: "vad".into(),
            group: "vad".into(),
            name: "Silero VAD (~885 KB)".into(),
            url: "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin".into(),
            rel_path: "ggml-silero-v5.1.2.bin".into(),
            size: 885_098,
            sha256: "29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf".into(),
        },
        ModelSpec {
            id: "embedding".into(),
            group: "diarization".into(),
            name: "3D-Speaker embedding (~39 MB)".into(),
            url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx".into(),
            rel_path: "3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx".into(),
            size: 39_593_761,
            sha256: "1a331345f04805badbb495c775a6ddffcdd1a732567d5ec8b3d5749e3c7a5e4b".into(),
        },
    ]
}

pub fn models_status(models_dir: &Path) -> Vec<ModelStatus> {
    catalog()
        .into_iter()
        .map(|spec| {
            let target = models_dir.join(&spec.rel_path);
            let installed = fs::metadata(&target)
                .map(|m| m.is_file() && m.len() == spec.size)
                .unwrap_or(false);
            let part = target.with_extension("part");
            let partial_bytes = fs::metadata(&part).map(|m| m.len()).unwrap_or(0);
            ModelStatus {
                id: spec.id,
                group: spec.group,
                name: spec.name,
                installed,
                size: spec.size,
                partial_bytes,
                path: target,
            }
        })
        .collect()
}

pub fn verify_sha256(path: &Path, expected_hex: &str) -> Result<bool> {
    let mut file = fs::File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 65_536];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let got = format!("{:x}", hasher.finalize());
    Ok(got.eq_ignore_ascii_case(expected_hex))
}

fn copy_stream_with_progress<R, W, F>(
    reader: &mut R,
    writer: &mut W,
    initial_bytes: u64,
    total_bytes: u64,
    on_progress: &mut F,
) -> Result<u64>
where
    R: Read,
    W: Write,
    F: FnMut(u64, u64),
{
    let mut done = initial_bytes;
    let mut last_reported = initial_bytes;
    if initial_bytes > 0 {
        on_progress(done, total_bytes);
    }

    let mut buf = [0u8; 65_536];
    loop {
        let n = reader.read(&mut buf)?;
        if n == 0 {
            break;
        }
        writer.write_all(&buf[..n])?;
        done += n as u64;
        if done.saturating_sub(last_reported) >= PROGRESS_STEP_BYTES || done >= total_bytes {
            last_reported = done;
            on_progress(done, total_bytes);
        }
    }
    if last_reported != done {
        on_progress(done, total_bytes);
    }
    Ok(done)
}

fn find_model_status(models_dir: &Path, id: &str) -> Result<ModelStatus> {
    models_status(models_dir)
        .into_iter()
        .find(|m| m.id == id)
        .ok_or_else(|| anyhow::anyhow!("Model {id} status missing"))
}

/// Resumable download with SHA-256 verification and throttled progress callbacks.
pub fn download_model_with_progress<F>(
    models_dir: &Path,
    id: &str,
    mut on_progress: F,
) -> Result<ModelStatus>
where
    F: FnMut(u64, u64),
{
    let spec = catalog()
        .into_iter()
        .find(|m| m.id == id)
        .ok_or_else(|| anyhow::anyhow!("Unknown model id: {id}"))?;

    let target = models_dir.join(&spec.rel_path);
    if let Some(parent) = target.parent() {
        fs::create_dir_all(parent)?;
    }
    if fs::metadata(&target)
        .map(|m| m.is_file() && m.len() == spec.size)
        .unwrap_or(false)
    {
        on_progress(spec.size, spec.size);
        return find_model_status(models_dir, id);
    }

    let part = target.with_extension("part");
    let existing = fs::metadata(&part).map(|m| m.len()).unwrap_or(0);
    let client = Client::builder().build()?;
    let mut req = client.get(&spec.url);
    if existing > 0 && existing < spec.size {
        req = req.header("Range", format!("bytes={existing}-"));
    }
    let mut resp = req.send()?;
    let resuming = resp.status().as_u16() == 206;
    if !resp.status().is_success() && !resuming {
        bail!("Download failed with HTTP {}", resp.status());
    }

    let mut file = if resuming {
        OpenOptions::new().append(true).open(&part)?
    } else {
        fs::File::create(&part)?
    };
    let initial = if resuming { existing } else { 0 };
    let done = copy_stream_with_progress(&mut resp, &mut file, initial, spec.size, &mut on_progress)?;
    file.flush()?;
    drop(file);

    if !verify_sha256(&part, &spec.sha256)? {
        let _ = fs::remove_file(&part);
        bail!("SHA-256 mismatch for {}", spec.id);
    }
    fs::rename(&part, &target)?;
    if done < spec.size {
        on_progress(spec.size, spec.size);
    }
    find_model_status(models_dir, id)
}

/// Resumable download with SHA-256 verification.
pub fn download_model(models_dir: &Path, id: &str) -> Result<ModelStatus> {
    download_model_with_progress(models_dir, id, |_, _| {})
}

#[cfg(test)]
mod tests {
    use std::io::Cursor;

    use tempfile::tempdir;

    use super::*;

    #[test]
    fn already_installed_model_invokes_progress_and_returns_installed_status() {
        let tmp = tempdir().unwrap();
        let spec = catalog().into_iter().find(|m| m.id == "vad").unwrap();
        let target = tmp.path().join(&spec.rel_path);
        fs::write(&target, vec![0u8; spec.size as usize]).unwrap();

        let mut events = Vec::new();
        let status = download_model_with_progress(tmp.path(), "vad", |done, total| {
            events.push((done, total));
        })
        .unwrap();

        assert!(status.installed);
        assert_eq!(status.id, "vad");
        assert_eq!(events, vec![(spec.size, spec.size)]);

        let via_wrapper = download_model(tmp.path(), "vad").unwrap();
        assert!(via_wrapper.installed);
    }

    #[test]
    fn stream_progress_throttles_to_step_and_reports_completion() {
        let total = 600 * 1024_u64;
        let payload = vec![42u8; total as usize];
        let mut reader = Cursor::new(payload);
        let mut writer = Vec::new();
        let mut events = Vec::new();

        let written = copy_stream_with_progress(&mut reader, &mut writer, 0, total, &mut |d, t| {
            events.push((d, t));
        })
        .unwrap();

        assert_eq!(written, total);
        assert_eq!(writer.len(), total as usize);
        // Should throttle ~600 KB into 256 KB, 512 KB, and final 600 KB (3 callbacks, not 10).
        assert_eq!(
            events,
            vec![
                (256 * 1024, total),
                (512 * 1024, total),
                (total, total),
            ]
        );
    }

    #[test]
    fn download_model_rejects_unknown_id() {
        let tmp = tempdir().unwrap();
        let err = download_model(tmp.path(), "nonexistent-model").unwrap_err();
        assert!(err.to_string().contains("Unknown model id"));
    }
}
