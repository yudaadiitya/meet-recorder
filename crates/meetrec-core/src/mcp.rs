//! Pure-Rust read-only Model Context Protocol (MCP) server over stdio (JSON-RPC 2.0).
//! Exposes: `list_meetings`, `get_meeting`, `get_transcript`, `get_chapters`, `search_meetings`, `list_action_items`.

use std::io::{BufRead, Write};
use std::path::Path;

use anyhow::Result;
use serde_json::{json, Value};

use crate::history::{action_items, chapters, meeting_row, transcript_slice};
use crate::search::search_meetings;
use crate::session::{scan_meetings, Meeting};
use crate::settings::Settings;

pub fn tools_manifest() -> Value {
    json!([
        {
            "name": "list_meetings",
            "description": "List recorded meetings newest first (id, title, date, duration, action item count).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "days": {"type": "integer", "default": 30},
                    "query": {"type": "string", "default": ""},
                    "limit": {"type": "integer", "default": 50}
                }
            }
        },
        {
            "name": "get_meeting",
            "description": "Get summary, chapters, decisions, and action items for one meeting; optionally include full transcript.",
            "inputSchema": {
                "type": "object",
                "required": ["meeting_id"],
                "properties": {
                    "meeting_id": {"type": "string"},
                    "include_transcript": {"type": "boolean", "default": false}
                }
            }
        },
        {
            "name": "get_transcript",
            "description": "Read a filtered slice of one meeting's transcript by time range (ss/mm:ss/hh:mm:ss), speaker, or 1-based chapter.",
            "inputSchema": {
                "type": "object",
                "required": ["meeting_id"],
                "properties": {
                    "meeting_id": {"type": "string"},
                    "from_time": {"type": "string", "default": ""},
                    "to_time": {"type": "string", "default": ""},
                    "speaker": {"type": "string", "default": ""},
                    "chapter": {"type": "integer", "default": 0}
                }
            }
        },
        {
            "name": "get_chapters",
            "description": "List chronological topic chapters with start/end timestamps for one meeting.",
            "inputSchema": {
                "type": "object",
                "required": ["meeting_id"],
                "properties": {
                    "meeting_id": {"type": "string"}
                }
            }
        },
        {
            "name": "search_meetings",
            "description": "BM25-ranked prefix + typo-tolerant search across transcripts, summaries, chapters, and action items.",
            "inputSchema": {
                "type": "object",
                "required": ["query"],
                "properties": {
                    "query": {"type": "string"},
                    "days": {"type": "integer", "default": 90},
                    "limit": {"type": "integer", "default": 30}
                }
            }
        },
        {
            "name": "list_action_items",
            "description": "List action items across recent meetings ordered by due date.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "days": {"type": "integer", "default": 14},
                    "owner": {"type": "string", "default": ""},
                    "include_done": {"type": "boolean", "default": false}
                }
            }
        }
    ])
}

pub fn call_tool(
    name: &str,
    args: &Value,
    state_dir: &Path,
    settings: &Settings,
    include_private: bool,
) -> Value {
    let roots = settings.session_roots(state_dir);
    let find_all = |days: Option<i64>| scan_meetings(&roots, days, include_private, None);

    match name {
        "list_meetings" => {
            let days = args.get("days").and_then(Value::as_i64).or(Some(30));
            let query = args.get("query").and_then(Value::as_str).unwrap_or("").trim().to_lowercase();
            let limit = args.get("limit").and_then(Value::as_u64).unwrap_or(50) as usize;
            let rows: Vec<_> = find_all(days)
                .iter()
                .map(meeting_row)
                .filter(|r| query.is_empty() || r.title.to_lowercase().contains(&query))
                .take(limit)
                .collect();
            json!(rows)
        }
        "get_meeting" => {
            let mid = args.get("meeting_id").and_then(Value::as_str).unwrap_or("");
            let include_tx = args.get("include_transcript").and_then(Value::as_bool).unwrap_or(false);
            let meetings = find_all(None);
            let Some(m) = meetings.iter().find(|m| m.meta.id == mid) else {
                return json!({"error": format!("meeting {mid} not found")});
            };
            meeting_detail_json(m, include_tx)
        }
        "get_transcript" => {
            let mid = args.get("meeting_id").and_then(Value::as_str).unwrap_or("");
            let from_t = args.get("from_time").and_then(Value::as_str);
            let to_t = args.get("to_time").and_then(Value::as_str);
            let speaker = args.get("speaker").and_then(Value::as_str);
            let chapter = args.get("chapter").and_then(Value::as_u64).map(|n| n as usize);
            let meetings = find_all(None);
            let Some(m) = meetings.iter().find(|m| m.meta.id == mid) else {
                return json!({"error": format!("meeting {mid} not found")});
            };
            match transcript_slice(m, from_t, to_t, speaker, chapter) {
                Ok(lines) => json!({
                    "meeting_id": m.meta.id,
                    "title": m.title,
                    "count": lines.len(),
                    "lines": lines
                }),
                Err(e) => json!({"error": e.to_string()}),
            }
        }
        "get_chapters" => {
            let mid = args.get("meeting_id").and_then(Value::as_str).unwrap_or("");
            let meetings = find_all(None);
            let Some(m) = meetings.iter().find(|m| m.meta.id == mid) else {
                return json!({"error": format!("meeting {mid} not found")});
            };
            json!({
                "meeting_id": m.meta.id,
                "title": m.title,
                "chapters": chapters(m)
            })
        }
        "search_meetings" => {
            let query = args.get("query").and_then(Value::as_str).unwrap_or("");
            let days = args.get("days").and_then(Value::as_i64).or(Some(90));
            let limit = args.get("limit").and_then(Value::as_u64).unwrap_or(30) as usize;
            let meetings = find_all(days);
            match search_meetings(&meetings, query, limit, Some(state_dir), include_private) {
                Ok(hits) => json!(hits),
                Err(e) => json!({"error": e.to_string()}),
            }
        }
        "list_action_items" => {
            let days = args.get("days").and_then(Value::as_i64).or(Some(14));
            let owner = args.get("owner").and_then(Value::as_str);
            let include_done = args.get("include_done").and_then(Value::as_bool).unwrap_or(false);
            let meetings = find_all(days);
            json!(action_items(&meetings, owner, include_done, None))
        }
        other => json!({"error": format!("unknown tool: {other}")}),
    }
}

fn meeting_detail_json(m: &Meeting, include_transcript: bool) -> Value {
    let mut out = serde_json::to_value(meeting_row(m)).unwrap_or_else(|_| json!({}));
    if let Some(obj) = out.as_object_mut() {
        if let Some(s) = m.summary.as_ref().filter(|s| s.is_ok()) {
            obj.insert("summary".into(), json!(s.summary));
            obj.insert("decisions".into(), json!(s.decisions));
            let items: Vec<_> = s.action_items.iter().filter(|i| i.include).collect();
            obj.insert("action_items".into(), json!(items));
            let chaps = chapters(m);
            if !chaps.is_empty() {
                obj.insert("chapters".into(), json!(chaps));
            }
        } else {
            obj.insert(
                "summary_status".into(),
                json!(m.summary.as_ref().map(|s| s.status.as_str()).unwrap_or("none")),
            );
        }
        if include_transcript {
            if let Ok(lines) = transcript_slice(m, None, None, None, None) {
                let text = lines
                    .iter()
                    .map(|l| format!("[{}] {}: {}", l.at, l.speaker, l.text))
                    .collect::<Vec<_>>()
                    .join("\n");
                obj.insert("transcript".into(), json!(text));
            }
        }
    }
    out
}

/// Serve JSON-RPC 2.0 MCP requests line-by-line over `reader` / `writer` (stdio).
pub fn serve_stdio<R: BufRead, W: Write>(
    reader: R,
    mut writer: W,
    state_dir: &Path,
    settings: &Settings,
    include_private: bool,
) -> Result<()> {
    for line in reader.lines() {
        let line = line?;
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(req) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let id = req.get("id").cloned();
        let method = req.get("method").and_then(Value::as_str).unwrap_or("");

        // JSON-RPC notifications (no id) require no response.
        let Some(req_id) = id else {
            continue;
        };

        let response = match method {
            "initialize" => json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "protocolVersion": "2024-11-05",
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "meetrecorder", "version": env!("CARGO_PKG_VERSION")}
                }
            }),
            "tools/list" => json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"tools": tools_manifest()}
            }),
            "tools/call" => {
                let tool_name = req
                    .pointer("/params/name")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let tool_args = req
                    .pointer("/params/arguments")
                    .cloned()
                    .unwrap_or_else(|| json!({}));
                let payload = call_tool(tool_name, &tool_args, state_dir, settings, include_private);
                json!({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [{"type": "text", "text": serde_json::to_string_pretty(&payload)?}]
                    }
                })
            }
            "ping" => json!({"jsonrpc": "2.0", "id": req_id, "result": {}}),
            _ => json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32601, "message": format!("Method not found: {method}")}
            }),
        };
        writeln!(writer, "{}", serde_json::to_string(&response)?)?;
        writer.flush()?;
    }
    Ok(())
}

/// Generate a ready-to-paste `mcpServers` JSON snippet for Claude Desktop / Cursor / OpenCode.
pub fn mcp_client_snippet(binary_path: &Path) -> Value {
    let raw = binary_path.to_string_lossy();
    let command = if raw.trim().is_empty() {
        "meetrec".to_string()
    } else {
        raw.into_owned()
    };
    json!({
        "mcpServers": {
            "meetrecorder": {
                "command": command,
                "args": ["mcp"]
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use super::*;

    #[test]
    fn mcp_client_snippet_formats_command_and_fallback() {
        let with_path = mcp_client_snippet(Path::new("/usr/local/bin/meetrec"));
        assert_eq!(
            with_path["mcpServers"]["meetrecorder"]["command"],
            "/usr/local/bin/meetrec"
        );
        assert_eq!(
            with_path["mcpServers"]["meetrecorder"]["args"],
            json!(["mcp"])
        );

        let empty = mcp_client_snippet(Path::new(""));
        assert_eq!(empty["mcpServers"]["meetrecorder"]["command"], "meetrec");
    }
}
