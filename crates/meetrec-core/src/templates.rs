//! Summary templates per meeting type (default, 1-on-1, standup, client call, design review, plus custom user templates).

use std::collections::HashSet;
use std::fs;
use std::path::Path;

use anyhow::{bail, Result};
use serde::{Deserialize, Serialize};

pub const TEMPLATES_FILENAME: &str = "templates.json";
pub const TEMPLATES_SCHEMA: &str = "meetrec.templates.v1";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SummaryTemplate {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub instructions: String,
    #[serde(default)]
    pub builtin: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct TemplatesFile {
    #[serde(default = "default_schema")]
    schema: String,
    #[serde(default)]
    templates: Vec<SummaryTemplate>,
}

fn default_schema() -> String {
    TEMPLATES_SCHEMA.to_string()
}

/// Built-in summary templates shipped with MeetRecorder.
pub fn builtin_templates() -> Vec<SummaryTemplate> {
    vec![
        SummaryTemplate {
            id: "default".to_string(),
            name: "Default".to_string(),
            description: "General work meeting summary with chapters, decisions, and action items.".to_string(),
            instructions: String::new(),
            builtin: true,
        },
        SummaryTemplate {
            id: "one_on_one".to_string(),
            name: "1-on-1".to_string(),
            description: "Check-in updates, progress, blockers, two-way feedback, and growth plans.".to_string(),
            instructions: "- Group summary bullets around check-ins, progress, blockers, two-way feedback, and growth/coaching plans.\n\
                           - Keep the tone neutral, factual, and constructive without judging beyond what was said.\n\
                           - In action_items, capture mutual commitments from both participants with clear owners."
                .to_string(),
            builtin: true,
        },
        SummaryTemplate {
            id: "standup".to_string(),
            name: "Daily Standup".to_string(),
            description: "Per-person yesterday/today/blockers sync with minimal decision noise.".to_string(),
            instructions: "- In summary, write concise per-person bullets in the format \"Name — yesterday: ...; today: ...; blockers: ...\" (omit unmentioned parts).\n\
                           - Keep decisions minimal and include only explicit team decisions.\n\
                           - Focus action_items on blockers that need follow-up and who is helping."
                .to_string(),
            builtin: true,
        },
        SummaryTemplate {
            id: "client_call".to_string(),
            name: "Client / Sales Call".to_string(),
            description: "Client needs, pain points, objections, pricing/timeline, and next steps.".to_string(),
            instructions: "- In summary, highlight client goals and needs, pain points, objections or concerns, pricing/budget/timeline discussed, and current deal status.\n\
                           - In decisions, record scope, pricing, or schedule points agreed with the client.\n\
                           - In action_items, focus on client follow-ups (proposals, demos, quotes) with owners and due dates."
                .to_string(),
            builtin: true,
        },
        SummaryTemplate {
            id: "design_review".to_string(),
            name: "Design Review".to_string(),
            description: "Architecture/UI proposals, trade-offs, open questions, and approved choices.".to_string(),
            instructions: "- In summary, outline proposed designs or architectures, key trade-offs evaluated, reviewer feedback, and open questions.\n\
                           - In decisions, capture approved design choices and constraints.\n\
                           - In action_items, capture follow-up spikes, spec updates, and implementation tasks."
                .to_string(),
            builtin: true,
        },
    ]
}

fn is_builtin_id(id: &str) -> bool {
    matches!(
        id,
        "default" | "one_on_one" | "standup" | "client_call" | "design_review"
    )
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
        "custom_template".to_string()
    } else {
        trimmed
    }
}

fn load_custom_templates(state_dir: &Path) -> Vec<SummaryTemplate> {
    let path = state_dir.join(TEMPLATES_FILENAME);
    let Ok(raw) = fs::read_to_string(&path) else {
        return Vec::new();
    };
    let Ok(parsed) = serde_json::from_str::<TemplatesFile>(&raw) else {
        return Vec::new();
    };
    if parsed.schema != TEMPLATES_SCHEMA {
        return Vec::new();
    }
    parsed
        .templates
        .into_iter()
        .filter(|t| !t.id.trim().is_empty() && !is_builtin_id(&t.id))
        .map(|mut t| {
            t.builtin = false;
            t
        })
        .collect()
}

fn save_custom_templates(state_dir: &Path, custom: &[SummaryTemplate]) -> Result<()> {
    fs::create_dir_all(state_dir)?;
    let path = state_dir.join(TEMPLATES_FILENAME);
    let tmp = state_dir.join("templates.json.tmp");
    let payload = TemplatesFile {
        schema: TEMPLATES_SCHEMA.to_string(),
        templates: custom.to_vec(),
    };
    fs::write(&tmp, serde_json::to_string_pretty(&payload)?)?;
    fs::rename(&tmp, &path)?;
    Ok(())
}

/// Return all built-in templates followed by custom user templates.
pub fn list_templates(state_dir: &Path) -> Vec<SummaryTemplate> {
    let mut all = builtin_templates();
    all.extend(load_custom_templates(state_dir));
    all
}

/// Look up a template by ID (checking built-in and custom templates).
pub fn get_template(state_dir: &Path, id: &str) -> Option<SummaryTemplate> {
    let wanted = id.trim();
    if wanted.is_empty() {
        return None;
    }
    list_templates(state_dir)
        .into_iter()
        .find(|t| t.id == wanted)
}

/// Create or update a custom user template in `<state_dir>/templates.json`.
pub fn upsert_template(state_dir: &Path, template: SummaryTemplate) -> Result<SummaryTemplate> {
    let name = template.name.trim().to_string();
    if name.is_empty() {
        bail!("Template name cannot be empty");
    }

    let existing_custom = load_custom_templates(state_dir);
    let mut taken_ids: HashSet<String> = builtin_templates().into_iter().map(|t| t.id).collect();
    for item in &existing_custom {
        taken_ids.insert(item.id.clone());
    }

    let requested_id = template.id.trim().to_string();
    let final_id = if requested_id.is_empty() {
        let base = slugify(&name);
        let mut candidate = base.clone();
        let mut suffix = 2usize;
        while taken_ids.contains(&candidate) {
            candidate = format!("{base}_{suffix}");
            suffix += 1;
        }
        candidate
    } else {
        if is_builtin_id(&requested_id) {
            bail!("Cannot modify built-in template '{requested_id}'");
        }
        requested_id
    };

    let saved = SummaryTemplate {
        id: final_id.clone(),
        name,
        description: template.description.trim().to_string(),
        instructions: template.instructions.trim().to_string(),
        builtin: false,
    };

    let mut next: Vec<SummaryTemplate> = existing_custom
        .into_iter()
        .filter(|t| t.id != final_id)
        .collect();
    next.push(saved.clone());
    save_custom_templates(state_dir, &next)?;
    Ok(saved)
}

/// Delete a custom user template by ID. Returns `true` if removed, `false` if not found.
pub fn delete_template(state_dir: &Path, id: &str) -> Result<bool> {
    let target = id.trim();
    if is_builtin_id(target) {
        bail!("Cannot delete built-in template '{target}'");
    }
    let existing = load_custom_templates(state_dir);
    let orig_len = existing.len();
    let next: Vec<SummaryTemplate> = existing.into_iter().filter(|t| t.id != target).collect();
    if next.len() == orig_len {
        return Ok(false);
    }
    save_custom_templates(state_dir, &next)?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use tempfile::tempdir;

    use super::*;

    #[test]
    fn builtin_templates_cover_expected_ids() {
        let tmp = tempdir().unwrap();
        let all = list_templates(tmp.path());
        let ids: Vec<&str> = all.iter().map(|t| t.id.as_str()).collect();
        assert_eq!(
            ids,
            vec![
                "default",
                "one_on_one",
                "standup",
                "client_call",
                "design_review"
            ]
        );
        assert!(all.iter().all(|t| t.builtin));
        assert!(get_template(tmp.path(), "design_review").is_some());
        assert!(get_template(tmp.path(), "missing").is_none());
    }

    #[test]
    fn custom_template_crud_and_builtin_protection() {
        let tmp = tempdir().unwrap();

        // Create with empty ID -> generates slug
        let created = upsert_template(
            tmp.path(),
            SummaryTemplate {
                id: String::new(),
                name: "Sprint Retrospective".into(),
                description: "What went well and what to improve".into(),
                instructions: "- Group into Went Well, Improve, Actions.".into(),
                builtin: true, // should be forced to false
            },
        )
        .unwrap();
        assert_eq!(created.id, "sprint_retrospective");
        assert!(!created.builtin);

        // Creating another with the same name produces unique slug
        let dup = upsert_template(
            tmp.path(),
            SummaryTemplate {
                id: String::new(),
                name: "Sprint Retrospective".into(),
                description: "Second variant".into(),
                instructions: "- Keep brief.".into(),
                builtin: false,
            },
        )
        .unwrap();
        assert_eq!(dup.id, "sprint_retrospective_2");

        // Update existing custom template
        let updated = upsert_template(
            tmp.path(),
            SummaryTemplate {
                id: created.id.clone(),
                name: "Retro v2".into(),
                description: "Updated".into(),
                instructions: "- Updated instructions.".into(),
                builtin: false,
            },
        )
        .unwrap();
        assert_eq!(updated.id, "sprint_retrospective");
        assert_eq!(updated.name, "Retro v2");
        assert_eq!(
            get_template(tmp.path(), "sprint_retrospective")
                .unwrap()
                .instructions,
            "- Updated instructions."
        );

        // Built-in protection
        assert!(upsert_template(
            tmp.path(),
            SummaryTemplate {
                id: "standup".into(),
                name: "Hacked".into(),
                description: String::new(),
                instructions: String::new(),
                builtin: false,
            }
        )
        .is_err());
        assert!(delete_template(tmp.path(), "default").is_err());

        // Delete custom template
        assert!(delete_template(tmp.path(), "sprint_retrospective").unwrap());
        assert!(!delete_template(tmp.path(), "sprint_retrospective").unwrap());
        assert!(get_template(tmp.path(), "sprint_retrospective").is_none());
        assert_eq!(list_templates(tmp.path()).len(), 6); // 5 builtins + dup
    }
}
