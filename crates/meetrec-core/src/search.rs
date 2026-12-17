//! Incremental SQLite FTS5 search index (`<state_dir>/search.sqlite`) with BM25 ranking,
//! cross-item meeting matching, and allowed-session-scoped fuzzy typo fallback.
//!
//! Privacy invariants:
//! - Lines marked `off_record` are NEVER indexed or returned.
//! - Unticked action items (`include == false`) are NEVER indexed.
//! - Private meetings (`visibility == "privat"`) are excluded unless `include_private == true`.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::Path;
use std::time::UNIX_EPOCH;

use anyhow::Result;
use chrono::Local;
use rusqlite::{params, types::Value as SqlValue, Connection};
use serde::{Deserialize, Serialize};

use crate::history::{chapters, fmt_ts};
use crate::session::Meeting;

pub const INDEX_FILENAME: &str = "search.sqlite";
const SCHEMA_VERSION: i32 = 1;
const WATCHED_FILES: [&str; 4] = [
    "meta.json",
    "transcript.json",
    "summary.json",
    "annotations.json",
];

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SearchHit {
    pub meeting_id: String,
    pub title: String,
    pub date: String,
    #[serde(rename = "where")]
    pub kind: String,
    pub text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub speaker: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub owner: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SyncStats {
    pub indexed: usize,
    pub skipped: usize,
    pub pruned: usize,
}

pub fn tokenize(text: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut cur = String::new();
    for ch in text.to_lowercase().chars() {
        if ch.is_alphanumeric() {
            cur.push(ch);
        } else if !cur.is_empty() {
            tokens.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        tokens.push(cur);
    }
    tokens
}

pub fn session_fingerprint(session_dir: &Path) -> String {
    let mut parts = vec![session_dir.to_string_lossy().to_string()];
    for name in WATCHED_FILES {
        let p = session_dir.join(name);
        match fs::metadata(&p) {
            Ok(meta) => {
                let mtime_ns = meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_nanos())
                    .unwrap_or(0);
                parts.push(format!("{mtime_ns}:{}", meta.len()));
            }
            Err(_) => parts.push("-".to_string()),
        }
    }
    parts.join("|")
}

fn session_exists(dir: &Path) -> bool {
    dir.join("transcript.json").is_file() && dir.join("meta.json").is_file()
}

fn levenshtein(a: &str, b: &str) -> usize {
    if a == b {
        return 0;
    }
    let a_chars: Vec<char> = a.chars().collect();
    let b_chars: Vec<char> = b.chars().collect();
    if a_chars.is_empty() {
        return b_chars.len();
    }
    if b_chars.is_empty() {
        return a_chars.len();
    }
    let mut prev: Vec<usize> = (0..=b_chars.len()).collect();
    let mut curr = vec![0; b_chars.len() + 1];
    for (i, &ca) in a_chars.iter().enumerate() {
        curr[0] = i + 1;
        for (j, &cb) in b_chars.iter().enumerate() {
            let cost = usize::from(ca != cb);
            curr[j + 1] = (prev[j + 1] + 1).min(curr[j] + 1).min(prev[j] + cost);
        }
        std::mem::swap(&mut prev, &mut curr);
    }
    prev[b_chars.len()]
}

fn fuzzy_candidates(token: &str, vocab: &[(String, i64)], limit: usize) -> Vec<String> {
    let n = token.chars().count();
    if n < 4 {
        return Vec::new();
    }
    let max_dist = if n <= 5 { 1 } else { 2 };
    let first_tok = token.chars().next();
    let mut scored: Vec<(usize, i64, String)> = Vec::new();
    for (term, freq) in vocab {
        let m = term.chars().count();
        if term == token || m.abs_diff(n) > max_dist {
            continue;
        }
        if max_dist == 2 && term.chars().next() != first_tok {
            continue;
        }
        let dist = levenshtein(token, term);
        if dist > max_dist {
            continue;
        }
        let sim = 1.0 - (dist as f64 / n.max(m) as f64);
        if (dist == 2 && sim < 0.72) || (dist == 1 && sim < 0.65) {
            continue;
        }
        scored.push((dist, -*freq, term.clone()));
    }
    scored.sort();
    scored.into_iter().take(limit).map(|(_, _, t)| t).collect()
}

fn fts_term(term: &str, prefix: bool) -> String {
    let safe = term.replace('"', "");
    if prefix {
        format!("\"{safe}\"*")
    } else {
        format!("\"{safe}\"")
    }
}

fn fts_clause(terms: &[String], prefix: bool) -> String {
    let parts: Vec<String> = terms
        .iter()
        .filter(|t| !t.is_empty())
        .map(|t| fts_term(t, prefix))
        .collect();
    match parts.len() {
        0 => String::new(),
        1 => parts[0].clone(),
        _ => format!("({})", parts.join(" OR ")),
    }
}

pub struct SearchIndex {
    db: Connection,
}

impl SearchIndex {
    pub fn open(path: &Path) -> Result<Self> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let db = Connection::open(path)?;
        db.busy_timeout(std::time::Duration::from_secs(5))?;
        db.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")?;
        let mut idx = Self { db };
        idx.ensure_schema()?;
        Ok(idx)
    }

    pub fn open_in_memory() -> Result<Self> {
        let db = Connection::open_in_memory()?;
        let mut idx = Self { db };
        idx.ensure_schema()?;
        Ok(idx)
    }

    fn ensure_schema(&mut self) -> Result<()> {
        let version: i32 = self
            .db
            .query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if version != SCHEMA_VERSION {
            self.db.execute_batch(&format!(
                r#"
                DROP TRIGGER IF EXISTS items_ai;
                DROP TRIGGER IF EXISTS items_ad;
                DROP TABLE IF EXISTS items_vocab;
                DROP TABLE IF EXISTS items_fts;
                DROP TABLE IF EXISTS items;
                DROP TABLE IF EXISTS sessions;

                CREATE TABLE sessions (
                    session_id TEXT PRIMARY KEY,
                    session_dir TEXT NOT NULL,
                    fingerprint TEXT NOT NULL,
                    title TEXT NOT NULL,
                    started_at TEXT NOT NULL,
                    date TEXT NOT NULL,
                    visibility TEXT
                );
                CREATE TABLE items (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    session_id TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    at TEXT,
                    speaker TEXT,
                    owner TEXT,
                    display_text TEXT NOT NULL,
                    title_text TEXT NOT NULL,
                    body_text TEXT NOT NULL,
                    speaker_text TEXT NOT NULL
                );
                CREATE INDEX idx_items_session ON items(session_id);
                CREATE VIRTUAL TABLE items_fts USING fts5(
                    title_text,
                    body_text,
                    speaker_text,
                    content='items',
                    content_rowid='id',
                    tokenize='unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER items_ai AFTER INSERT ON items BEGIN
                    INSERT INTO items_fts(rowid, title_text, body_text, speaker_text)
                    VALUES (new.id, new.title_text, new.body_text, new.speaker_text);
                END;
                CREATE TRIGGER items_ad AFTER DELETE ON items BEGIN
                    INSERT INTO items_fts(items_fts, rowid, title_text, body_text, speaker_text)
                    VALUES ('delete', old.id, old.title_text, old.body_text, old.speaker_text);
                END;
                CREATE VIRTUAL TABLE items_vocab USING fts5vocab(items_fts, row);
                PRAGMA user_version = {SCHEMA_VERSION};
                "#
            ))?;
        }
        Ok(())
    }

    fn delete_session(tx: &rusqlite::Transaction<'_>, sid: &str) -> Result<()> {
        tx.execute("DELETE FROM items WHERE session_id = ?1", [sid])?;
        tx.execute("DELETE FROM sessions WHERE session_id = ?1", [sid])?;
        Ok(())
    }

    fn index_meeting(tx: &rusqlite::Transaction<'_>, m: &Meeting) -> Result<()> {
        let sid = &m.meta.id;
        Self::delete_session(tx, sid)?;
        let date = m
            .meta
            .started_at
            .with_timezone(&Local)
            .format("%Y-%m-%d")
            .to_string();
        tx.execute(
            "INSERT INTO sessions (session_id, session_dir, fingerprint, title, started_at, date, visibility)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                sid,
                m.dir.to_string_lossy().as_ref(),
                session_fingerprint(&m.dir),
                &m.title,
                m.meta.started_at.to_rfc3339(),
                date,
                m.meta.visibility.as_deref()
            ],
        )?;

        let mut stmt = tx.prepare_cached(
            "INSERT INTO items (session_id, kind, at, speaker, owner, display_text, title_text, body_text, speaker_text)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
        )?;

        stmt.execute(params![sid, "judul", None::<&str>, None::<&str>, None::<&str>, &m.title, &m.title, "", ""])?;

        if let Some(summary) = m.summary.as_ref().filter(|s| s.is_ok()) {
            for point in summary.summary.iter().chain(summary.decisions.iter()) {
                if !point.trim().is_empty() {
                    stmt.execute(params![sid, "ringkasan", None::<&str>, None::<&str>, None::<&str>, point, "", point, ""])?;
                }
            }
            for item in &summary.action_items {
                if !item.include {
                    continue;
                }
                let body = [
                    item.description.as_str(),
                    item.mentioned_owner.as_deref().unwrap_or(""),
                ]
                .into_iter()
                .filter(|s| !s.trim().is_empty())
                .collect::<Vec<_>>()
                .join(" ");
                if !item.title.is_empty() || !body.is_empty() {
                    stmt.execute(params![
                        sid,
                        "action item",
                        None::<&str>,
                        None::<&str>,
                        item.mentioned_owner.as_deref(),
                        &item.title,
                        &item.title,
                        &body,
                        ""
                    ])?;
                }
            }
            for ch in chapters(m) {
                let display = match (ch.title.is_empty(), ch.summary.is_empty()) {
                    (false, false) => format!("{}: {}", ch.title, ch.summary),
                    (false, true) => ch.title.clone(),
                    (true, false) => ch.summary.clone(),
                    (true, true) => continue,
                };
                let at = if ch.start.is_empty() { None } else { Some(ch.start.as_str()) };
                stmt.execute(params![sid, "chapter", at, None::<&str>, None::<&str>, &display, &ch.title, &ch.summary, ""])?;
            }
        }

        if let Ok(doc) = m.load_transcript() {
            let ann = m.load_annotations();
            let applied = ann.apply(&doc.segments);
            for (seg, orig) in applied.into_iter().zip(doc.segments.iter()) {
                if ann.is_off_record(orig) {
                    continue;
                }
                let ts = fmt_ts(seg.start);
                stmt.execute(params![
                    sid,
                    "transkrip",
                    &ts,
                    &seg.speaker,
                    None::<&str>,
                    &seg.text,
                    "",
                    &seg.text,
                    &seg.speaker
                ])?;
            }
        }
        Ok(())
    }

    pub fn sync(&mut self, meetings: &[Meeting], prune: bool) -> Result<SyncStats> {
        let existing: HashMap<String, (String, String)> = {
            let mut stmt = self
                .db
                .prepare("SELECT session_id, fingerprint, session_dir FROM sessions")?;
            let rows = stmt.query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    (r.get::<_, String>(1)?, r.get::<_, String>(2)?),
                ))
            })?;
            rows.filter_map(Result::ok).collect()
        };

        let mut seen = HashSet::new();
        let mut stats = SyncStats::default();
        let tx = self.db.transaction()?;

        for m in meetings {
            seen.insert(m.meta.id.clone());
            let fp = session_fingerprint(&m.dir);
            let dir_str = m.dir.to_string_lossy().to_string();
            if existing.get(&m.meta.id) == Some(&(fp, dir_str)) {
                stats.skipped += 1;
                continue;
            }
            Self::index_meeting(&tx, m)?;
            stats.indexed += 1;
        }

        if prune {
            for (sid, (_, dir_str)) in &existing {
                if seen.contains(sid) {
                    continue;
                }
                let path = Path::new(dir_str);
                if path.parent().map(Path::exists).unwrap_or(false) && !session_exists(path) {
                    Self::delete_session(&tx, sid)?;
                    stats.pruned += 1;
                }
            }
        }

        tx.commit()?;
        Ok(stats)
    }

    fn in_clause(&self, col: &str, values: &[String], temp_table: &str) -> Result<(String, Vec<SqlValue>)> {
        if values.len() <= 400 {
            let placeholders = vec!["?"; values.len()].join(",");
            let params = values.iter().cloned().map(SqlValue::Text).collect();
            return Ok((format!("{col} IN ({placeholders})"), params));
        }
        self.db.execute(
            &format!("CREATE TEMP TABLE IF NOT EXISTS {temp_table} (session_id TEXT PRIMARY KEY)"),
            [],
        )?;
        self.db.execute(&format!("DELETE FROM {temp_table}"), [])?;
        let mut stmt = self
            .db
            .prepare(&format!("INSERT OR IGNORE INTO {temp_table} (session_id) VALUES (?1)"))?;
        for v in values {
            stmt.execute([v])?;
        }
        Ok((format!("{col} IN (SELECT session_id FROM {temp_table})"), Vec::new()))
    }

    fn allowed_filter(
        &self,
        session_ids: Option<&[String]>,
        include_private: bool,
    ) -> Result<(String, Vec<SqlValue>)> {
        let mut clauses = Vec::new();
        let mut params = Vec::new();
        if !include_private {
            clauses.push("(s.visibility IS NULL OR s.visibility != 'privat')".to_string());
        }
        if let Some(sids) = session_ids {
            let (in_sql, in_params) = self.in_clause("s.session_id", sids, "_allowed_sessions")?;
            clauses.push(in_sql);
            params.extend(in_params);
        }
        if clauses.is_empty() {
            Ok(("1=1".to_string(), params))
        } else {
            Ok((clauses.join(" AND "), params))
        }
    }

    fn run_clauses(
        &self,
        clauses: &[String],
        where_sql: &str,
        where_params: &[SqlValue],
        limit: usize,
    ) -> Result<Vec<SearchHit>> {
        if clauses.is_empty() || limit == 0 {
            return Ok(Vec::new());
        }
        let mut hits = Vec::new();
        let mut seen_ids = HashSet::new();

        // Tier 1: All clauses match the same item, ranked by BM25.
        let all_match = clauses.join(" AND ");
        let sql = format!(
            "SELECT i.id, s.session_id, s.title, s.date, i.kind, i.at, i.speaker, i.owner, i.display_text
             FROM items_fts
             JOIN items i ON i.id = items_fts.rowid
             JOIN sessions s ON s.session_id = i.session_id
             WHERE items_fts MATCH ? AND ({where_sql})
             ORDER BY bm25(items_fts, 3.0, 1.0, 1.2) ASC, s.started_at DESC, i.id ASC
             LIMIT ?"
        );
        let mut qparams = Vec::with_capacity(where_params.len() + 2);
        qparams.push(SqlValue::Text(all_match));
        qparams.extend(where_params.iter().cloned());
        qparams.push(SqlValue::Integer(limit as i64));

        {
            let mut stmt = self.db.prepare(&sql)?;
            let rows = stmt.query_map(rusqlite::params_from_iter(qparams.iter()), |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    format_hit(
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                        r.get(7)?,
                        r.get(8)?,
                    ),
                ))
            })?;
            for row in rows {
                let (id, hit) = row?;
                seen_ids.insert(id);
                hits.push(hit);
            }
        }

        // Tier 2: Multi-word match across different items of the same meeting.
        if clauses.len() > 1 && hits.len() < limit {
            let mut matching: Option<HashSet<String>> = None;
            let sid_sql = format!(
                "SELECT DISTINCT i.session_id
                 FROM items_fts
                 JOIN items i ON i.id = items_fts.rowid
                 JOIN sessions s ON s.session_id = i.session_id
                 WHERE items_fts MATCH ? AND ({where_sql})"
            );
            for clause in clauses {
                let mut cp = Vec::with_capacity(where_params.len() + 1);
                cp.push(SqlValue::Text(clause.clone()));
                cp.extend(where_params.iter().cloned());
                let mut stmt = self.db.prepare(&sid_sql)?;
                let sids: HashSet<String> = stmt
                    .query_map(rusqlite::params_from_iter(cp.iter()), |r| r.get(0))?
                    .filter_map(Result::ok)
                    .collect();
                matching = Some(match matching {
                    None => sids,
                    Some(prev) => prev.intersection(&sids).cloned().collect(),
                });
                if matching.as_ref().is_some_and(HashSet::is_empty) {
                    break;
                }
            }
            if let Some(sids) = matching.filter(|s| !s.is_empty()) {
                let mut sid_list: Vec<String> = sids.into_iter().collect();
                sid_list.sort();
                let (matched_sql, matched_params) =
                    self.in_clause("s.session_id", &sid_list, "_matched_sessions")?;
                let any_match = clauses.join(" OR ");
                let sql2 = format!(
                    "SELECT i.id, s.session_id, s.title, s.date, i.kind, i.at, i.speaker, i.owner, i.display_text
                     FROM items_fts
                     JOIN items i ON i.id = items_fts.rowid
                     JOIN sessions s ON s.session_id = i.session_id
                     WHERE items_fts MATCH ? AND ({where_sql}) AND {matched_sql}
                     ORDER BY bm25(items_fts, 3.0, 1.0, 1.2) ASC, s.started_at DESC, i.id ASC
                     LIMIT ?"
                );
                let mut p2 = Vec::with_capacity(where_params.len() + matched_params.len() + 2);
                p2.push(SqlValue::Text(any_match));
                p2.extend(where_params.iter().cloned());
                p2.extend(matched_params);
                p2.push(SqlValue::Integer((limit * 2) as i64));
                let mut stmt = self.db.prepare(&sql2)?;
                let rows = stmt.query_map(rusqlite::params_from_iter(p2.iter()), |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        format_hit(
                            r.get(1)?,
                            r.get(2)?,
                            r.get(3)?,
                            r.get(4)?,
                            r.get(5)?,
                            r.get(6)?,
                            r.get(7)?,
                            r.get(8)?,
                        ),
                    ))
                })?;
                for row in rows {
                    let (id, hit) = row?;
                    if seen_ids.insert(id) {
                        hits.push(hit);
                        if hits.len() >= limit {
                            break;
                        }
                    }
                }
            }
        }
        hits.truncate(limit);
        Ok(hits)
    }

    fn has_term_match(&self, match_expr: &str, where_sql: &str, where_params: &[SqlValue]) -> Result<bool> {
        let sql = format!(
            "SELECT 1 FROM items_fts
             JOIN items i ON i.id = items_fts.rowid
             JOIN sessions s ON s.session_id = i.session_id
             WHERE items_fts MATCH ? AND ({where_sql})
             LIMIT 1"
        );
        let mut p = Vec::with_capacity(where_params.len() + 1);
        p.push(SqlValue::Text(match_expr.to_string()));
        p.extend(where_params.iter().cloned());
        let mut stmt = self.db.prepare(&sql)?;
        Ok(stmt.exists(rusqlite::params_from_iter(p.iter()))?)
    }

    pub fn search(
        &self,
        query: &str,
        session_ids: Option<&[String]>,
        include_private: bool,
        limit: usize,
    ) -> Result<Vec<SearchHit>> {
        let tokens = tokenize(query);
        if tokens.is_empty() || limit == 0 {
            return Ok(Vec::new());
        }
        if let Some(sids) = session_ids {
            if sids.is_empty() {
                return Ok(Vec::new());
            }
        }
        let (where_sql, where_params) = self.allowed_filter(session_ids, include_private)?;

        // Tier 1 + 2: Exact / prefix matching.
        let exact_clauses: Vec<String> = tokens
            .iter()
            .map(|t| fts_clause(std::slice::from_ref(t), true))
            .collect();
        let hits = self.run_clauses(&exact_clauses, &where_sql, &where_params, limit)?;
        if !hits.is_empty() {
            return Ok(hits);
        }

        // Tier 3: Fuzzy vocabulary expansion scoped strictly to allowed sessions.
        let vocab: Vec<(String, i64)> = {
            let mut stmt = self.db.prepare("SELECT term, doc FROM items_vocab")?;
            let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
            rows.filter_map(Result::ok).collect()
        };
        let mut expanded = Vec::with_capacity(tokens.len());
        let mut changed = false;
        for tok in &tokens {
            let prefix_expr = fts_term(tok, true);
            if self.has_term_match(&prefix_expr, &where_sql, &where_params)? {
                expanded.push(prefix_expr);
                continue;
            }
            let raw_cands = fuzzy_candidates(tok, &vocab, 15);
            let mut valid_cands = Vec::new();
            for cand in raw_cands {
                if self.has_term_match(&fts_term(&cand, false), &where_sql, &where_params)? {
                    valid_cands.push(cand);
                    if valid_cands.len() >= 3 {
                        break;
                    }
                }
            }
            if valid_cands.is_empty() {
                return Ok(Vec::new());
            }
            changed = true;
            expanded.push(fts_clause(&valid_cands, false));
        }
        if !changed {
            return Ok(Vec::new());
        }
        self.run_clauses(&expanded, &where_sql, &where_params, limit)
    }
}

#[allow(clippy::too_many_arguments)]
fn format_hit(
    meeting_id: String,
    title: String,
    date: String,
    kind: String,
    at: Option<String>,
    speaker: Option<String>,
    owner: Option<String>,
    text: String,
) -> SearchHit {
    SearchHit {
        meeting_id,
        title,
        date,
        at: match kind.as_str() {
            "transkrip" | "chapter" => at,
            _ => None,
        },
        speaker: if kind == "transkrip" { speaker } else { None },
        owner: if kind == "action item" { owner } else { None },
        kind,
        text,
    }
}

/// High-level ranked search across `meetings`, persisting `<state_dir>/search.sqlite` when provided.
pub fn search_meetings(
    meetings: &[Meeting],
    query: &str,
    limit: usize,
    state_dir: Option<&Path>,
    include_private: bool,
) -> Result<Vec<SearchHit>> {
    if query.trim().is_empty() || meetings.is_empty() || limit == 0 {
        return Ok(Vec::new());
    }
    let allowed: Vec<Meeting> = meetings
        .iter()
        .filter(|m| include_private || !m.is_private())
        .cloned()
        .collect();
    if allowed.is_empty() {
        return Ok(Vec::new());
    }
    let sids: Vec<String> = allowed.iter().map(|m| m.meta.id.clone()).collect();
    if let Some(dir) = state_dir {
        if let Ok(mut idx) = SearchIndex::open(&dir.join(INDEX_FILENAME)) {
            if idx.sync(&allowed, true).is_ok() {
                if let Ok(hits) = idx.search(query, Some(&sids), include_private, limit) {
                    return Ok(hits);
                }
            }
        }
    }
    let mut mem = SearchIndex::open_in_memory()?;
    mem.sync(&allowed, false)?;
    mem.search(query, Some(&sids), include_private, limit)
}
