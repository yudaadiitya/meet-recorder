//! Cross-meeting Q&A ("Ask AI") and follow-up message drafter ("Draft follow-up").
//! Respects `off_record`, `privat` visibility isolation, and sensitive-data redaction.

use std::collections::HashSet;
use std::path::Path;

use chrono::Local;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::llm::{structured_call, EngineConfig};
use crate::redact::Redactor;
use crate::search::search_meetings;
use crate::session::{load_summary, Meeting};

const MAX_CONTEXT_CHARS: usize = 60_000;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AskSource {
    pub meeting_id: String,
    pub note: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AskResult {
    pub ok: bool,
    pub status: String,
    pub answer: String,
    pub sources: Vec<AskSource>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DraftResult {
    pub ok: bool,
    pub status: String,
    pub message: String,
    pub owner: Option<String>,
    pub error: Option<String>,
}

#[allow(clippy::too_many_arguments)]
pub fn ask(
    meetings: &[Meeting],
    question: &str,
    engine: &EngineConfig,
    user_name: &str,
    state_dir: Option<&Path>,
    include_private: bool,
    redact: bool,
    secret_words: Vec<String>,
    language: &str,
) -> AskResult {
    let allowed: Vec<Meeting> = meetings
        .iter()
        .filter(|m| include_private || !m.is_private())
        .take(40)
        .cloned()
        .collect();
    if allowed.is_empty() {
        return AskResult {
            ok: true,
            status: "ok".into(),
            answer: "No meetings with transcripts found in this range.".into(),
            sources: Vec::new(),
            error: None,
        };
    }

    let mut blocks = Vec::new();
    for m in &allowed {
        let date = m
            .meta
            .started_at
            .with_timezone(&Local)
            .format("%Y-%m-%d")
            .to_string();
        let mut lines = vec![format!("## {} (id={}, {})", m.title, m.meta.id, date)];
        if let Some(s) = m.summary.as_ref().filter(|s| s.is_ok()) {
            for p in &s.summary {
                lines.push(format!("- {p}"));
            }
            for d in &s.decisions {
                lines.push(format!("- Decision: {d}"));
            }
            for item in s.action_items.iter().filter(|i| i.include) {
                lines.push(format!(
                    "- Action [{}]: {} (owner: {}, due: {})",
                    if item.done { "done" } else { "open" },
                    item.title,
                    item.mentioned_owner.as_deref().unwrap_or("-"),
                    item.due.as_deref().unwrap_or("-")
                ));
            }
        }
        blocks.push(lines.join("\n"));
    }
    let mut context = blocks.join("\n\n");

    if let Ok(hits) = search_meetings(&allowed, question, 12, state_dir, include_private) {
        let quotes: Vec<String> = hits
            .into_iter()
            .filter(|h| h.kind == "transkrip")
            .map(|h| {
                format!(
                    "- {} (id={}, {}) [{}] {}: {}",
                    h.title,
                    h.meeting_id,
                    h.date,
                    h.at.as_deref().unwrap_or("00:00:00"),
                    h.speaker.as_deref().unwrap_or("Speaker"),
                    h.text
                )
            })
            .collect();
        if !quotes.is_empty() {
            context.push_str("\n\n## Matching Transcript Excerpts\n");
            context.push_str(&quotes.join("\n"));
        }
    }
    if context.len() > MAX_CONTEXT_CHARS {
        context.truncate(MAX_CONTEXT_CHARS);
    }

    let mut prompt = format!("Question: {question}\n\nMeeting Data:\n{context}");
    let mut redactor = if redact {
        Some(Redactor::new(secret_words))
    } else {
        None
    };
    if let Some(ref mut r) = redactor {
        prompt = r.redact(&prompt);
    }

    let mut system = format!(
        "You are a concise meeting assistant for {user_name}. Answer ONLY from the meeting data below. \
         Cite meeting titles and dates. Do not fabricate facts. Return JSON with `answer` (string) and `sources` ([{{meeting_id, note}}])."
    );
    if language == "id" {
        system.push_str(" Reply in Indonesian.");
    } else {
        system.push_str(" Reply in English.");
    }
    if redactor.as_ref().is_some_and(|r| r.total_redacted() > 0) {
        system.push_str(" Keep bracketed redaction tokens like [EMAIL_1] verbatim.");
    }

    let schema = json!({
        "type": "object",
        "required": ["answer", "sources"],
        "properties": {
            "answer": {"type": "string"},
            "sources": {
                "type": "array",
                "items": {
                    "type": "object",
                    "required": ["meeting_id", "note"],
                    "properties": {
                        "meeting_id": {"type": "string"},
                        "note": {"type": "string"}
                    }
                }
            }
        }
    });

    let reply = structured_call(engine, &system, &prompt, &schema);
    if reply.status != "ok" {
        return AskResult {
            ok: false,
            status: reply.status,
            answer: String::new(),
            sources: Vec::new(),
            error: reply.error,
        };
    }

    let mut val = reply.data.unwrap_or_else(|| json!({}));
    if let Some(ref r) = redactor {
        val = r.restore_value(val);
    }
    let valid_ids: HashSet<&str> = allowed.iter().map(|m| m.meta.id.as_str()).collect();
    let answer = val
        .get("answer")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let sources = val
        .get("sources")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|s| {
                    let mid = s.get("meeting_id")?.as_str()?;
                    if !valid_ids.contains(mid) {
                        return None;
                    }
                    Some(AskSource {
                        meeting_id: mid.to_string(),
                        note: s.get("note").and_then(Value::as_str).unwrap_or("").to_string(),
                    })
                })
                .collect()
        })
        .unwrap_or_default();

    AskResult {
        ok: true,
        status: "ok".into(),
        answer,
        sources,
        error: None,
    }
}

#[allow(clippy::too_many_arguments)]
pub fn draft_followup(
    session_dir: &Path,
    item_id: &str,
    engine: &EngineConfig,
    user_name: &str,
    previous: Option<&str>,
    redact: bool,
    secret_words: Vec<String>,
    language: &str,
) -> DraftResult {
    let Some(summary) = load_summary(session_dir).filter(|s| s.is_ok()) else {
        return DraftResult {
            ok: false,
            status: "failed".into(),
            message: String::new(),
            owner: None,
            error: Some("Summary not available for this meeting".into()),
        };
    };
    let Some(item) = summary.action_items.iter().find(|i| i.id == item_id) else {
        return DraftResult {
            ok: false,
            status: "failed".into(),
            message: String::new(),
            owner: None,
            error: Some(format!("Action item {item_id} not found")),
        };
    };

    let owner = item.mentioned_owner.clone();
    let mut prompt = format!(
        "Meeting: {}\nTask: {}\nDescription: {}\nOwner: {}\nDue: {}\nQuote: {}",
        summary.title.as_deref().unwrap_or("Meeting"),
        item.title,
        item.description,
        owner.as_deref().unwrap_or("teammate"),
        item.due.as_deref().unwrap_or("-"),
        item.evidence.quote
    );
    if let Some(prev) = previous.filter(|s| !s.trim().is_empty()) {
        prompt.push_str(&format!("\nPrevious draft (rewrite differently): {prev}"));
    }

    let mut redactor = if redact {
        Some(Redactor::new(secret_words))
    } else {
        None
    };
    if let Some(ref mut r) = redactor {
        prompt = r.redact(&prompt);
    }

    let lang_label = if language == "id" {
        "Indonesian"
    } else {
        "English"
    };
    let system = format!(
        "Help {user_name} draft a polite, direct 2-3 sentence work-chat follow-up message in {lang_label}. \
         No emojis, no signature. Return JSON `{{\"message\": \"...\"}}`."
    );
    let schema = json!({
        "type": "object",
        "required": ["message"],
        "properties": {"message": {"type": "string"}}
    });
    let reply = structured_call(engine, &system, &prompt, &schema);
    if reply.status != "ok" {
        return DraftResult {
            ok: false,
            status: reply.status,
            message: String::new(),
            owner,
            error: reply.error,
        };
    }
    let mut val = reply.data.unwrap_or_else(|| json!({}));
    if let Some(ref r) = redactor {
        val = r.restore_value(val);
    }
    let message = val
        .get("message")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    DraftResult {
        ok: true,
        status: "ok".into(),
        message,
        owner,
        error: None,
    }
}
