//! Opt-in local voiceprint matching & suggestions (`voices.json`), privacy-first:
//! - Biometric embeddings stay strictly local on disk (never sent to any cloud/LLM).
//! - Suggests names only with high cosine similarity (>= 0.78) and clear margin (>= 0.06) over runner-up.
//! - Supports per-speaker rejection, per-person forgetting, and one-click complete wipe.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::Path;

use anyhow::Result;
use serde::{Deserialize, Serialize};

use crate::session::{Annotations, Meeting};

pub const VOICES_FILENAME: &str = "voices.json";
pub const FORGOTTEN_FILENAME: &str = "voices-forgotten.json";
pub const MIN_SIMILARITY: f32 = 0.78;
pub const SINGLE_PERSON_MIN_SIMILARITY: f32 = 0.86;
pub const MIN_MARGIN: f32 = 0.06;

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct SessionVoices {
    #[serde(default = "default_voice_schema")]
    pub schema: u32,
    #[serde(default)]
    pub labels: HashMap<String, Vec<f32>>,
    #[serde(default)]
    pub rejected: HashMap<String, Vec<String>>,
}

fn default_voice_schema() -> u32 {
    1
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct VoiceSuggestion {
    pub labels: Vec<String>,
    pub name: String,
    pub score: f32,
}

pub fn load_voices(session_dir: &Path) -> Option<SessionVoices> {
    let raw = fs::read_to_string(session_dir.join(VOICES_FILENAME)).ok()?;
    serde_json::from_str(&raw).ok()
}

pub fn save_voices(session_dir: &Path, voices: &SessionVoices) -> Result<()> {
    let path = session_dir.join(VOICES_FILENAME);
    let tmp = session_dir.join("voices.json.tmp");
    fs::write(&tmp, serde_json::to_string(voices)?)?;
    fs::rename(&tmp, &path)?;
    Ok(())
}

pub fn load_forgotten(state_dir: &Path) -> HashSet<String> {
    fs::read_to_string(state_dir.join(FORGOTTEN_FILENAME))
        .ok()
        .and_then(|s| serde_json::from_str::<Vec<String>>(&s).ok())
        .map(|v| v.into_iter().collect())
        .unwrap_or_default()
}

pub fn set_forgotten(state_dir: &Path, name: &str, forget: bool) -> Result<()> {
    let mut set = load_forgotten(state_dir);
    if forget {
        set.insert(name.to_string());
    } else {
        set.remove(name);
    }
    fs::create_dir_all(state_dir)?;
    let mut sorted: Vec<String> = set.into_iter().collect();
    sorted.sort();
    fs::write(
        state_dir.join(FORGOTTEN_FILENAME),
        serde_json::to_string_pretty(&sorted)?,
    )?;
    Ok(())
}

/// Remove `voices.json` from all meetings and wipe the forgotten list.
pub fn forget_all(meetings: &[Meeting], state_dir: &Path) -> usize {
    let mut removed = 0;
    for m in meetings {
        let p = m.dir.join(VOICES_FILENAME);
        if p.is_file() && fs::remove_file(&p).is_ok() {
            removed += 1;
        }
    }
    let _ = fs::remove_file(state_dir.join(FORGOTTEN_FILENAME));
    removed
}

pub fn cosine_similarity(a: &[f32], b: &[f32]) -> f32 {
    if a.is_empty() || a.len() != b.len() {
        return 0.0;
    }
    let (mut dot, mut na, mut nb) = (0.0_f32, 0.0_f32, 0.0_f32);
    for (&x, &y) in a.iter().zip(b.iter()) {
        dot += x * y;
        na += x * x;
        nb += y * y;
    }
    let denom = na.sqrt() * nb.sqrt();
    if denom <= 1e-8 {
        0.0
    } else {
        dot / denom
    }
}

fn mean_unit_vector(vecs: &[Vec<f32>]) -> Option<Vec<f32>> {
    let dim = vecs.first()?.len();
    if dim == 0 {
        return None;
    }
    let mut acc = vec![0.0_f32; dim];
    let mut count = 0usize;
    for v in vecs {
        if v.len() == dim {
            for (dst, &src) in acc.iter_mut().zip(v.iter()) {
                *dst += src;
            }
            count += 1;
        }
    }
    if count == 0 {
        return None;
    }
    let norm: f32 = acc.iter().map(|x| x * x).sum::<f32>().sqrt();
    if norm <= 1e-8 {
        return None;
    }
    for x in &mut acc {
        *x /= norm;
    }
    Some(acc)
}

/// Suggest speaker names for unnamed labels in `target_dir` based on previously confirmed speakers.
pub fn suggest_speakers(
    target_dir: &Path,
    all_meetings: &[Meeting],
    forgotten: &HashSet<String>,
) -> Vec<VoiceSuggestion> {
    let Some(target_voices) = load_voices(target_dir) else {
        return Vec::new();
    };
    let target_ann = Annotations::load(target_dir);
    let already_named: HashSet<String> = target_ann
        .speakers
        .values()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();

    // Build centroids per known person from confirmed annotations across other meetings.
    let mut samples_by_person: HashMap<String, Vec<Vec<f32>>> = HashMap::new();
    for m in all_meetings {
        if m.dir == target_dir {
            continue;
        }
        let Some(sv) = load_voices(&m.dir) else {
            continue;
        };
        let ann = Annotations::load(&m.dir);
        for (label, name) in ann.speakers {
            let trimmed = name.trim();
            if trimmed.is_empty() || forgotten.contains(trimmed) {
                continue;
            }
            if let Some(emb) = sv.labels.get(&label) {
                samples_by_person
                    .entry(trimmed.to_string())
                    .or_default()
                    .push(emb.clone());
            }
        }
    }

    let centroids: HashMap<String, Vec<f32>> = samples_by_person
        .into_iter()
        .filter_map(|(name, vecs)| mean_unit_vector(&vecs).map(|c| (name, c)))
        .collect();
    if centroids.is_empty() {
        return Vec::new();
    }
    let min_sim = if centroids.len() == 1 {
        SINGLE_PERSON_MIN_SIMILARITY
    } else {
        MIN_SIMILARITY
    };

    let mut suggestions = Vec::new();
    let mut used_names: HashSet<String> = already_named.clone();

    let mut labels: Vec<String> = target_voices.labels.keys().cloned().collect();
    labels.sort();
    for label in labels {
        if target_ann.speakers.contains_key(&label) {
            continue;
        }
        let Some(emb) = target_voices.labels.get(&label) else {
            continue;
        };
        let rejected = target_voices.rejected.get(&label);
        let mut ranked: Vec<(f32, String)> = centroids
            .iter()
            .map(|(name, c)| (cosine_similarity(emb, c), name.clone()))
            .collect();
        ranked.sort_by(|a, b| b.0.total_cmp(&a.0));

        let Some((best_score, best_name)) = ranked.first() else {
            continue;
        };
        if *best_score < min_sim {
            continue;
        }
        if let Some((second_score, _)) = ranked.get(1) {
            if best_score - second_score < MIN_MARGIN {
                continue;
            }
        }
        // If best match is already assigned to another label in this meeting or rejected, emit nothing.
        if used_names.contains(best_name)
            || rejected.is_some_and(|r| r.iter().any(|x| x == best_name))
        {
            continue;
        }
        used_names.insert(best_name.clone());
        suggestions.push(VoiceSuggestion {
            labels: vec![label],
            name: best_name.clone(),
            score: *best_score,
        });
    }
    suggestions
}
