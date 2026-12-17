//! Export a meeting to Markdown or HTML (including chapters and optional chapter filtering).

use anyhow::Result;
use chrono::Local;

use crate::history::{chapters, fmt_ts, transcript_slice, IndexedChapter};
use crate::session::Meeting;

#[derive(Debug, Clone)]
pub struct ExportLine {
    pub at: String,
    pub speaker: String,
    pub text: String,
    pub off_record: bool,
}

#[derive(Debug, Clone)]
pub struct ExportDoc {
    pub title: String,
    pub when: String,
    pub attendees: Vec<String>,
    pub has_summary: bool,
    pub summary: Vec<String>,
    pub chapters: Vec<IndexedChapter>,
    pub decisions: Vec<String>,
    pub action_items: Vec<(bool, String, String)>,
    pub lines: Vec<ExportLine>,
}

pub fn build_export(
    m: &Meeting,
    include_transcript: bool,
    chapter: Option<usize>,
) -> Result<ExportDoc> {
    let start_local = m.meta.started_at.with_timezone(&Local);
    let when = match m.meta.ended_at {
        Some(end) => {
            let end_local = end.with_timezone(&Local);
            format!(
                "{} · {}–{}",
                start_local.format("%Y-%m-%d"),
                start_local.format("%H:%M"),
                end_local.format("%H:%M")
            )
        }
        None => start_local.format("%Y-%m-%d · %H:%M").to_string(),
    };
    let doc_transcript = m.load_transcript().ok();
    let attendees = doc_transcript
        .as_ref()
        .map(|t| t.attendees.clone())
        .unwrap_or_default();

    let chaps = chapters(m);
    let ok_summary = m.summary.as_ref().filter(|s| s.is_ok());
    let summary = ok_summary.map(|s| s.summary.clone()).unwrap_or_default();
    let decisions = ok_summary.map(|s| s.decisions.clone()).unwrap_or_default();
    let action_items = ok_summary
        .map(|s| {
            s.action_items
                .iter()
                .filter(|i| i.include)
                .map(|i| {
                    let meta = [
                        i.mentioned_owner.as_deref(),
                        i.due.as_deref(),
                        i.priority.as_deref(),
                    ]
                    .into_iter()
                    .flatten()
                    .filter(|p| !p.trim().is_empty())
                    .collect::<Vec<_>>()
                    .join(" · ");
                    (i.done, i.title.clone(), meta)
                })
                .collect()
        })
        .unwrap_or_default();

    let lines = if include_transcript {
        if let Some(ch_num) = chapter.filter(|&n| n > 0) {
            transcript_slice(m, None, None, None, Some(ch_num))?
                .into_iter()
                .map(|l| ExportLine {
                    at: l.at,
                    speaker: l.speaker,
                    text: l.text,
                    off_record: false,
                })
                .collect()
        } else if let Some(t) = doc_transcript {
            let ann = m.load_annotations();
            ann.apply(&t.segments)
                .into_iter()
                .zip(t.segments.iter())
                .map(|(s, orig)| ExportLine {
                    at: fmt_ts(s.start),
                    speaker: s.speaker,
                    text: s.text,
                    off_record: ann.is_off_record(orig),
                })
                .collect()
        } else {
            Vec::new()
        }
    } else {
        Vec::new()
    };

    Ok(ExportDoc {
        title: m.title.clone(),
        when,
        attendees,
        has_summary: ok_summary.is_some(),
        summary,
        chapters: chaps,
        decisions,
        action_items,
        lines,
    })
}

pub fn to_markdown(doc: &ExportDoc) -> String {
    let mut out = vec![format!("# {}", doc.title), String::new(), format!("_{}_", doc.when)];
    if !doc.attendees.is_empty() {
        out.push(format!("_Attendees: {}_", doc.attendees.join(", ")));
    }
    if doc.has_summary {
        out.push(String::new());
        out.push("## Summary".to_string());
        out.push(String::new());
        for p in &doc.summary {
            out.push(format!("- {p}"));
        }
        if !doc.chapters.is_empty() {
            out.push(String::new());
            out.push("## Chapters".to_string());
            out.push(String::new());
            for ch in &doc.chapters {
                let span = match (ch.start.is_empty(), ch.end.is_empty()) {
                    (false, false) => format!("[{}–{}] ", ch.start, ch.end),
                    (false, true) => format!("[{}] ", ch.start),
                    _ => String::new(),
                };
                let desc = if ch.summary.is_empty() {
                    String::new()
                } else {
                    format!(" — {}", ch.summary)
                };
                out.push(format!("- {span}**{}**{desc}", ch.title));
            }
        }
        out.push(String::new());
        out.push("## Decisions".to_string());
        out.push(String::new());
        if doc.decisions.is_empty() {
            out.push("None.".to_string());
        } else {
            for d in &doc.decisions {
                out.push(format!("- {d}"));
            }
        }
        out.push(String::new());
        out.push("## Action Items".to_string());
        out.push(String::new());
        if doc.action_items.is_empty() {
            out.push("None.".to_string());
        } else {
            for (done, title, meta) in &doc.action_items {
                let mark = if *done { "x" } else { " " };
                if meta.is_empty() {
                    out.push(format!("- [{mark}] {title}"));
                } else {
                    out.push(format!("- [{mark}] {title} — {meta}"));
                }
            }
        }
    }
    if !doc.lines.is_empty() {
        out.push(String::new());
        out.push("## Transcript".to_string());
        out.push(String::new());
        for l in &doc.lines {
            let note = if l.off_record { " _(off the record)_" } else { "" };
            out.push(format!("**[{}] {}:** {}{note}  ", l.at, l.speaker, l.text));
        }
    }
    let mut s = out.join("\n");
    s.push('\n');
    s
}

fn escape_html(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}

pub fn to_html(doc: &ExportDoc) -> String {
    let mut out = vec![
        format!(
            "<!doctype html><html><head><meta charset='utf-8'><title>{}</title>\
             <style>body{{font-family:-apple-system,Segoe UI,sans-serif;font-size:11pt;line-height:1.5;max-width:44em;margin:2em auto;color:#1d1d1f}}\
             h1{{font-size:18pt;margin:0 0 4pt}}h2{{font-size:13pt;margin:16pt 0 6pt;border-bottom:1px solid #ddd;padding-bottom:2pt}}\
             .meta{{color:#666;font-size:9.5pt}}.ts{{color:#888;font-size:9pt}}.off{{color:#999;font-style:italic}}</style></head><body>",
            escape_html(&doc.title)
        ),
        format!("<h1>{}</h1>", escape_html(&doc.title)),
        format!("<p class='meta'>{}</p>", escape_html(&doc.when)),
    ];
    if !doc.attendees.is_empty() {
        out.push(format!(
            "<p class='meta'>Attendees: {}</p>",
            escape_html(&doc.attendees.join(", "))
        ));
    }
    if doc.has_summary {
        let items: String = doc
            .summary
            .iter()
            .map(|p| format!("<li>{}</li>", escape_html(p)))
            .collect();
        out.push(format!("<h2>Summary</h2><ul>{items}</ul>"));
        if !doc.chapters.is_empty() {
            let ch_items: String = doc
                .chapters
                .iter()
                .map(|c| {
                    let span = if !c.start.is_empty() && !c.end.is_empty() {
                        format!("<span class='ts'>[{}–{}]</span> ", escape_html(&c.start), escape_html(&c.end))
                    } else {
                        String::new()
                    };
                    let desc = if c.summary.is_empty() {
                        String::new()
                    } else {
                        format!(" — {}", escape_html(&c.summary))
                    };
                    format!("<li>{span}<b>{}</b>{desc}</li>", escape_html(&c.title))
                })
                .collect();
            out.push(format!("<h2>Chapters</h2><ul>{ch_items}</ul>"));
        }
    }
    if !doc.lines.is_empty() {
        out.push("<h2>Transcript</h2>".to_string());
        for l in &doc.lines {
            let cls = if l.off_record { "off" } else { "" };
            let note = if l.off_record { " (off the record)" } else { "" };
            out.push(format!(
                "<p class='{cls}'><span class='ts'>[{}]</span> <b>{}:</b> {}{note}</p>",
                escape_html(&l.at),
                escape_html(&l.speaker),
                escape_html(&l.text)
            ));
        }
    }
    out.push("</body></html>".to_string());
    out.join("\n")
}
