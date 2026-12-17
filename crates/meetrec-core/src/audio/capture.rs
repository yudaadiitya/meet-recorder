//! Cross-platform audio capture abstraction & dual-track session lifecycle.
//! Platform adapters implement `AudioCaptureBackend`:
//! - macOS: CoreAudio Process Tap / ScreenCaptureKit (system) + `cpal` (mic)
//! - Windows: WASAPI Loopback (system) + `cpal` (mic)
//! - Linux: PipeWire monitor (system) + `cpal` (mic)

use std::fs::{self, File, OpenOptions};
use std::io::{Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use anyhow::{bail, Context, Result};
use chrono::{Local, Utc};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, Sample, SampleFormat};
use serde::{Deserialize, Serialize};

use crate::session::SessionMeta;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CaptureCapabilities {
    pub os: String,
    pub backend_name: String,
    pub supports_system_audio: bool,
    pub supports_process_isolation: bool,
}

pub fn platform_capabilities() -> CaptureCapabilities {
    #[cfg(target_os = "macos")]
    {
        CaptureCapabilities {
            os: "macos".into(),
            backend_name: "CoreAudio Process Tap".into(),
            supports_system_audio: true,
            supports_process_isolation: true,
        }
    }
    #[cfg(target_os = "windows")]
    {
        CaptureCapabilities {
            os: "windows".into(),
            backend_name: "WASAPI Loopback".into(),
            supports_system_audio: true,
            supports_process_isolation: true,
        }
    }
    #[cfg(target_os = "linux")]
    {
        CaptureCapabilities {
            os: "linux".into(),
            backend_name: "PipeWire".into(),
            supports_system_audio: true,
            supports_process_isolation: true,
        }
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
    {
        CaptureCapabilities {
            os: std::env::consts::OS.into(),
            backend_name: "Stub".into(),
            supports_system_audio: false,
            supports_process_isolation: false,
        }
    }
}

pub trait AudioCaptureBackend: Send {
    fn start(&mut self, session_dir: &Path) -> Result<()>;
    fn stop(&mut self) -> Result<()>;
    fn is_recording(&self) -> bool;
}

/// Crash-safe streaming 16-bit mono PCM WAV writer that periodically updates
/// RIFF/data header sizes on disk so recordings survive unexpected termination.
pub struct StreamingWavWriter {
    file: File,
    data_bytes: u64,
    bytes_since_flush: u64,
    flush_interval_bytes: u64,
}

impl StreamingWavWriter {
    pub fn create(path: &Path, sample_rate: u32) -> Result<Self> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let mut file = OpenOptions::new()
            .create(true)
            .write(true)
            .read(true)
            .truncate(true)
            .open(path)?;

        let byte_rate = sample_rate * 2; // 1 channel * 16-bit (2 bytes)
        let mut header = [0u8; 44];
        header[0..4].copy_from_slice(b"RIFF");
        header[4..8].copy_from_slice(&36u32.to_le_bytes());
        header[8..12].copy_from_slice(b"WAVE");
        header[12..16].copy_from_slice(b"fmt ");
        header[16..20].copy_from_slice(&16u32.to_le_bytes()); // PCM chunk size
        header[20..22].copy_from_slice(&1u16.to_le_bytes()); // PCM format
        header[22..24].copy_from_slice(&1u16.to_le_bytes()); // mono
        header[24..28].copy_from_slice(&sample_rate.to_le_bytes());
        header[28..32].copy_from_slice(&byte_rate.to_le_bytes());
        header[32..34].copy_from_slice(&2u16.to_le_bytes()); // block align
        header[34..36].copy_from_slice(&16u16.to_le_bytes()); // bits per sample
        header[36..40].copy_from_slice(b"data");
        header[40..44].copy_from_slice(&0u32.to_le_bytes());

        file.write_all(&header)?;
        file.flush()?;

        Ok(Self {
            file,
            data_bytes: 0,
            bytes_since_flush: 0,
            flush_interval_bytes: (sample_rate as u64).max(1) * 2, // ~1s of mono i16
        })
    }

    pub fn write_mono_i16(&mut self, samples: &[i16]) -> Result<()> {
        if samples.is_empty() {
            return Ok(());
        }
        let mut bytes = Vec::with_capacity(samples.len() * 2);
        for &s in samples {
            bytes.extend_from_slice(&s.to_le_bytes());
        }
        self.file.write_all(&bytes)?;
        let written = bytes.len() as u64;
        self.data_bytes += written;
        self.bytes_since_flush += written;
        if self.bytes_since_flush >= self.flush_interval_bytes {
            self.flush_header()?;
            self.bytes_since_flush = 0;
        }
        Ok(())
    }

    pub fn flush_header(&mut self) -> Result<()> {
        let riff_size = (36u64 + self.data_bytes).min(u32::MAX as u64) as u32;
        let data_size = self.data_bytes.min(u32::MAX as u64) as u32;
        self.file.seek(SeekFrom::Start(4))?;
        self.file.write_all(&riff_size.to_le_bytes())?;
        self.file.seek(SeekFrom::Start(40))?;
        self.file.write_all(&data_size.to_le_bytes())?;
        self.file.seek(SeekFrom::End(0))?;
        self.file.flush()?;
        Ok(())
    }

    pub fn finalize(mut self) -> Result<u64> {
        self.flush_header()?;
        Ok(self.data_bytes)
    }

    pub fn data_bytes(&self) -> u64 {
        self.data_bytes
    }
}

/// Downmix interleaved multi-channel samples into mono 16-bit PCM.
pub fn downmix_to_mono_i16<T>(samples: &[T], channels: usize) -> Vec<i16>
where
    T: Sample,
    f32: FromSample<T>,
{
    let ch = channels.max(1);
    let frames = samples.len() / ch;
    let mut out = Vec::with_capacity(frames);
    for frame in 0..frames {
        let base = frame * ch;
        let mut sum = 0.0_f32;
        for c in 0..ch {
            sum += f32::from_sample(samples[base + c]);
        }
        let mono = (sum / ch as f32).clamp(-1.0, 1.0);
        out.push((mono * 32767.0).round() as i16);
    }
    out
}

fn build_typed_stream<T>(
    device: &cpal::Device,
    config: &cpal::StreamConfig,
    channels: usize,
    tx: mpsc::Sender<Vec<i16>>,
) -> Result<cpal::Stream>
where
    T: cpal::SizedSample,
    f32: FromSample<T>,
{
    let err_fn = |err: cpal::Error| {
        eprintln!("cpal input stream error: {err}");
    };
    let stream = device.build_input_stream(
        *config,
        move |data: &[T], _: &cpal::InputCallbackInfo| {
            let mono = downmix_to_mono_i16(data, channels);
            if !mono.is_empty() {
                let _ = tx.send(mono);
            }
        },
        err_fn,
        None,
    )?;
    Ok(stream)
}

/// Cross-platform microphone recorder using `cpal`, streaming mono 16-bit PCM to `<session_dir>/mic.wav`.
#[derive(Default)]
pub struct CpalMicRecorder {
    recording: Arc<AtomicBool>,
    stop_flag: Arc<AtomicBool>,
    worker: Option<JoinHandle<Result<()>>>,
}

impl CpalMicRecorder {
    pub fn new() -> Self {
        Self::default()
    }
}

impl Drop for CpalMicRecorder {
    fn drop(&mut self) {
        if self.is_recording() {
            let _ = self.stop();
        }
    }
}

impl AudioCaptureBackend for CpalMicRecorder {
    fn start(&mut self, session_dir: &Path) -> Result<()> {
        if self.is_recording() {
            bail!("Microphone recording is already in progress");
        }
        let wav_path = session_dir.join("mic.wav");
        let recording = Arc::clone(&self.recording);
        let stop_flag = Arc::clone(&self.stop_flag);
        stop_flag.store(false, Ordering::SeqCst);

        let (ready_tx, ready_rx) = mpsc::sync_channel::<Result<()>>(1);
        let handle = thread::spawn(move || -> Result<()> {
            let init = (|| -> Result<(cpal::Stream, mpsc::Receiver<Vec<i16>>, StreamingWavWriter)> {
                let host = cpal::default_host();
                let device = host
                    .default_input_device()
                    .context("No default microphone input device found")?;
                let supported = device
                    .default_input_config()
                    .context("Failed to query default microphone input config")?;
                let channels = supported.channels() as usize;
                let sample_rate = supported.sample_rate();
                let sample_format = supported.sample_format();
                let stream_config: cpal::StreamConfig = supported.into();

                let writer = StreamingWavWriter::create(&wav_path, sample_rate)?;
                let (tx, rx) = mpsc::channel::<Vec<i16>>();
                let stream = match sample_format {
                    SampleFormat::I8 => build_typed_stream::<i8>(&device, &stream_config, channels, tx)?,
                    SampleFormat::I16 => build_typed_stream::<i16>(&device, &stream_config, channels, tx)?,
                    SampleFormat::I32 => build_typed_stream::<i32>(&device, &stream_config, channels, tx)?,
                    SampleFormat::U8 => build_typed_stream::<u8>(&device, &stream_config, channels, tx)?,
                    SampleFormat::U16 => build_typed_stream::<u16>(&device, &stream_config, channels, tx)?,
                    SampleFormat::U32 => build_typed_stream::<u32>(&device, &stream_config, channels, tx)?,
                    SampleFormat::F32 => build_typed_stream::<f32>(&device, &stream_config, channels, tx)?,
                    SampleFormat::F64 => build_typed_stream::<f64>(&device, &stream_config, channels, tx)?,
                    other => bail!("Unsupported microphone sample format: {other:?}"),
                };
                stream.play()?;
                Ok((stream, rx, writer))
            })();

            let (stream, rx, mut writer) = match init {
                Ok(v) => {
                    recording.store(true, Ordering::SeqCst);
                    let _ = ready_tx.send(Ok(()));
                    v
                }
                Err(e) => {
                    let msg = e.to_string();
                    let _ = ready_tx.send(Err(anyhow::anyhow!(msg.clone())));
                    return Err(anyhow::anyhow!(msg));
                }
            };

            while !stop_flag.load(Ordering::SeqCst) {
                match rx.recv_timeout(Duration::from_millis(200)) {
                    Ok(chunk) => writer.write_mono_i16(&chunk)?,
                    Err(mpsc::RecvTimeoutError::Timeout) => {}
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                }
            }

            drop(stream);
            while let Ok(chunk) = rx.try_recv() {
                writer.write_mono_i16(&chunk)?;
            }
            writer.finalize()?;
            recording.store(false, Ordering::SeqCst);
            Ok(())
        });

        match ready_rx.recv() {
            Ok(Ok(())) => {
                self.worker = Some(handle);
                Ok(())
            }
            Ok(Err(e)) => {
                let _ = handle.join();
                Err(e)
            }
            Err(_) => {
                let _ = handle.join();
                bail!("Capture worker failed to start")
            }
        }
    }

    fn stop(&mut self) -> Result<()> {
        self.stop_flag.store(true, Ordering::SeqCst);
        let res = if let Some(handle) = self.worker.take() {
            handle
                .join()
                .map_err(|_| anyhow::anyhow!("Capture thread panicked"))?
        } else {
            Ok(())
        };
        self.recording.store(false, Ordering::SeqCst);
        res
    }

    fn is_recording(&self) -> bool {
        self.recording.load(Ordering::SeqCst)
    }
}

/// Create a new session directory with `meta.json` (`status = "recording"`).
pub fn begin_session(
    sessions_root: &Path,
    app_label: &str,
    visibility: &str,
    title: Option<String>,
) -> Result<(PathBuf, SessionMeta)> {
    fs::create_dir_all(sessions_root)?;
    let now_local = Local::now();
    let stamp = now_local.format("%Y-%m-%dT%H-%M-%S").to_string();
    let mut id = format!("{stamp}_{app_label}");
    let mut dir = sessions_root.join(&id);
    let mut suffix = 2u32;
    while dir.exists() {
        id = format!("{stamp}_{app_label}{suffix}");
        dir = sessions_root.join(&id);
        suffix += 1;
    }
    fs::create_dir_all(&dir)?;
    let meta = SessionMeta {
        schema: 1,
        id,
        app: app_label.to_string(),
        visibility: Some(visibility.to_string()),
        status: "recording".to_string(),
        started_at: Utc::now(),
        ended_at: None,
        title,
    };
    let tmp = dir.join("meta.json.tmp");
    fs::write(&tmp, serde_json::to_string_pretty(&meta)?)?;
    fs::rename(&tmp, dir.join("meta.json"))?;
    Ok((dir, meta))
}

/// Finalize a session (`status = "recorded"`, `ended_at = now`).
pub fn finish_session(session_dir: &Path) -> Result<SessionMeta> {
    let mut meta = crate::session::load_meta(session_dir)?;
    meta.status = "recorded".to_string();
    meta.ended_at = Some(Utc::now());
    let tmp = session_dir.join("meta.json.tmp");
    fs::write(&tmp, serde_json::to_string_pretty(&meta)?)?;
    fs::rename(&tmp, session_dir.join("meta.json"))?;
    Ok(meta)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::audio::wav::{read_wav_mono, repair_wav_header};
    use tempfile::tempdir;

    #[test]
    fn streaming_wav_writer_flushes_headers_periodically_and_finalizes() {
        let tmp = tempdir().unwrap();
        let wav_path = tmp.path().join("mic.wav");

        // Create at 16 kHz (flush interval = 32_000 bytes = 16_000 samples)
        let mut writer = StreamingWavWriter::create(&wav_path, 16_000).unwrap();
        let chunk: Vec<i16> = (0..16_500).map(|i| ((i % 100) * 100) as i16).collect();
        writer.write_mono_i16(&chunk).unwrap();
        assert_eq!(writer.data_bytes(), 33_000);

        // Even before finalize(), header on disk already reflects the flushed data size
        let raw = fs::read(&wav_path).unwrap();
        let riff_size = u32::from_le_bytes(raw[4..8].try_into().unwrap());
        let data_size = u32::from_le_bytes(raw[40..44].try_into().unwrap());
        assert_eq!(data_size, 33_000);
        assert_eq!(riff_size, 33_036);

        // Simulate extra unflushed write followed by crash (drop without finalize)
        let tail = vec![1234i16; 500];
        writer.write_mono_i16(&tail).unwrap();
        drop(writer);

        // repair_wav_header recovers exact byte count
        let repaired = repair_wav_header(&wav_path).unwrap();
        assert_eq!(repaired, 34_000);
        let (samples, rate) = read_wav_mono(&wav_path).unwrap();
        assert_eq!(rate, 16_000);
        assert_eq!(samples.len(), 17_000);
    }

    #[test]
    fn downmix_to_mono_i16_averages_stereo_channels() {
        let stereo_f32 = vec![0.5_f32, -0.5, 0.5, 0.5, -1.0, -1.0];
        let mono = downmix_to_mono_i16(&stereo_f32, 2);
        assert_eq!(mono.len(), 3);
        assert_eq!(mono[0], 0);
        assert!((mono[1] - 16384).abs() <= 1);
        assert_eq!(mono[2], -32767);
    }

    #[test]
    fn begin_and_finish_session_creates_unique_dirs_and_updates_status() {
        let tmp = tempdir().unwrap();
        let (dir1, meta1) = begin_session(tmp.path(), "manual", "tim", Some("Standup".into())).unwrap();
        let (dir2, meta2) = begin_session(tmp.path(), "manual", "privat", None).unwrap();
        assert_ne!(dir1, dir2);
        assert_ne!(meta1.id, meta2.id);
        assert_eq!(meta1.status, "recording");
        assert_eq!(meta1.visibility.as_deref(), Some("tim"));
        assert_eq!(meta2.visibility.as_deref(), Some("privat"));

        let finished = finish_session(&dir1).unwrap();
        assert_eq!(finished.status, "recorded");
        assert!(finished.ended_at.is_some());
    }
}
