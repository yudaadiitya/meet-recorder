//! Post-meeting routines: match rules against a meeting's metadata to auto-select templates
//! and export Markdown/HTML briefs to external folders (e.g. Obsidian vaults or notes directories).

use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{bail, Result};
use serde::{Deserialize, Serialize};

use crate::export::{build_export, to_html, to_markdown};
use crate::session::Meeting;

pub const ROUTINES_FILENAME: &str = "routines.json";
pub const ROUTINES_SCHEMA: &str = "meetrec.routines.v1";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RoutineRule {
    pub id: String,
    pub name: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub match_title: Option<String>,
    #[serde(default)]
    pub match_app: Option<String>,
    #[serde(default)]
    pub match_visibility: Option<String>,
    #[serde(default)]
    pub template_id: Option<String>,
    #[serde(default)]
    pub export_dir: Option<PathBuf>,
    #[serde(default = "default_export_format")]
    pub export_format: String,
}

fn default_true() -> bool {
    true
}

fn default_export_format() -> String {
    "md".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct RoutinesFile {
    #[serde(default = "default_schema")]
    schema: String,
    #[serde(default)]
    rules: Vec<RoutineRule>,
}

fn default_schema() -> String {
    ROUTINES_SCHEMA.to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RoutineExport {
    pub rule_id: String,
    pub rule_name: String,
    pub path: PathBuf,
    pub format: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct RoutineRunReport {
    pub meeting_id: String,
    pub matched_rules: Vec<String>,
    pub template_id: Option<String>,
    pub exported: Vec<RoutineExport>,
    pub errors: Vec<String>,
}

fn non_empty_opt(val: Option<String>) -> Option<String> {
    val.map(|s| s.trim().to_string()).filter(|s| !s.is_empty())
}

fn non_empty_path(val: Option<PathBuf>) -> Option<PathBuf> {
    val.filter(|p| !p.as_os_str().is_empty())
}

fn normalize_format(fmt: &str) -> String {
    if fmt.trim().eq_ignore_ascii_case("html") {
        "html".to_string()
    } else {
        "md".to_string()
    }
}

fn slugify(input: &str) -> String {
    let mut out = String::new();
    let mut prev_sep = false;
    for ch in input.trim().to_lowercase().chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch);
            prev_sep = false;
        } else if !prev_sep && !out.is_empty() {
            out.push('_');
            prev_sep = true;
        }
    }
    let trimmed = out.trim_matches('_').to_string();
    if trimmed.is_empty() {
        "routine".to_string()
    } else {
        trimmed
    }
}

fn normalize_rule(mut rule: RoutineRule) -> RoutineRule {
    rule.id = rule.id.trim().to_string();
    rule.name = rule.name.trim().to_string();
    rule.match_title = non_empty_opt(rule.match_title);
    rule.match_app = non_empty_opt(rule.match_app);
    rule.match_visibility = non_empty_opt(rule.match_visibility);
    rule.template_id = non_empty_opt(rule.template_id);
    rule.export_dir = non_empty_path(rule.export_dir);
    rule.export_format = normalize_format(&rule.export_format);
    rule
}

/// Load routine rules from `<state_dir>/routines.json`.
pub fn load_routines(state_dir: &Path) -> Vec<RoutineRule> {
    let path = state_dir.join(ROUTINES_FILENAME);
    let Ok(raw) = fs::read_to_string(&path) else {
        return Vec::new();
    };
    let Ok(parsed) = serde_json::from_str::<RoutinesFile>(&raw) else {
        return Vec::new();
    };
    if parsed.schema != ROUTINES_SCHEMA {
        return Vec::new();
    }
    parsed
        .rules
        .into_iter()
        .map(normalize_rule)
        .filter(|r| !r.id.is_empty() && !r.name.is_empty())
        .collect()
}

/// Persist routine rules atomically to `<state_dir>/routines.json`.
pub fn save_routines(state_dir: &Path, rules: &[RoutineRule]) -> Result<()> {
    fs::create_dir_all(state_dir)?;
    let path = state_dir.join(ROUTINES_FILENAME);
    let tmp = state_dir.join("routines.json.tmp");
    let normalized: Vec<RoutineRule> = rules.iter().cloned().map(normalize_rule).collect();
    let payload = RoutinesFile {
        schema: ROUTINES_SCHEMA.to_string(),
        rules: normalized,
    };
    fs::write(&tmp, serde_json::to_string_pretty(&payload)?)?;
    fs::rename(&tmp, &path)?;
    Ok(())
}

/// Create or update a routine rule in `<state_dir>/routines.json`.
pub fn upsert_routine(state_dir: &Path, rule: RoutineRule) -> Result<RoutineRule> {
    let mut normalized = normalize_rule(rule);
    if normalized.name.is_empty() {
        bail!("Routine name cannot be empty");
    }

    let existing = load_routines(state_dir);
    if normalized.id.is_empty() {
        let taken: HashSet<String> = existing.iter().map(|r| r.id.clone()).collect();
        let base = slugify(&normalized.name);
        let mut candidate = base.clone();
        let mut suffix = 2usize;
        while taken.contains(&candidate) {
            candidate = format!("{base}_{suffix}");
            suffix += 1;
        }
        normalized.id = candidate;
    }

    let mut next: Vec<RoutineRule> = existing
        .into_iter()
        .filter(|r| r.id != normalized.id)
        .collect();
    next.push(normalized.clone());
    save_routines(state_dir, &next)?;
    Ok(normalized)
}

/// Delete a routine rule by ID. Returns `true` if removed, `false` if not found.
pub fn delete_routine(state_dir: &Path, id: &str) -> Result<bool> {
    let target = id.trim();
    let existing = load_routines(state_dir);
    let orig_len = existing.len();
    let next: Vec<RoutineRule> = existing.into_iter().filter(|r| r.id != target).collect();
    if next.len() == orig_len {
        return Ok(false);
    }
    save_routines(state_dir, &next)?;
    Ok(true)
}

/// Return all enabled rules matching a meeting's title, app, and visibility.
pub fn match_routines<'a>(rules: &'a [RoutineRule], meeting: &Meeting) -> Vec<&'a RoutineRule> {
    let title_lower = meeting.title.to_lowercase();
    let app_lower = meeting.meta.app.to_lowercase();
    let visibility = meeting.meta.visibility.as_deref().unwrap_or("");

    rules
        .iter()
        .filter(|rule| {
            if !rule.enabled {
                return false;
            }
            if let Some(pat) = rule
                .match_title
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                if !title_lower.contains(&pat.to_lowercase()) {
                    return false;
                }
            }
            if let Some(pat) = rule
                .match_app
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                if !app_lower.contains(&pat.to_lowercase()) {
                    return false;
                }
            }
            if let Some(vis) = rule
                .match_visibility
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                if !visibility.eq_ignore_ascii_case(vis) {
                    return false;
                }
            }
            true
        })
        .collect()
}

/// Execute all matching enabled routines for `meeting`, exporting `<meeting_id>.md` or `<meeting_id>.html`
/// into each rule's `export_dir`.
pub fn run_routines_for_meeting(state_dir: &Path, meeting: &Meeting) -> Result<RoutineRunReport> {
    let rules = load_routines(state_dir);
    let matched = match_routines(&rules, meeting);

    let mut report = RoutineRunReport {
        meeting_id: meeting.meta.id.clone(),
        ..Default::default()
    };

    if matched.is_empty() {
        return Ok(report);
    }

    report.matched_rules = matched.iter().map(|r| r.id.clone()).collect();
    report.template_id = matched
        .iter()
        .find_map(|r| r.template_id.as_deref().map(str::trim).filter(|s| !s.is_empty()))
        .map(str::to_string);

    let export_rules: Vec<&RoutineRule> = matched
        .into_iter()
        .filter(|r| r.export_dir.as_ref().is_some_and(|p| !p.as_os_str().is_empty()))
        .collect();

    if export_rules.is_empty() {
        return Ok(report);
    }

    let doc = build_export(meeting, true, None)?;
    let safe_id = meeting.meta.id.replace(['/', '\\'], "_");

    for rule in export_rules {
        let Some(dir) = rule.export_dir.as_ref() else {
            continue;
        };
        let fmt = normalize_format(&rule.export_format);
        let content = if fmt == "html" {
            to_html(&doc)
        } else {
            to_markdown(&doc)
        };
        let out_path = dir.join(format!("{safe_id}.{fmt}"));
        let write_res = (|| -> Result<()> {
            fs::create_dir_all(dir)?;
            let tmp_path = dir.join(format!(".{safe_id}.{fmt}.tmp"));
            fs::write(&tmp_path, content)?;
            fs::rename(&tmp_path, &out_path)?;
            Ok(())
        })();
        match write_res {
            Ok(()) => report.exported.push(RoutineExport {
                rule_id: rule.id.clone(),
                rule_name: rule.name.clone(),
                path: out_path,
                format: fmt,
            }),
            Err(err) => report
                .errors
                .push(format!("Rule '{}' export failed: {err}", rule.name)),
        }
    }

    Ok(report)
}

#[cfg(test)]
mod tests {
    use chrono::Utc;
    use tempfile::tempdir;

    use crate::session::{Segment, SessionMeta, SummaryDoc, TranscriptDoc};

    use super::*;

    fn sample_meeting(root: &Path, id: &str, title: &str, app: &str, vis: &str) -> Meeting {
        let dir = root.join(id);
        fs::create_dir_all(&dir).unwrap();
        let meta = SessionMeta {
            schema: 1,
            id: id.into(),
            app: app.into(),
            visibility: Some(vis.into()),
            status: "recorded".into(),
            started_at: Utc::now(),
            ended_at: Some(Utc::now()),
            title: Some(title.into()),
        };
        fs::write(dir.join("meta.json"), serde_json::to_string(&meta).unwrap()).unwrap();
        let tx = TranscriptDoc {
            schema: "meetrec.transcript.v1".into(),
            session_id: id.into(),
            title: Some(title.into()),
            attendees: vec!["Rina".into()],
            segments: vec![Segment {
                id: Some(0),
                start: 1.0,
                end: 5.0,
                text: "Ship milestone 5 today".into(),
                speaker: "Rina".into(),
            }],
        };
        fs::write(
            dir.join("transcript.json"),
            serde_json::to_string(&tx).unwrap(),
        )
        .unwrap();
        let summary = SummaryDoc {
            status: "ok".into(),
            title: Some(title.into()),
            summary: vec!["Aligned on shipping milestone 5".into()],
            decisions: vec!["Release Friday".into()],
            ..Default::default()
        };
        fs::write(
            dir.join("summary.json"),
            serde_json::to_string(&summary).unwrap(),
        )
        .unwrap();
        Meeting {
            dir,
            meta,
            title: title.into(),
            summary: Some(summary),
        }
    }

    #[test]
    fn routine_matching_and_auto_export_to_tempdir() {
        let tmp = tempdir().unwrap();
        let state = tmp.path().join("state");
        let sessions = tmp.path().join("sessions");
        let md_vault = tmp.path().join("obsidian_vault");
        let html_dir = tmp.path().join("html_archive");

        let standup = sample_meeting(&sessions, "m_standup", "Morning Standup", "chrome", "tim");
        let private_1on1 = sample_meeting(&sessions, "m_priv", "Morning Standup 1:1", "zoom", "privat");

        let r1 = upsert_routine(
            &state,
            RoutineRule {
                id: String::new(),
                name: "Team Standups to Obsidian".into(),
                enabled: true,
                match_title: Some("standup".into()),
                match_app: Some("chrome".into()),
                match_visibility: Some("tim".into()),
                template_id: Some("standup".into()),
                export_dir: Some(md_vault.clone()),
                export_format: "md".into(),
            },
        )
        .unwrap();
        assert_eq!(r1.id, "team_standups_to_obsidian");

        let r2 = upsert_routine(
            &state,
            RoutineRule {
                id: String::new(),
                name: "HTML Archive".into(),
                enabled: true,
                match_title: Some("Standup".into()),
                match_app: None,
                match_visibility: Some("tim".into()),
                template_id: None,
                export_dir: Some(html_dir.clone()),
                export_format: "html".into(),
            },
        )
        .unwrap();

        upsert_routine(
            &state,
            RoutineRule {
                id: String::new(),
                name: "Disabled Rule".into(),
                enabled: false,
                match_title: None,
                match_app: None,
                match_visibility: None,
                template_id: Some("client_call".into()),
                export_dir: Some(tmp.path().join("never_created")),
                export_format: "md".into(),
            },
        )
        .unwrap();

        let loaded = load_routines(&state);
        assert_eq!(loaded.len(), 3);

        // Private Zoom meeting matches none of the tim/chrome/enabled rules
        assert!(match_routines(&loaded, &private_1on1).is_empty());

        // Team Chrome standup matches r1 and r2
        let matched = match_routines(&loaded, &standup);
        assert_eq!(matched.len(), 2);

        let report = run_routines_for_meeting(&state, &standup).unwrap();
        assert_eq!(report.matched_rules, vec![r1.id.clone(), r2.id.clone()]);
        assert_eq!(report.template_id.as_deref(), Some("standup"));
        assert_eq!(report.exported.len(), 2);
        assert!(report.errors.is_empty());

        let md_file = md_vault.join("m_standup.md");
        let html_file = html_dir.join("m_standup.html");
        assert!(md_file.is_file());
        assert!(html_file.is_file());
        let md_content = fs::read_to_string(&md_file).unwrap();
        assert!(md_content.contains("# Morning Standup"));
        assert!(md_content.contains("Aligned on shipping milestone 5"));
        let html_content = fs::read_to_string(&html_file).unwrap();
        assert!(html_content.contains("<h1>Morning Standup</h1>"));
        assert!(!tmp.path().join("never_created").exists());

        // Delete routine
        assert!(delete_routine(&state, &r2.id).unwrap());
        assert_eq!(load_routines(&state).len(), 2);
    }
}
