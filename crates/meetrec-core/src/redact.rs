//! Sensitive-data redactor: masks emails, links, NPWP, phone numbers, long IDs, and custom secret words
//! before transcripts leave the machine, then restores them locally in LLM responses.

use std::collections::HashMap;
use std::fs;
use std::path::Path;
use std::sync::LazyLock;

use regex::{Captures, Regex};
use serde_json::Value;

pub const SECRET_WORDS_FILENAME: &str = "secret-words.txt";

static PATTERNS: LazyLock<Vec<(&'static str, Regex)>> = LazyLock::new(|| {
    vec![
        (
            "EMAIL",
            Regex::new(r"\b[\w.+-]+@[\w-]+(?:\.[\w-]+)+\b").unwrap(),
        ),
        (
            "LINK",
            Regex::new(r"(?i)\bhttps?://\S+|\bwww\.\S+").unwrap(),
        ),
        (
            "NPWP",
            Regex::new(r"\b\d{2}\.\d{3}\.\d{3}\.\d-\d{3}\.\d{3}\b").unwrap(),
        ),
        (
            "TELEPON",
            Regex::new(r"(?:\+62|62|0)8\d{1,3}(?:[\s.-]?\d{2,4}){2,4}\b").unwrap(),
        ),
        (
            "NOMOR",
            Regex::new(r"\b\d(?:[\s-]?\d){9,}\b").unwrap(),
        ),
    ]
});

static TOKEN_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\[?\b(EMAIL|LINK|NPWP|TELEPON|NOMOR|RAHASIA)_(\d+)\b\]?").unwrap());

pub fn load_secret_words(state_dir: &Path) -> Vec<String> {
    let mut words: Vec<String> = Vec::new();
    for filename in [crate::config_files::SECRETS_FILENAME, SECRET_WORDS_FILENAME] {
        let path = state_dir.join(filename);
        let Ok(text) = fs::read_to_string(&path) else {
            continue;
        };
        words.extend(
            text.lines()
                .map(str::trim)
                .filter(|l| !l.is_empty() && !l.starts_with('#'))
                .map(str::to_string),
        );
    }
    words.sort_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));
    words.dedup();
    words
}

#[derive(Debug, Default)]
pub struct Redactor {
    secrets: Vec<String>,
    codes: HashMap<(String, String), String>,
    values: HashMap<String, String>,
    counts: HashMap<String, usize>,
}

impl Redactor {
    pub fn new(secret_words: Vec<String>) -> Self {
        let mut secrets: Vec<String> = secret_words
            .into_iter()
            .map(|w| w.trim().to_string())
            .filter(|w| !w.is_empty())
            .collect();
        secrets.sort_by_key(|a| std::cmp::Reverse(a.len()));
        secrets.dedup();
        Self {
            secrets,
            ..Default::default()
        }
    }

    fn code_for(&mut self, kind: &str, value: &str) -> String {
        let normalized = if kind == "RAHASIA" {
            value.to_lowercase()
        } else {
            value
                .chars()
                .filter(|c| !matches!(c, ' ' | '\t' | '.' | '-'))
                .collect()
        };
        let key = (kind.to_string(), normalized);
        if let Some(existing) = self.codes.get(&key) {
            return existing.clone();
        }
        let count = self.counts.entry(kind.to_string()).or_insert(0);
        *count += 1;
        let code = format!("[{kind}_{count}]");
        self.codes.insert(key, code.clone());
        self.values.insert(code.clone(), value.to_string());
        code
    }

    pub fn redact(&mut self, input: &str) -> String {
        let mut text = input.to_string();
        let secrets = self.secrets.clone();
        for word in secrets {
            let pat = format!(r"(?i)\b{}\b", regex::escape(&word));
            if let Ok(re) = Regex::new(&pat) {
                let mut out = String::with_capacity(text.len());
                let mut last = 0;
                for m in re.find_iter(&text) {
                    out.push_str(&text[last..m.start()]);
                    let code = self.code_for("RAHASIA", m.as_str());
                    out.push_str(&code);
                    last = m.end();
                }
                out.push_str(&text[last..]);
                text = out;
            }
        }
        for (kind, re) in PATTERNS.iter() {
            let mut out = String::with_capacity(text.len());
            let mut last = 0;
            for m in re.find_iter(&text) {
                out.push_str(&text[last..m.start()]);
                let code = self.code_for(kind, m.as_str());
                out.push_str(&code);
                last = m.end();
            }
            out.push_str(&text[last..]);
            text = out;
        }
        text
    }

    pub fn restore_str(&self, input: &str) -> String {
        TOKEN_RE
            .replace_all(input, |caps: &Captures| {
                let code = format!("[{}_{}]", &caps[1], &caps[2]);
                self.values
                    .get(&code)
                    .cloned()
                    .unwrap_or_else(|| caps[0].to_string())
            })
            .into_owned()
    }

    pub fn restore_value(&self, val: Value) -> Value {
        match val {
            Value::String(s) => Value::String(self.restore_str(&s)),
            Value::Array(arr) => Value::Array(arr.into_iter().map(|v| self.restore_value(v)).collect()),
            Value::Object(map) => Value::Object(
                map.into_iter()
                    .map(|(k, v)| (k, self.restore_value(v)))
                    .collect(),
            ),
            other => other,
        }
    }

    pub fn total_redacted(&self) -> usize {
        self.counts.values().sum()
    }

    pub fn counts(&self) -> &HashMap<String, usize> {
        &self.counts
    }
}
