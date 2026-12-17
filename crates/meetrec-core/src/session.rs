//! Session folder data contracts (`meta.json`, `transcript.json`, `summary.json`, `annotations.json`).
//! 100% wire-compatible with existing MeetRecorder sessions.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Result;
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SessionMeta {
    #[serde(default = "default_meta_schema")]
    pub schema: u32,
    pub id: String,
    #[serde(default = "default_app")]
    pub app: String,
    #[serde(default)]
    pub visibility: Option<String>,
    #[serde(default = "default_status")]
    pub status: String,
    pub started_at: DateTime<Utc>,
    #[serde(default)]
    pub ended_at: Option<DateTime<Utc>>,
    #[serde(default)]
    pub title: Option<String>,
}

fn default_meta_schema() -> u32 {
    1
}
fn default_app() -> String {
    "manual".to_string()
}
fn default_status() -> String {
    "recorded".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Segment {
    #[serde(default)]
    pub id: Option<usize>,
    pub start: f64,
    pub end: f64,
    pub text: String,
    pub speaker: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TranscriptDoc {
    #[serde(default = "default_transcript_schema")]
    pub schema: String,
    #[serde(default)]
    pub session_id: String,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub attendees: Vec<String>,
    #[serde(default)]
    pub segments: Vec<Segment>,
}

fn default_transcript_schema() -> String {
    "meetrec.transcript.v1".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Chapter {
    pub title: String,
    pub start: String,
    pub end: String,
    #[serde(default)]
    pub summary: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
pub struct Evidence {
    #[serde(default)]
    pub quote: String,
    #[serde(default)]
    pub at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ActionItem {
    #[serde(default)]
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub mentioned_owner: Option<String>,
    #[serde(default)]
    pub due: Option<String>,
    #[serde(default = "default_target")]
    pub target: String,
    #[serde(default)]
    pub priority: Option<String>,
    #[serde(default)]
    pub confidence: f64,
    #[serde(default)]
    pub evidence: Evidence,
    #[serde(default = "default_include")]
    pub include: bool,
    #[serde(default)]
    pub done: bool,
}

fn default_target() -> String {
    "sprint".to_string()
}
fn default_include() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
pub struct SummaryDoc {
    #[serde(default)]
    pub schema: Option<String>,
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub error: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub generated_at: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub summary: Vec<String>,
    #[serde(default)]
    pub summary_at: Option<Vec<String>>,
    #[serde(default)]
    pub chapters: Vec<Chapter>,
    #[serde(default)]
    pub decisions: Vec<String>,
    #[serde(default)]
    pub action_items: Vec<ActionItem>,
}

impl SummaryDoc {
    pub fn is_ok(&self) -> bool {
        self.status == "ok"
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Anchor {
    pub start: f64,
    pub end: f64,
    #[serde(default)]
    pub text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TextEdit {
    pub start: f64,
    pub end: f64,
    #[serde(default)]
    pub original: String,
    pub text: String,
    #[serde(default)]
    pub speaker: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
pub struct Annotations {
    #[serde(default = "default_ann_schema")]
    pub schema: u32,
    #[serde(default)]
    pub speakers: HashMap<String, String>,
    #[serde(default)]
    pub edits: HashMap<String, TextEdit>,
    #[serde(default)]
    pub off_record: Vec<Anchor>,
}

fn default_ann_schema() -> u32 {
    1
}

impl Annotations {
    pub fn load(session_dir: &Path) -> Self {
        let path = session_dir.join("annotations.json");
        fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }

    pub fn save(&self, session_dir: &Path) -> Result<()> {
        let path = session_dir.join("annotations.json");
        let tmp = session_dir.join("annotations.json.tmp");
        let mut copy = self.clone();
        copy.schema = 1;
        fs::write(&tmp, serde_json::to_string_pretty(&copy)?)?;
        fs::rename(&tmp, &path)?;
        Ok(())
    }

    /// True if `seg` overlaps any `off_record` anchor (matches Python `annotations.is_off_record`).
    pub fn is_off_record(&self, seg: &Segment) -> bool {
        self.off_record.iter().any(|a| {
            let tol = 0.25;
            (seg.start - a.start).abs() <= tol && (seg.end - a.end).abs() <= tol
        })
    }

    /// Apply speaker renames and text edits to segments (preserving indices so `off_record` matches original).
    pub fn apply(&self, segments: &[Segment]) -> Vec<Segment> {
        segments
            .iter()
            .enumerate()
            .map(|(idx, seg)| {
                let mut out = seg.clone();
                if let Some(edit) = self.edits.get(&idx.to_string()) {
                    if (edit.start - seg.start).abs() <= 0.5 && (edit.end - seg.end).abs() <= 0.5 {
                        out.text = edit.text.clone();
                        if let Some(sp) = &edit.speaker {
                            out.speaker = sp.clone();
                        }
                    }
                }
                if let Some(renamed) = self.speakers.get(&out.speaker) {
                    if !renamed.trim().is_empty() {
                        out.speaker = renamed.clone();
                    }
                }
                out
            })
            .collect()
    }
}

#[derive(Debug, Clone)]
pub struct Meeting {
    pub dir: PathBuf,
    pub meta: SessionMeta,
    pub title: String,
    pub summary: Option<SummaryDoc>,
}

impl Meeting {
    pub fn is_private(&self) -> bool {
        self.meta.visibility.as_deref() == Some("privat")
    }

    pub fn duration_min(&self) -> Option<i64> {
        self.meta
            .ended_at
            .map(|end| ((end - self.meta.started_at).num_seconds() as f64 / 60.0).round() as i64)
    }

    pub fn load_transcript(&self) -> Result<TranscriptDoc> {
        let raw = fs::read_to_string(self.dir.join("transcript.json"))?;
        Ok(serde_json::from_str(&raw)?)
    }

    pub fn load_annotations(&self) -> Annotations {
        Annotations::load(&self.dir)
    }
}

pub fn load_meta(session_dir: &Path) -> Result<SessionMeta> {
    let raw = fs::read_to_string(session_dir.join("meta.json"))?;
    Ok(serde_json::from_str(&raw)?)
}

pub fn load_summary(session_dir: &Path) -> Option<SummaryDoc> {
    let raw = fs::read_to_string(session_dir.join("summary.json")).ok()?;
    serde_json::from_str(&raw).ok()
}

pub fn save_summary(session_dir: &Path, summary: &SummaryDoc) -> Result<()> {
    let path = session_dir.join("summary.json");
    let tmp = session_dir.join("summary.json.tmp");
    fs::write(&tmp, serde_json::to_string_pretty(summary)?)?;
    fs::rename(&tmp, &path)?;
    Ok(())
}

/// Scan recorded session folders across all roots (newest first).
pub fn scan_meetings(
    roots: &[PathBuf],
    days: Option<i64>,
    include_private: bool,
    now: Option<DateTime<Utc>>,
) -> Vec<Meeting> {
    let now_utc = now.unwrap_or_else(Utc::now);
    let since = days.map(|d| now_utc - chrono::Duration::days(d));
    let mut seen_ids = std::collections::HashSet::new();
    let mut out = Vec::new();

    for root in roots {
        let Ok(entries) = fs::read_dir(root) else {
            continue;
        };
        for entry in entries.flatten() {
            let dir = entry.path();
            if !dir.is_dir() || !dir.join("transcript.json").is_file() {
                continue;
            }
            let Ok(meta) = load_meta(&dir) else {
                continue;
            };
            if meta.status != "recorded" {
                continue;
            }
            if let Some(cutoff) = since {
                if meta.started_at < cutoff {
                    continue;
                }
            }
            if meta.visibility.as_deref() == Some("privat") && !include_private {
                continue;
            }
            if !seen_ids.insert(meta.id.clone()) {
                continue;
            }
            let summary = load_summary(&dir);
            let transcript_title = fs::read_to_string(dir.join("transcript.json"))
                .ok()
                .and_then(|s| serde_json::from_str::<serde_json::Value>(&s).ok())
                .and_then(|v| v.get("title").and_then(|t| t.as_str()).map(str::to_string))
                .filter(|s| !s.trim().is_empty());
            let summary_title = summary
                .as_ref()
                .and_then(|s| s.title.clone())
                .filter(|s| !s.trim().is_empty());
            let title = transcript_title
                .or(summary_title)
                .or_else(|| meta.title.clone().filter(|s| !s.trim().is_empty()))
                .unwrap_or_else(|| meta.id.clone());
            out.push(Meeting {
                dir,
                meta,
                title,
                summary,
            });
        }
    }
    out.sort_by(|a, b| b.meta.started_at.cmp(&a.meta.started_at));
    out
}
