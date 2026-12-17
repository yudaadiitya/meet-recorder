//! Cross-platform audio capture abstraction & dual-track session lifecycle.
//! Platform adapters implement `AudioCaptureBackend`:
//! - macOS: CoreAudio Process Tap / ScreenCaptureKit (system) + `cpal` (mic)
//! - Windows: WASAPI Loopback (system) + `cpal` (mic)
//! - Linux: PipeWire monitor (system) + `cpal` (mic)

use std::fs::{self, File, OpenOptions};
use std::io::{Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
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

/// Compute normalized root-mean-square amplitude in `0.0..=1.0` from 16-bit PCM samples.
pub fn compute_rms_i16(samples: &[i16]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let sum_sq: f64 = samples
        .iter()
        .map(|&s| {
            let norm = (s as f64) / 32768.0;
            norm * norm
        })
        .sum();
    ((sum_sq / samples.len() as f64).sqrt() as f32).clamp(0.0, 1.0)
}

/// Returns true if a Linux `cpal` input device name represents a PipeWire/PulseAudio monitor source.
pub fn is_linux_monitor_device_name(name: &str) -> bool {
    let lower = name.to_lowercase();
    lower.contains(".monitor") || lower.contains("monitor of")
}

/// Returns true if a macOS `cpal` input device name represents a virtual loopback/aggregate device.
pub fn is_macos_loopback_device_name(name: &str) -> bool {
    let lower = name.to_lowercase();
    ["blackhole", "loopback", "soundflower", "aggregate"]
        .iter()
        .any(|kw| lower.contains(kw))
}

fn device_display_name(device: &cpal::Device) -> String {
    device
        .description()
        .ok()
        .map(|d| d.name().to_string())
        .unwrap_or_else(|| device.to_string())
}

fn build_typed_stream<T>(
    device: &cpal::Device,
    config: &cpal::StreamConfig,
    channels: usize,
    tx: mpsc::Sender<Vec<i16>>,
    level: Arc<AtomicU32>,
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
                let rms = compute_rms_i16(&mono);
                level.store(rms.to_bits(), Ordering::Relaxed);
                let _ = tx.send(mono);
            }
        },
        err_fn,
        None,
    )?;
    Ok(stream)
}

fn build_stream_from_config(
    device: &cpal::Device,
    supported: cpal::SupportedStreamConfig,
    tx: mpsc::Sender<Vec<i16>>,
    level: Arc<AtomicU32>,
) -> Result<(cpal::Stream, u32)> {
    let channels = supported.channels() as usize;
    let sample_rate = supported.sample_rate();
    let sample_format = supported.sample_format();
    let stream_config: cpal::StreamConfig = supported.into();
    let stream = match sample_format {
        SampleFormat::I8 => build_typed_stream::<i8>(device, &stream_config, channels, tx, level)?,
        SampleFormat::I16 => build_typed_stream::<i16>(device, &stream_config, channels, tx, level)?,
        SampleFormat::I32 => build_typed_stream::<i32>(device, &stream_config, channels, tx, level)?,
        SampleFormat::U8 => build_typed_stream::<u8>(device, &stream_config, channels, tx, level)?,
        SampleFormat::U16 => build_typed_stream::<u16>(device, &stream_config, channels, tx, level)?,
        SampleFormat::U32 => build_typed_stream::<u32>(device, &stream_config, channels, tx, level)?,
        SampleFormat::F32 => build_typed_stream::<f32>(device, &stream_config, channels, tx, level)?,
        SampleFormat::F64 => build_typed_stream::<f64>(device, &stream_config, channels, tx, level)?,
        other => bail!("Unsupported audio sample format: {other:?}"),
    };
    Ok((stream, sample_rate))
}

fn open_mic_stream(
    tx: mpsc::Sender<Vec<i16>>,
    level: Arc<AtomicU32>,
) -> Result<(cpal::Stream, u32, Option<String>)> {
    let host = cpal::default_host();
    let device = host
        .default_input_device()
        .context("No default microphone input device found")?;
    let supported = device
        .default_input_config()
        .context("Failed to query default microphone input config")?;
    let (stream, sample_rate) = build_stream_from_config(&device, supported, tx, level)?;
    stream.play()?;
    Ok((stream, sample_rate, None))
}

#[cfg(target_os = "macos")]
#[allow(dead_code)]
enum SystemLoopbackStream {
    ProcessTap(crate::audio::macos_tap::MacOsTapStream),
    Cpal(cpal::Stream),
}

#[cfg(not(target_os = "macos"))]
type SystemLoopbackStream = cpal::Stream;

fn open_system_loopback_stream(
    tx: mpsc::Sender<Vec<i16>>,
    level: Arc<AtomicU32>,
) -> Result<(SystemLoopbackStream, u32, Option<String>)> {
    #[cfg(target_os = "windows")]
    {
        let host = cpal::default_host();
        let device = host
            .default_output_device()
            .context("No default Windows audio output device found for WASAPI loopback")?;
        let dev_name = device_display_name(&device);
        let supported = device
            .default_output_config()
            .with_context(|| format!("Failed to query WASAPI loopback config for \"{dev_name}\""))?;
        let (stream, sample_rate) = build_stream_from_config(&device, supported, tx, level)?;
        stream.play()?;
        Ok((
            stream,
            sample_rate,
            Some(format!("WASAPI loopback active ({dev_name})")),
        ))
    }

    #[cfg(target_os = "linux")]
    {
        let host = cpal::default_host();
        let devices = host
            .input_devices()
            .context("Failed to enumerate Linux audio input devices")?;
        let mut found = None;
        for dev in devices {
            let name = device_display_name(&dev);
            if is_linux_monitor_device_name(&name) {
                found = Some((dev, name));
                break;
            }
        }
        let (device, dev_name) = found.context(
            "No PipeWire/PulseAudio monitor source found (device containing '.monitor' or 'Monitor of')",
        )?;
        let supported = device
            .default_input_config()
            .with_context(|| format!("Failed to query monitor input config for \"{dev_name}\""))?;
        let (stream, sample_rate) = build_stream_from_config(&device, supported, tx, level)?;
        stream.play()?;
        Ok((
            stream,
            sample_rate,
            Some(format!("PipeWire/PulseAudio monitor active ({dev_name})")),
        ))
    }

    #[cfg(target_os = "macos")]
    {
        match crate::audio::macos_tap::open_macos_process_tap(tx.clone(), Arc::clone(&level)) {
            Ok((tap_stream, sample_rate, note)) => Ok((
                SystemLoopbackStream::ProcessTap(tap_stream),
                sample_rate,
                note.or_else(|| Some("CoreAudio Process Tap active".to_string())),
            )),
            Err(tap_err) => {
                let host = cpal::default_host();
                let mut found = None;
                if let Ok(devices) = host.input_devices() {
                    for dev in devices {
                        let name = device_display_name(&dev);
                        if is_macos_loopback_device_name(&name) {
                            found = Some((dev, name));
                            break;
                        }
                    }
                }
                if let Some((device, dev_name)) = found {
                    let supported = device.default_input_config().with_context(|| {
                        format!("Failed to query loopback input config for \"{dev_name}\"")
                    })?;
                    let (stream, sample_rate) =
                        build_stream_from_config(&device, supported, tx, level)?;
                    stream.play()?;
                    return Ok((
                        SystemLoopbackStream::Cpal(stream),
                        sample_rate,
                        Some(format!(
                            "Loopback device active ({dev_name}); CoreAudio Process Tap fallback: {tap_err}"
                        )),
                    ));
                }
                bail!(
                    "CoreAudio Process Tap unavailable ({tap_err}) and no virtual loopback device (BlackHole/Loopback/Soundflower) found; recording mic-only. Grant System Audio Recording permission in System Settings > Privacy & Security > Screen & System Audio Recording to capture system audio on macOS 14.2+."
                );
            }
        }
    }

    #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
    {
        let _ = (tx, level);
        bail!("System audio loopback is not supported on {}", std::env::consts::OS);
    }
}

fn spawn_wav_capture_worker<F, S>(
    wav_path: PathBuf,
    stop_flag: Arc<AtomicBool>,
    level: Arc<AtomicU32>,
    open_fn: F,
) -> Result<(JoinHandle<Result<()>>, Option<String>)>
where
    F: FnOnce(mpsc::Sender<Vec<i16>>, Arc<AtomicU32>) -> Result<(S, u32, Option<String>)>
        + Send
        + 'static,
{
    let (ready_tx, ready_rx) = mpsc::sync_channel::<Result<Option<String>>>(1);
    let handle = thread::spawn(move || -> Result<()> {
        let (tx, rx) = mpsc::channel::<Vec<i16>>();
        let init = (|| -> Result<(S, StreamingWavWriter, Option<String>)> {
            let (stream, sample_rate, note) = open_fn(tx, Arc::clone(&level))?;
            let writer = StreamingWavWriter::create(&wav_path, sample_rate)?;
            Ok((stream, writer, note))
        })();

        let (stream, mut writer, _note) = match init {
            Ok(v) => {
                let note = v.2.clone();
                let _ = ready_tx.send(Ok(note));
                v
            }
            Err(e) => {
                let msg = e.to_string();
                let _ = ready_tx.send(Err(anyhow::anyhow!(msg.clone())));
                level.store(0.0_f32.to_bits(), Ordering::Relaxed);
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
        level.store(0.0_f32.to_bits(), Ordering::Relaxed);
        Ok(())
    });

    match ready_rx.recv() {
        Ok(Ok(note)) => Ok((handle, note)),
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

/// Cross-platform microphone recorder using `cpal`, streaming mono 16-bit PCM to `<session_dir>/mic.wav`.
#[derive(Default)]
pub struct CpalMicRecorder {
    recording: Arc<AtomicBool>,
    stop_flag: Arc<AtomicBool>,
    mic_level: Arc<AtomicU32>,
    worker: Option<JoinHandle<Result<()>>>,
}

impl CpalMicRecorder {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn mic_level(&self) -> f32 {
        f32::from_bits(self.mic_level.load(Ordering::Relaxed))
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
        self.stop_flag.store(false, Ordering::SeqCst);
        self.mic_level.store(0.0_f32.to_bits(), Ordering::Relaxed);
        let (handle, _) = spawn_wav_capture_worker(
            session_dir.join("mic.wav"),
            Arc::clone(&self.stop_flag),
            Arc::clone(&self.mic_level),
            open_mic_stream,
        )?;
        self.worker = Some(handle);
        self.recording.store(true, Ordering::SeqCst);
        Ok(())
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
        self.mic_level.store(0.0_f32.to_bits(), Ordering::Relaxed);
        res
    }

    fn is_recording(&self) -> bool {
        self.recording.load(Ordering::SeqCst)
    }
}

/// Snapshot of live dual-stream recording state and RMS levels.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct DualStreamStatus {
    pub recording: bool,
    pub mic_level: f32,
    pub system_level: f32,
    pub system_audio_active: bool,
    pub system_audio_note: Option<String>,
}

/// Dual-track recorder capturing microphone (`mic.wav`) and OS-appropriate system audio
/// loopback (`system.wav`) with atomic live RMS levels and graceful mic-only fallback.
#[derive(Default)]
pub struct DualStreamRecorder {
    recording: Arc<AtomicBool>,
    stop_flag: Arc<AtomicBool>,
    mic_level: Arc<AtomicU32>,
    system_level: Arc<AtomicU32>,
    system_audio_active: Arc<AtomicBool>,
    system_audio_note: Option<String>,
    mic_worker: Option<JoinHandle<Result<()>>>,
    system_worker: Option<JoinHandle<Result<()>>>,
}

impl DualStreamRecorder {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn mic_level(&self) -> f32 {
        f32::from_bits(self.mic_level.load(Ordering::Relaxed))
    }

    pub fn system_level(&self) -> f32 {
        f32::from_bits(self.system_level.load(Ordering::Relaxed))
    }

    pub fn system_audio_active(&self) -> bool {
        self.system_audio_active.load(Ordering::SeqCst)
    }

    pub fn system_audio_note(&self) -> Option<&str> {
        self.system_audio_note.as_deref()
    }

    pub fn status(&self) -> DualStreamStatus {
        DualStreamStatus {
            recording: self.is_recording(),
            mic_level: self.mic_level(),
            system_level: self.system_level(),
            system_audio_active: self.system_audio_active(),
            system_audio_note: self.system_audio_note.clone(),
        }
    }

    /// Start dual-stream capture using custom stream openers (enables hardware-free unit testing).
    pub fn start_with<FMic, SMic, FSys, SSys>(
        &mut self,
        session_dir: &Path,
        open_mic: FMic,
        open_system: FSys,
    ) -> Result<()>
    where
        FMic: FnOnce(mpsc::Sender<Vec<i16>>, Arc<AtomicU32>) -> Result<(SMic, u32, Option<String>)>
            + Send
            + 'static,
        FSys: FnOnce(mpsc::Sender<Vec<i16>>, Arc<AtomicU32>) -> Result<(SSys, u32, Option<String>)>
            + Send
            + 'static,
    {
        if self.is_recording() {
            bail!("Recording is already in progress");
        }
        self.stop_flag.store(false, Ordering::SeqCst);
        self.mic_level.store(0.0_f32.to_bits(), Ordering::Relaxed);
        self.system_level.store(0.0_f32.to_bits(), Ordering::Relaxed);
        self.system_audio_active.store(false, Ordering::SeqCst);
        self.system_audio_note = None;

        let (mic_handle, _) = spawn_wav_capture_worker(
            session_dir.join("mic.wav"),
            Arc::clone(&self.stop_flag),
            Arc::clone(&self.mic_level),
            open_mic,
        )?;

        match spawn_wav_capture_worker(
            session_dir.join("system.wav"),
            Arc::clone(&self.stop_flag),
            Arc::clone(&self.system_level),
            open_system,
        ) {
            Ok((sys_handle, note)) => {
                self.system_audio_active.store(true, Ordering::SeqCst);
                self.system_audio_note = note;
                self.system_worker = Some(sys_handle);
            }
            Err(err) => {
                self.system_audio_active.store(false, Ordering::SeqCst);
                self.system_audio_note = Some(err.to_string());
                self.system_worker = None;
            }
        }

        self.mic_worker = Some(mic_handle);
        self.recording.store(true, Ordering::SeqCst);
        Ok(())
    }
}

impl Drop for DualStreamRecorder {
    fn drop(&mut self) {
        if self.is_recording() {
            let _ = self.stop();
        }
    }
}

impl AudioCaptureBackend for DualStreamRecorder {
    fn start(&mut self, session_dir: &Path) -> Result<()> {
        self.start_with(session_dir, open_mic_stream, open_system_loopback_stream)
    }

    fn stop(&mut self) -> Result<()> {
        self.stop_flag.store(true, Ordering::SeqCst);
        let mic_res = if let Some(handle) = self.mic_worker.take() {
            handle
                .join()
                .map_err(|_| anyhow::anyhow!("Microphone capture thread panicked"))?
        } else {
            Ok(())
        };
        let sys_res = if let Some(handle) = self.system_worker.take() {
            handle
                .join()
                .map_err(|_| anyhow::anyhow!("System loopback capture thread panicked"))?
        } else {
            Ok(())
        };
        self.recording.store(false, Ordering::SeqCst);
        self.system_audio_active.store(false, Ordering::SeqCst);
        self.mic_level.store(0.0_f32.to_bits(), Ordering::Relaxed);
        self.system_level.store(0.0_f32.to_bits(), Ordering::Relaxed);
        mic_res?;
        sys_res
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

    #[test]
    fn compute_rms_i16_tracks_silence_half_and_full_scale() {
        assert_eq!(compute_rms_i16(&[]), 0.0);
        assert_eq!(compute_rms_i16(&[0, 0, 0, 0]), 0.0);

        let half = compute_rms_i16(&[16_384, -16_384, 16_384, -16_384]);
        assert!((half - 0.5).abs() < 0.001, "expected ~0.5, got {half}");

        let full = compute_rms_i16(&[i16::MIN, 32_767]);
        assert!((0.99..=1.0).contains(&full), "expected ~1.0, got {full}");
    }

    #[test]
    fn loopback_device_name_matchers_cover_linux_and_macos() {
        assert!(is_linux_monitor_device_name("alsa_output.pci-0000_00_1f.3.analog-stereo.monitor"));
        assert!(is_linux_monitor_device_name("Monitor of Built-in Audio Analog Stereo"));
        assert!(!is_linux_monitor_device_name("Built-in Microphone"));

        assert!(is_macos_loopback_device_name("BlackHole 2ch"));
        assert!(is_macos_loopback_device_name("Rogue Amoeba Loopback Audio"));
        assert!(is_macos_loopback_device_name("Soundflower (2ch)"));
        assert!(is_macos_loopback_device_name("MeetRecorder Aggregate Device"));
        assert!(!is_macos_loopback_device_name("MacBook Pro Microphone"));
    }

    #[test]
    fn dual_stream_recorder_writes_both_tracks_and_updates_atomic_levels() {
        let tmp = tempdir().unwrap();
        let session_dir = tmp.path().join("session");
        fs::create_dir_all(&session_dir).unwrap();

        let mut rec = DualStreamRecorder::new();
        rec.start_with(
            &session_dir,
            |tx, lvl| {
                let samples = vec![16_384_i16; 800];
                lvl.store(compute_rms_i16(&samples).to_bits(), Ordering::Relaxed);
                tx.send(samples).unwrap();
                Ok((tx, 16_000, None))
            },
            |tx, lvl| {
                let samples = vec![8_192_i16; 800];
                lvl.store(compute_rms_i16(&samples).to_bits(), Ordering::Relaxed);
                tx.send(samples).unwrap();
                Ok((tx, 16_000, Some("Loopback active".into())))
            },
        )
        .unwrap();

        assert!(rec.is_recording());
        assert!(rec.system_audio_active());
        assert_eq!(rec.system_audio_note(), Some("Loopback active"));
        assert!((rec.mic_level() - 0.5).abs() < 0.01);
        assert!((rec.system_level() - 0.25).abs() < 0.01);

        rec.stop().unwrap();
        assert!(!rec.is_recording());
        assert!(!rec.system_audio_active());
        assert_eq!(rec.mic_level(), 0.0);
        assert_eq!(rec.system_level(), 0.0);

        let (mic_samples, mic_rate) = read_wav_mono(&session_dir.join("mic.wav")).unwrap();
        let (sys_samples, sys_rate) = read_wav_mono(&session_dir.join("system.wav")).unwrap();
        assert_eq!(mic_rate, 16_000);
        assert_eq!(sys_rate, 16_000);
        assert_eq!(mic_samples.len(), 800);
        assert_eq!(sys_samples.len(), 800);
    }

    #[test]
    fn dual_stream_recorder_gracefully_falls_back_to_mic_only_when_loopback_fails() {
        let tmp = tempdir().unwrap();
        let session_dir = tmp.path().join("session_fallback");
        fs::create_dir_all(&session_dir).unwrap();

        let mut rec = DualStreamRecorder::new();
        rec.start_with(
            &session_dir,
            |tx, lvl| {
                let samples = vec![16_384_i16; 400];
                lvl.store(compute_rms_i16(&samples).to_bits(), Ordering::Relaxed);
                tx.send(samples).unwrap();
                Ok((tx, 16_000, None))
            },
            |_tx, _lvl| -> Result<((), u32, Option<String>)> {
                bail!("No loopback device installed")
            },
        )
        .unwrap();

        assert!(rec.is_recording());
        assert!(!rec.system_audio_active());
        assert_eq!(rec.system_level(), 0.0);
        assert!(rec
            .system_audio_note()
            .is_some_and(|n| n.contains("No loopback device installed")));
        assert!((rec.mic_level() - 0.5).abs() < 0.01);

        rec.stop().unwrap();
        assert!(!rec.is_recording());
        assert!(session_dir.join("mic.wav").is_file());
        assert!(!session_dir.join("system.wav").exists());
    }

    #[test]
    fn dual_stream_recorder_errors_when_mic_stream_fails() {
        let tmp = tempdir().unwrap();
        let session_dir = tmp.path().join("session_fail");
        fs::create_dir_all(&session_dir).unwrap();

        let mut rec = DualStreamRecorder::new();
        let err = rec
            .start_with(
                &session_dir,
                |_tx, _lvl| -> Result<((), u32, Option<String>)> {
                    bail!("No default mic")
                },
                |_tx, _lvl| -> Result<((), u32, Option<String>)> {
                    Ok(((), 16_000, None))
                },
            )
            .unwrap_err();
        assert!(err.to_string().contains("No default mic"));
        assert!(!rec.is_recording());
    }
}
