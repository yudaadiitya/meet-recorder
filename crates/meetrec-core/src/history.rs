//! Read-only meeting library helpers: timestamp parsing, chapters, sliced transcripts,
//! action item board, and High/Medium/Low attention triage.

use anyhow::{bail, Result};
use chrono::{DateTime, Local, NaiveDate, Utc};
use serde::{Deserialize, Serialize};

use crate::session::{Chapter, Meeting};

pub fn fmt_ts(seconds: f64) -> String {
    let total = seconds.max(0.0) as u64;
    let h = total / 3600;
    let m = (total % 3600) / 60;
    let s = total % 60;
    format!("{h:02}:{m:02}:{s:02}")
}

/// Parse `ss`, `mm:ss`, or `hh:mm:ss` into seconds.
pub fn parse_time(input: &str) -> Result<f64> {
    let text = input.trim();
    if text.is_empty() {
        bail!("time value cannot be empty");
    }
    if !text.contains(':') {
        let val: f64 = text
            .parse()
            .map_err(|_| anyhow::anyhow!("invalid time format: {input:?}"))?;
        if !val.is_finite() || val < 0.0 {
            bail!("invalid time format: {input:?}");
        }
        return Ok(val);
    }
    let parts: Vec<&str> = text.split(':').collect();
    if parts.len() != 2 && parts.len() != 3 {
        bail!("invalid time format: {input:?}");
    }
    let mut nums = Vec::with_capacity(parts.len());
    for p in parts {
        if p.is_empty() || !p.chars().all(|c| c.is_ascii_digit()) {
            bail!("invalid time format: {input:?}");
        }
        nums.push(p.parse::<u64>()?);
    }
    if nums.len() == 2 {
        let (mm, ss) = (nums[0], nums[1]);
        if ss >= 60 {
            bail!("seconds out of range (0-59): {input:?}");
        }
        return Ok((mm * 60 + ss) as f64);
    }
    let (hh, mm, ss) = (nums[0], nums[1], nums[2]);
    if mm >= 60 || ss >= 60 {
        bail!("minutes/seconds out of range (0-59): {input:?}");
    }
    Ok((hh * 3600 + mm * 60 + ss) as f64)
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct IndexedChapter {
    pub index: usize,
    pub title: String,
    pub start: String,
    pub end: String,
    pub summary: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TranscriptLine {
    pub at: String,
    pub start: f64,
    pub end: f64,
    pub speaker: String,
    pub text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct MeetingRow {
    pub id: String,
    pub title: String,
    pub date: String,
    pub duration_min: Option<i64>,
    pub app: String,
    pub visibility: Option<String>,
    pub has_summary: bool,
    pub action_items: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ActionItemRow {
    pub id: String,
    pub meeting_id: String,
    pub meeting: String,
    pub date: String,
    pub title: String,
    pub description: String,
    pub owner: Option<String>,
    pub due: Option<String>,
    pub priority: Option<String>,
    pub target: String,
    pub done: bool,
    pub quote: String,
    pub at: String,
    /// Triaged urgency level: `high` | `medium` | `low`
    pub level: String,
}

pub fn meeting_row(m: &Meeting) -> MeetingRow {
    let ok_summary = m.summary.as_ref().filter(|s| s.is_ok());
    let local_dt: DateTime<Local> = m.meta.started_at.with_timezone(&Local);
    MeetingRow {
        id: m.meta.id.clone(),
        title: m.title.clone(),
        date: local_dt.format("%Y-%m-%dT%H:%M").to_string(),
        duration_min: m.duration_min(),
        app: m.meta.app.clone(),
        visibility: m.meta.visibility.clone(),
        has_summary: ok_summary.is_some(),
        action_items: ok_summary
            .map(|s| s.action_items.iter().filter(|i| i.include).count())
            .unwrap_or(0),
    }
}

pub fn chapters(m: &Meeting) -> Vec<IndexedChapter> {
    let Some(summary) = m.summary.as_ref().filter(|s| s.is_ok()) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for Chapter {
        title,
        start,
        end,
        summary,
    } in &summary.chapters
    {
        let (t, st, en, su) = (title.trim(), start.trim(), end.trim(), summary.trim());
        if t.is_empty() && st.is_empty() && en.is_empty() && su.is_empty() {
            continue;
        }
        out.push(IndexedChapter {
            index: out.len() + 1,
            title: t.to_string(),
            start: st.to_string(),
            end: en.to_string(),
            summary: su.to_string(),
        });
    }
    out
}

/// Return annotated transcript lines filtered by time range, speaker, and/or 1-based chapter.
/// Strictly excludes lines marked `off_record`.
pub fn transcript_slice(
    m: &Meeting,
    from_time: Option<&str>,
    to_time: Option<&str>,
    speaker: Option<&str>,
    chapter: Option<usize>,
) -> Result<Vec<TranscriptLine>> {
    let mut from_sec = match from_time.map(str::trim).filter(|s| !s.is_empty()) {
        Some(t) => Some(parse_time(t)?),
        None => None,
    };
    let mut to_sec = match to_time.map(str::trim).filter(|s| !s.is_empty()) {
        Some(t) => Some(parse_time(t)?),
        None => None,
    };
    let mut exclusive_end = false;

    if let Some(ch_num) = chapter.filter(|&n| n > 0) {
        let chaps = chapters(m);
        if ch_num > chaps.len() {
            bail!("Chapter {ch_num} not found");
        }
        let chosen = &chaps[ch_num - 1];
        if !chosen.start.is_empty() {
            let cs = parse_time(&chosen.start)?;
            from_sec = Some(from_sec.map_or(cs, |cur| cur.max(cs)));
        }
        if !chosen.end.is_empty() {
            let ce = parse_time(&chosen.end)?;
            let shares_next = ch_num < chaps.len() && chosen.end == chaps[ch_num].start;
            match to_sec {
                None => {
                    to_sec = Some(ce);
                    exclusive_end = shares_next;
                }
                Some(cur) if ce < cur => {
                    to_sec = Some(ce);
                    exclusive_end = shares_next;
                }
                Some(cur) if (ce - cur).abs() < f64::EPSILON => {
                    exclusive_end = shares_next;
                }
                _ => {}
            }
        }
    }

    let who = speaker.map(|s| s.trim().to_lowercase()).unwrap_or_default();
    let doc = m.load_transcript()?;
    let ann = m.load_annotations();
    let applied = ann.apply(&doc.segments);
    let mut out = Vec::new();

    for (seg, orig) in applied.into_iter().zip(doc.segments.iter()) {
        if ann.is_off_record(orig) {
            continue;
        }
        if let Some(f) = from_sec {
            let s_ref = if f.fract() == 0.0 {
                seg.start.floor()
            } else {
                seg.start
            };
            if s_ref < f {
                continue;
            }
        }
        if let Some(t) = to_sec {
            let s_ref = if t.fract() == 0.0 {
                seg.start.floor()
            } else {
                seg.start
            };
            if (exclusive_end && s_ref >= t) || (!exclusive_end && s_ref > t) {
                continue;
            }
        }
        if !who.is_empty() && !seg.speaker.to_lowercase().contains(&who) {
            continue;
        }
        out.push(TranscriptLine {
            at: fmt_ts(seg.start),
            start: seg.start,
            end: seg.end,
            speaker: seg.speaker,
            text: seg.text,
        });
    }
    Ok(out)
}

pub fn triage_level(priority: Option<&str>, due: Option<&str>, today: NaiveDate) -> String {
    if let Some(due_str) = due {
        if let Ok(d) = NaiveDate::parse_from_str(due_str, "%Y-%m-%d") {
            let delta = (d - today).num_days();
            if delta <= 1 {
                return "high".to_string();
            }
            if delta <= 5 {
                if priority.map(|p| p.eq_ignore_ascii_case("high")).unwrap_or(false) {
                    return "high".to_string();
                }
                return "medium".to_string();
            }
        }
    }
    match priority.map(|p| p.to_lowercase()).as_deref() {
        Some("high") => "high".to_string(),
        Some("medium") => "medium".to_string(),
        Some("low") => "low".to_string(),
        _ => "medium".to_string(),
    }
}

pub fn action_items(
    meetings: &[Meeting],
    owner: Option<&str>,
    include_done: bool,
    now: Option<DateTime<Utc>>,
) -> Vec<ActionItemRow> {
    let today = now
        .unwrap_or_else(Utc::now)
        .with_timezone(&Local)
        .date_naive();
    let who = owner.map(|s| s.trim().to_lowercase()).unwrap_or_default();
    let mut out = Vec::new();
    for m in meetings {
        let Some(summary) = m.summary.as_ref().filter(|s| s.is_ok()) else {
            continue;
        };
        let date = m
            .meta
            .started_at
            .with_timezone(&Local)
            .format("%Y-%m-%d")
            .to_string();
        for item in &summary.action_items {
            if !item.include || (item.done && !include_done) {
                continue;
            }
            if !who.is_empty()
                && !item
                    .mentioned_owner
                    .as_deref()
                    .unwrap_or("")
                    .to_lowercase()
                    .contains(&who)
            {
                continue;
            }
            let level = triage_level(item.priority.as_deref(), item.due.as_deref(), today);
            out.push(ActionItemRow {
                id: item.id.clone(),
                meeting_id: m.meta.id.clone(),
                meeting: m.title.clone(),
                date: date.clone(),
                title: item.title.clone(),
                description: item.description.clone(),
                owner: item.mentioned_owner.clone(),
                due: item.due.clone(),
                priority: item.priority.clone(),
                target: item.target.clone(),
                done: item.done,
                quote: item.evidence.quote.clone(),
                at: item.evidence.at.clone(),
                level,
            });
        }
    }
    out.sort_by(|a, b| {
        (a.due.is_none(), a.due.as_deref().unwrap_or(""), &a.date)
            .cmp(&(b.due.is_none(), b.due.as_deref().unwrap_or(""), &b.date))
    });
    out
}
