//! Meeting summarization: chapters, summary points with timestamps, decisions, and action items.
//! Enforces `off_record` exclusion, sensitive-data redaction + restoration, and strict chapter validation.

use std::path::Path;

use anyhow::Result;
use chrono::Utc;
use serde_json::{json, Value};

use crate::history::{fmt_ts, parse_time};
use crate::llm::{structured_call, EngineConfig};
use crate::redact::Redactor;
use crate::session::{
    load_meta, save_summary, ActionItem, Annotations, Chapter, Evidence, SummaryDoc, TranscriptDoc,
};

pub fn summary_schema() -> Value {
    json!({
        "type": "object",
        "required": ["title", "summary", "summary_at", "chapters", "decisions", "action_items"],
        "properties": {
            "title": {"type": "string"},
            "summary": {"type": "array", "items": {"type": "string"}},
            "summary_at": {"type": "array", "items": {"type": "string"}},
            "chapters": {
                "type": "array",
                "items": {
                    "type": "object",
                    "required": ["title", "start", "end", "summary"],
                    "properties": {
                        "title": {"type": "string"},
                        "start": {"type": "string"},
                        "end": {"type": "string"},
                        "summary": {"type": "string"}
                    }
                }
            },
            "decisions": {"type": "array", "items": {"type": "string"}},
            "action_items": {
                "type": "array",
                "items": {
                    "type": "object",
                    "required": ["id", "title", "description", "mentioned_owner", "due", "target", "priority", "confidence", "evidence"],
                    "properties": {
                        "id": {"type": "string"},
                        "title": {"type": "string"},
                        "description": {"type": "string"},
                        "mentioned_owner": {"type": ["string", "null"]},
                        "due": {"type": ["string", "null"]},
                        "target": {"enum": ["sprint", "pribadi"]},
                        "priority": {"enum": ["High", "Medium", "Low", null]},
                        "confidence": {"type": "number"},
                        "evidence": {
                            "type": "object",
                            "required": ["quote", "at"],
                            "properties": {
                                "quote": {"type": "string"},
                                "at": {"type": "string"}
                            }
                        }
                    }
                }
            }
        }
    })
}

fn valid_hhmmss(s: &str) -> Option<f64> {
    if s.len() != 8 || &s[2..3] != ":" || &s[5..6] != ":" {
        return None;
    }
    parse_time(s).ok()
}

pub fn validate_chapters(raw: Option<&Value>) -> Vec<Chapter> {
    let Some(arr) = raw.and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in arr {
        let Some(obj) = item.as_object() else {
            continue;
        };
        let title = obj
            .get("title")
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or("");
        let start = obj.get("start").and_then(Value::as_str).unwrap_or("");
        let end = obj.get("end").and_then(Value::as_str).unwrap_or("");
        let summary = obj
            .get("summary")
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or("");
        if let (Some(st), Some(en)) = (valid_hhmmss(start), valid_hhmmss(end)) {
            if !title.is_empty() && en >= st {
                out.push(Chapter {
                    title: title.to_string(),
                    start: start.to_string(),
                    end: end.to_string(),
                    summary: summary.to_string(),
                });
            }
        }
    }
    out
}

pub fn build_summary_system_prompt(
    user_name: &str,
    language: &str,
    has_redactions: bool,
    template_instructions: Option<&str>,
) -> String {
    let mut system = format!(
        "You summarize work meetings from an automatic transcript. \"{user_name}\" is the recording owner (\"Saya\" or \"You\").\n\
         Fill all JSON fields accurately without inventing facts:\n\
         - title: concise title (<= 8 words).\n\
         - summary: 3-7 concise bullet points.\n\
         - summary_at: matching HH:MM:SS timestamps for each summary bullet.\n\
         - chapters: 2-6 chronological topic chapters with title, start (HH:MM:SS), end (HH:MM:SS), and 1-sentence summary.\n\
         - decisions: concrete agreed decisions.\n\
         - action_items: concrete commitments only (with id A1..An, mentioned_owner, due YYYY-MM-DD or null, target sprint|pribadi, priority High|Medium|Low|null, confidence 0..1, evidence quote + HH:MM:SS)."
    );
    if language == "id" {
        system.push_str("\nWrite every field in natural Indonesian.");
    } else {
        system.push_str("\nWrite every field in clear English.");
    }
    if has_redactions {
        system.push_str("\nPreserve bracketed redaction tokens like [EMAIL_1] or [RAHASIA_1] verbatim.");
    }
    if let Some(inst) = template_instructions.map(str::trim).filter(|s| !s.is_empty()) {
        system.push_str("\n\nAdditional template instructions:\n");
        system.push_str(inst);
    }
    system
}

pub fn summarize_session(
    session_dir: &Path,
    engine: &EngineConfig,
    user_name: &str,
    redact: bool,
    secret_words: Vec<String>,
    language: &str,
) -> Result<SummaryDoc> {
    summarize_session_with_template(
        session_dir,
        engine,
        user_name,
        redact,
        secret_words,
        language,
        None,
    )
}

pub fn summarize_session_with_template(
    session_dir: &Path,
    engine: &EngineConfig,
    user_name: &str,
    redact: bool,
    secret_words: Vec<String>,
    language: &str,
    template_instructions: Option<&str>,
) -> Result<SummaryDoc> {
    let meta = load_meta(session_dir)?;
    let raw_transcript: TranscriptDoc =
        serde_json::from_str(&std::fs::read_to_string(session_dir.join("transcript.json"))?)?;
    let ann = Annotations::load(session_dir);
    let applied = ann.apply(&raw_transcript.segments);

    let mut prompt_lines = vec![
        format!(
            "Title: {}",
            raw_transcript.title.as_deref().unwrap_or(&meta.id)
        ),
        format!("Date: {}", meta.started_at.format("%Y-%m-%d")),
        format!(
            "Attendees: {}",
            if raw_transcript.attendees.is_empty() {
                "-".to_string()
            } else {
                raw_transcript.attendees.join(", ")
            }
        ),
        String::new(),
        "Transcript:".to_string(),
    ];
    for (seg, orig) in applied.iter().zip(raw_transcript.segments.iter()) {
        if ann.is_off_record(orig) {
            continue;
        }
        prompt_lines.push(format!("[{}] {}: {}", fmt_ts(seg.start), seg.speaker, seg.text));
    }
    let mut prompt = prompt_lines.join("\n");
    let mut redactor = if redact {
        Some(Redactor::new(secret_words))
    } else {
        None
    };
    if let Some(ref mut r) = redactor {
        prompt = r.redact(&prompt);
    }

    let system = build_summary_system_prompt(
        user_name,
        language,
        redactor.as_ref().is_some_and(|r| r.total_redacted() > 0),
        template_instructions,
    );

    let reply = structured_call(engine, &system, &prompt, &summary_schema());
    let now_iso = Utc::now().to_rfc3339();
    if reply.status != "ok" {
        let doc = SummaryDoc {
            schema: Some("meetrec.summary.v1".to_string()),
            status: reply.status,
            error: reply.error,
            model: Some(engine.model_label().to_string()),
            generated_at: Some(now_iso),
            ..Default::default()
        };
        save_summary(session_dir, &doc)?;
        return Ok(doc);
    }

    let mut val = reply.data.unwrap_or_else(|| json!({}));
    if let Some(ref r) = redactor {
        val = r.restore_value(val);
    }

    let summary: Vec<String> = val
        .get("summary")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();
    let summary_at: Option<Vec<String>> = val
        .get("summary_at")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect::<Vec<_>>()
        })
        .filter(|at| at.len() == summary.len() && at.iter().all(|s| valid_hhmmss(s).is_some()));
    let chapters = validate_chapters(val.get("chapters"));
    let decisions: Vec<String> = val
        .get("decisions")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();
    let action_items: Vec<ActionItem> = val
        .get("action_items")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .enumerate()
                .filter_map(|(i, item)| {
                    let title = item.get("title")?.as_str()?.to_string();
                    Some(ActionItem {
                        id: item
                            .get("id")
                            .and_then(Value::as_str)
                            .unwrap_or(&format!("A{}", i + 1))
                            .to_string(),
                        title,
                        description: item
                            .get("description")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_string(),
                        mentioned_owner: item
                            .get("mentioned_owner")
                            .and_then(Value::as_str)
                            .map(str::to_string),
                        due: item.get("due").and_then(Value::as_str).map(str::to_string),
                        target: item
                            .get("target")
                            .and_then(Value::as_str)
                            .unwrap_or("sprint")
                            .to_string(),
                        priority: item
                            .get("priority")
                            .and_then(Value::as_str)
                            .map(str::to_string),
                        confidence: item
                            .get("confidence")
                            .and_then(Value::as_f64)
                            .unwrap_or(0.8),
                        evidence: Evidence {
                            quote: item
                                .pointer("/evidence/quote")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .to_string(),
                            at: item
                                .pointer("/evidence/at")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .to_string(),
                        },
                        include: true,
                        done: false,
                    })
                })
                .collect()
        })
        .unwrap_or_default();

    let doc = SummaryDoc {
        schema: Some("meetrec.summary.v1".to_string()),
        status: "ok".to_string(),
        error: None,
        model: Some(engine.model_label().to_string()),
        generated_at: Some(now_iso),
        title: val.get("title").and_then(Value::as_str).map(str::to_string),
        summary,
        summary_at,
        chapters,
        decisions,
        action_items,
    };
    save_summary(session_dir, &doc)?;
    Ok(doc)
}

#[cfg(test)]
mod tests {
    use super::build_summary_system_prompt;

    #[test]
    fn template_instructions_appended_when_non_empty() {
        let base = build_summary_system_prompt("Yuda", "en", false, None);
        assert!(!base.contains("Additional template instructions:"));

        let blank = build_summary_system_prompt("Yuda", "en", false, Some("   "));
        assert_eq!(base, blank);

        let with_tpl = build_summary_system_prompt(
            "Yuda",
            "id",
            true,
            Some("- Fokus pada blocker dan owner."),
        );
        assert!(with_tpl.contains("natural Indonesian"));
        assert!(with_tpl.contains("Preserve bracketed redaction tokens"));
        assert!(with_tpl.contains("Additional template instructions:\n- Fokus pada blocker dan owner."));
    }
}
