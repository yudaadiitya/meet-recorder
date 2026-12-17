//! Unified structured-JSON LLM client: OpenAI-compatible (Ollama / LM Studio / OpenAI / OpenRouter),
//! Anthropic Messages API, Claude CLI, and Codex CLI.

use std::io::Write;
use std::process::{Command, Stdio};
use std::time::Duration;

use anyhow::{bail, Result};
use regex::Regex;
use reqwest::blocking::Client;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::settings::{find_tool, Settings};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct EngineConfig {
    pub kind: String, // openai_compat | api | claude | codex
    pub openai_base_url: String,
    pub openai_model: String,
    pub openai_api_key: Option<String>,
    pub anthropic_model: String,
    pub anthropic_api_key: Option<String>,
}

impl EngineConfig {
    pub fn from_settings(
        s: &Settings,
        openai_key: Option<String>,
        anthropic_key: Option<String>,
    ) -> Self {
        Self {
            kind: s.summary_engine.clone(),
            openai_base_url: s.openai_base_url.clone(),
            openai_model: s.openai_model.clone(),
            openai_api_key: openai_key.or_else(|| std::env::var("OPENAI_API_KEY").ok()),
            anthropic_model: s.api_model.clone(),
            anthropic_api_key: anthropic_key.or_else(|| std::env::var("ANTHROPIC_API_KEY").ok()),
        }
    }

    pub fn model_label(&self) -> &str {
        match self.kind.as_str() {
            "openai_compat" => &self.openai_model,
            "api" => &self.anthropic_model,
            "codex" => "codex",
            _ => "claude",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LlmReply {
    pub status: String, // ok | auth_expired | failed
    pub data: Option<Value>,
    pub error: Option<String>,
}

impl LlmReply {
    pub fn ok(data: Value) -> Self {
        Self {
            status: "ok".to_string(),
            data: Some(data),
            error: None,
        }
    }
    pub fn auth_expired(msg: impl Into<String>) -> Self {
        Self {
            status: "auth_expired".to_string(),
            data: None,
            error: Some(msg.into()),
        }
    }
    pub fn failed(msg: impl Into<String>) -> Self {
        Self {
            status: "failed".to_string(),
            data: None,
            error: Some(msg.into()),
        }
    }
}

/// Recursively add `additionalProperties: false` and require all properties for strict structured outputs.
pub fn strict_schema(schema: &Value) -> Value {
    let mut node = schema.clone();
    if let Some(obj) = node.as_object_mut() {
        if obj.get("type").and_then(Value::as_str) == Some("object") {
            obj.insert("additionalProperties".to_string(), Value::Bool(false));
            if let Some(props) = obj.get_mut("properties").and_then(Value::as_object_mut) {
                let mut req_keys = Vec::with_capacity(props.len());
                for (k, v) in props.iter_mut() {
                    req_keys.push(Value::String(k.clone()));
                    *v = strict_schema(v);
                }
                obj.insert("required".to_string(), Value::Array(req_keys));
            }
        }
        if let Some(items) = obj.get_mut("items") {
            *items = strict_schema(items);
        }
    }
    node
}

pub fn extract_json_object(raw: &str) -> Result<Value> {
    let cleaned = raw.trim();
    let re = Regex::new(r"(?s)```(?:json)?\s*(\{.*\})\s*```").unwrap();
    let candidate = if let Some(cap) = re.captures(cleaned) {
        cap.get(1).map(|m| m.as_str()).unwrap_or(cleaned)
    } else if !cleaned.starts_with('{') {
        if let (Some(a), Some(b)) = (cleaned.find('{'), cleaned.rfind('}')) {
            &cleaned[a..=b]
        } else {
            cleaned
        }
    } else {
        cleaned
    };
    let val: Value = serde_json::from_str(candidate)?;
    if !val.is_object() {
        bail!("LLM output is not a JSON object");
    }
    Ok(val)
}

pub fn structured_call(
    engine: &EngineConfig,
    system: &str,
    prompt: &str,
    schema: &Value,
) -> LlmReply {
    match engine.kind.as_str() {
        "openai_compat" => call_openai_compat(engine, system, prompt, schema),
        "api" => call_anthropic_api(engine, system, prompt, schema),
        "claude" => call_claude_cli(system, prompt, schema),
        "codex" => call_codex_cli(system, prompt, schema),
        other => LlmReply::failed(format!("Unknown summary engine: {other}")),
    }
}

fn call_openai_compat(
    engine: &EngineConfig,
    system: &str,
    prompt: &str,
    schema: &Value,
) -> LlmReply {
    let base = engine.openai_base_url.trim().trim_end_matches('/');
    let model = engine.openai_model.trim();
    if base.is_empty() || model.is_empty() {
        return LlmReply::failed("OpenAI-compatible Base URL or model is not configured.");
    }
    let url = if base.ends_with("/chat/completions") {
        base.to_string()
    } else {
        format!("{base}/chat/completions")
    };
    let Ok(client) = Client::builder().timeout(Duration::from_secs(300)).build() else {
        return LlmReply::failed("Failed to initialize HTTP client");
    };
    let strict = strict_schema(schema);

    let send = |payload: &Value| {
        let mut req = client.post(&url).json(payload);
        if let Some(key) = engine
            .openai_api_key
            .as_deref()
            .map(str::trim)
            .filter(|k| !k.is_empty())
        {
            req = req.bearer_auth(key);
        }
        req.send()
    };

    let first_payload = json!({
        "model": model,
        "temperature": 0.2,
        "messages": [
            {"role": "system", "content": system},
            {"role": "user", "content": prompt}
        ],
        "response_format": {
            "type": "json_schema",
            "json_schema": {
                "name": "meetrecorder_output",
                "strict": true,
                "schema": strict
            }
        }
    });

    let resp = match send(&first_payload) {
        Ok(r) if r.status().as_u16() == 400 || r.status().as_u16() == 422 => {
            let fallback_sys = format!(
                "{system}\n\nRespond ONLY with a valid JSON object matching this schema:\n{}",
                strict
            );
            let fallback_payload = json!({
                "model": model,
                "temperature": 0.2,
                "messages": [
                    {"role": "system", "content": fallback_sys},
                    {"role": "user", "content": prompt}
                ],
                "response_format": {"type": "json_object"}
            });
            match send(&fallback_payload) {
                Ok(r2) => r2,
                Err(e) => return LlmReply::failed(format!("Cannot reach {base}: {e}")),
            }
        }
        Ok(r) => r,
        Err(e) => return LlmReply::failed(format!("Cannot reach {base}: {e}")),
    };

    let status_code = resp.status().as_u16();
    if status_code == 401 || status_code == 403 {
        return LlmReply::auth_expired(format!("API key rejected ({status_code})"));
    }
    let text = resp.text().unwrap_or_default();
    if !(200..300).contains(&status_code) {
        return LlmReply::failed(format!(
            "Server error {status_code}: {}",
            text.chars().take(300).collect::<String>()
        ));
    }
    let Ok(body) = serde_json::from_str::<Value>(&text) else {
        return LlmReply::failed("Server returned invalid JSON");
    };
    let content = body
        .pointer("/choices/0/message/content")
        .and_then(Value::as_str)
        .unwrap_or("");
    match extract_json_object(content) {
        Ok(obj) => LlmReply::ok(obj),
        Err(e) => LlmReply::failed(format!("Model output is not valid JSON: {e}")),
    }
}

fn call_anthropic_api(
    engine: &EngineConfig,
    system: &str,
    prompt: &str,
    schema: &Value,
) -> LlmReply {
    let Some(key) = engine
        .anthropic_api_key
        .as_deref()
        .map(str::trim)
        .filter(|k| !k.is_empty())
    else {
        return LlmReply::auth_expired("Anthropic API key is missing.");
    };
    let Ok(client) = Client::builder().timeout(Duration::from_secs(300)).build() else {
        return LlmReply::failed("Failed to initialize HTTP client");
    };
    let sys_with_schema = format!(
        "{system}\n\nRespond ONLY with a valid JSON object matching this schema:\n{}",
        strict_schema(schema)
    );
    let payload = json!({
        "model": engine.anthropic_model,
        "max_tokens": 8192,
        "system": sys_with_schema,
        "messages": [{"role": "user", "content": prompt}]
    });
    let resp = match client
        .post("https://api.anthropic.com/v1/messages")
        .header("x-api-key", key)
        .header("anthropic-version", "2023-06-01")
        .json(&payload)
        .send()
    {
        Ok(r) => r,
        Err(e) => return LlmReply::failed(format!("Cannot reach Anthropic API: {e}")),
    };
    let code = resp.status().as_u16();
    if code == 401 {
        return LlmReply::auth_expired("Anthropic API key rejected (401).");
    }
    let text = resp.text().unwrap_or_default();
    if !(200..300).contains(&code) {
        return LlmReply::failed(format!(
            "Anthropic API error {code}: {}",
            text.chars().take(300).collect::<String>()
        ));
    }
    let Ok(body) = serde_json::from_str::<Value>(&text) else {
        return LlmReply::failed("Unreadable Anthropic response");
    };
    let content = body
        .pointer("/content/0/text")
        .and_then(Value::as_str)
        .unwrap_or("");
    match extract_json_object(content) {
        Ok(obj) => LlmReply::ok(obj),
        Err(e) => LlmReply::failed(format!("Invalid JSON in Anthropic response: {e}")),
    }
}

fn call_claude_cli(system: &str, prompt: &str, schema: &Value) -> LlmReply {
    let Some(bin) = find_tool("claude") else {
        return LlmReply::failed("Claude CLI not found in PATH.");
    };
    let mut child = match Command::new(bin)
        .args([
            "-p",
            "--output-format",
            "json",
            "--no-session-persistence",
            "--tools",
            "",
            "--system-prompt",
            system,
            "--json-schema",
            &schema.to_string(),
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
    {
        Ok(c) => c,
        Err(e) => return LlmReply::failed(format!("Failed to launch claude: {e}")),
    };
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(prompt.as_bytes());
    }
    let Ok(out) = child.wait_with_output() else {
        return LlmReply::failed("claude execution interrupted");
    };
    let stdout = String::from_utf8_lossy(&out.stdout);
    let Ok(val) = extract_json_object(&stdout) else {
        return LlmReply::failed(format!(
            "Unreadable claude output: {}",
            stdout.chars().take(200).collect::<String>()
        ));
    };
    if val.get("is_error").and_then(Value::as_bool) == Some(true) {
        let msg = val
            .get("result")
            .and_then(Value::as_str)
            .unwrap_or("claude error");
        let lower = msg.to_lowercase();
        if msg.contains("401") || lower.contains("not logged in") || lower.contains("authenticat") {
            return LlmReply::auth_expired(msg);
        }
        return LlmReply::failed(msg);
    }
    match val.get("structured_output").cloned() {
        Some(obj) if obj.is_object() => LlmReply::ok(obj),
        _ => LlmReply::failed("claude returned no structured_output"),
    }
}

fn call_codex_cli(system: &str, prompt: &str, schema: &Value) -> LlmReply {
    let Some(bin) = find_tool("codex") else {
        return LlmReply::failed("Codex CLI not found in PATH.");
    };
    let dir = std::env::temp_dir().join(format!("meetrec-codex-{}", uuid::Uuid::new_v4()));
    if std::fs::create_dir_all(&dir).is_err() {
        return LlmReply::failed("Cannot create temp dir for codex");
    }
    let schema_file = dir.join("schema.json");
    let out_file = dir.join("last.json");
    let _ = std::fs::write(&schema_file, strict_schema(schema).to_string());
    let mut child = match Command::new(bin)
        .args([
            "exec",
            "--skip-git-repo-check",
            "--ephemeral",
            "--sandbox",
            "read-only",
            "--color",
            "never",
            "--output-schema",
            &schema_file.to_string_lossy(),
            "--output-last-message",
            &out_file.to_string_lossy(),
            "-",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
    {
        Ok(c) => c,
        Err(e) => {
            let _ = std::fs::remove_dir_all(&dir);
            return LlmReply::failed(format!("Failed to launch codex: {e}"));
        }
    };
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(format!("{system}\n\n{prompt}").as_bytes());
    }
    let out = child.wait_with_output();
    let result = match out {
        Ok(o) if o.status.success() => std::fs::read_to_string(&out_file)
            .ok()
            .and_then(|s| extract_json_object(&s).ok())
            .map(LlmReply::ok)
            .unwrap_or_else(|| LlmReply::failed("Unreadable codex output")),
        Ok(o) => {
            let err = String::from_utf8_lossy(&o.stderr).to_string();
            if err.to_lowercase().contains("not logged in") || err.contains("401") {
                LlmReply::auth_expired(err)
            } else {
                LlmReply::failed(err)
            }
        }
        Err(e) => LlmReply::failed(format!("codex error: {e}")),
    };
    let _ = std::fs::remove_dir_all(&dir);
    result
}

/// Probe `{base_url}/models` for Ollama / LM Studio / OpenAI / OpenRouter without spending tokens.
pub fn probe_openai_compat(base_url: &str, model: &str, api_key: Option<&str>) -> (String, String) {
    let base = base_url.trim().trim_end_matches('/');
    if base.is_empty() || model.trim().is_empty() {
        return ("needs_login".into(), "Base URL or model not configured".into());
    }
    let url = if let Some(prefix) = base.strip_suffix("/chat/completions") {
        format!("{prefix}/models")
    } else {
        format!("{base}/models")
    };
    let Ok(client) = Client::builder().timeout(Duration::from_secs(8)).build() else {
        return ("unknown".into(), "HTTP client error".into());
    };
    let mut req = client.get(&url);
    if let Some(key) = api_key.map(str::trim).filter(|k| !k.is_empty()) {
        req = req.bearer_auth(key);
    }
    match req.send() {
        Ok(resp) => {
            let code = resp.status().as_u16();
            if code == 401 || code == 403 {
                return ("needs_login".into(), "API key rejected".into());
            }
            if !(200..300).contains(&code) {
                return ("warning".into(), format!("HTTP {code}"));
            }
            if let Ok(body) = resp.json::<Value>() {
                let ids: Vec<&str> = body
                    .get("data")
                    .and_then(Value::as_array)
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|m| m.get("id").and_then(Value::as_str))
                            .collect()
                    })
                    .unwrap_or_default();
                if !ids.is_empty()
                    && !ids.iter().any(|id| *id == model || *id == format!("{model}:latest"))
                {
                    return (
                        "warning".into(),
                        format!("Server reachable, but model `{model}` not listed in /models"),
                    );
                }
            }
            ("ok".into(), "Connected".into())
        }
        Err(e) => ("warning".into(), format!("Server unreachable: {e}")),
    }
}
