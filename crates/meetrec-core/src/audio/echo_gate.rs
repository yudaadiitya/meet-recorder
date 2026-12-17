//! Acoustic echo gate (laptop speaker bleed suppression) and Whisper text noise/loop cleaner.

use std::sync::LazyLock;

use regex::Regex;

static ANNOTATION_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^\s*[\[(].*[\])]\s*$").unwrap());
static HALLUCINATION_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?i)^\W*(terima kasih (telah|sudah|atas) (menonton|menyaksikan)|jangan lupa (like|subscribe)|sampai jumpa (di|pada) video|subtitle(s)? (by|oleh)|thanks for watching|thank you for watching)",
    )
    .unwrap()
});

pub fn is_noise_text(text: &str) -> bool {
    let t = text.trim();
    t.is_empty() || ANNOTATION_RE.is_match(t) || HALLUCINATION_RE.is_match(t)
}

/// Collapse Whisper infinite-loop runs ("hai hai hai ... x22") down to `keep` copies.
pub fn collapse_repeats(text: &str, min_run: usize, keep: usize) -> String {
    let words: Vec<&str> = text.split_whitespace().collect();
    let key = |w: &str| -> String {
        w.chars()
            .filter(|c| c.is_alphanumeric())
            .flat_map(char::to_lowercase)
            .collect()
    };
    let mut out = Vec::with_capacity(words.len());
    let mut i = 0;
    while i < words.len() {
        let k = key(words[i]);
        let mut j = i;
        while j + 1 < words.len() && !k.is_empty() && key(words[j + 1]) == k {
            j += 1;
        }
        let run_len = j - i + 1;
        if run_len < min_run {
            out.extend_from_slice(&words[i..=j]);
        } else {
            out.extend_from_slice(&words[i..i + keep.min(run_len)]);
        }
        i = j + 1;
    }
    out.join(" ")
}

fn frame_rms(frame: &[f32]) -> f32 {
    if frame.is_empty() {
        return 0.0;
    }
    let sum_sq: f32 = frame.iter().map(|&x| x * x).sum();
    (sum_sq / frame.len() as f32).sqrt()
}

/// Mute mic frames that do not rise `margin_db` above estimated speaker bleed from the system track.
/// Uses 20 ms frames with a small coupling estimate. Returns `(gated_mic, muted_frames_fraction)`.
pub fn apply_echo_gate(
    mic: &[f32],
    system: &[f32],
    sample_rate: u32,
    margin_db: f32,
) -> (Vec<f32>, f32) {
    let frame_len = ((sample_rate as usize) / 50).max(1); // 20 ms
    let total_frames = mic.len().div_ceil(frame_len);
    if total_frames == 0 {
        return (Vec::new(), 0.0);
    }

    // Estimate coupling ratio (mic / system) during frames where system audio is clearly active
    // and mic is likely dominated by bleed (lower quartile of mic/sys ratios).
    let mut ratios: Vec<f32> = Vec::new();
    for f in 0..total_frames {
        let start = f * frame_len;
        let end = (start + frame_len).min(mic.len());
        let sys_end = end.min(system.len());
        if start >= sys_end {
            continue;
        }
        let sys_rms = frame_rms(&system[start..sys_end]);
        if sys_rms > 0.015 {
            let mic_rms = frame_rms(&mic[start..end]);
            if mic_rms > 1e-5 {
                ratios.push((mic_rms / sys_rms).min(2.0));
            }
        }
    }
    let coupling = if ratios.len() >= 10 {
        ratios.sort_by(|a, b| a.total_cmp(b));
        ratios[ratios.len() / 4].clamp(0.05, 1.5)
    } else {
        0.35
    };

    let linear_margin = 10.0_f32.powf(margin_db / 20.0);
    let mut out = mic.to_vec();
    let mut muted = 0usize;

    for f in 0..total_frames {
        let start = f * frame_len;
        let end = (start + frame_len).min(mic.len());
        let sys_end = end.min(system.len());
        if start >= sys_end {
            continue;
        }
        let sys_rms = frame_rms(&system[start..sys_end]);
        if sys_rms < 0.008 {
            continue;
        }
        let mic_rms = frame_rms(&mic[start..end]);
        let predicted_echo = sys_rms * coupling;
        if mic_rms < predicted_echo * linear_margin {
            for sample in &mut out[start..end] {
                *sample = 0.0;
            }
            muted += 1;
        }
    }
    (out, muted as f32 / total_frames as f32)
}
