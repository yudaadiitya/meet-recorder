//! Cross-OS meeting application detector (macOS, Windows, Linux).
//! Matches running process names against configured meeting apps using lightweight
//! OS-native commands (`ps -eo comm=` on Unix, `tasklist /FO CSV /NH` on Windows).

use std::collections::HashSet;
use std::process::Command;

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DetectedMeetingApp {
    pub app_id: String,
    pub display_name: String,
    pub process_name: String,
}

struct MeetingAppSpec {
    app_id: &'static str,
    display_name: &'static str,
    aliases: &'static [&'static str],
    process_names: &'static [&'static str],
}

const KNOWN_MEETING_APPS: &[MeetingAppSpec] = &[
    MeetingAppSpec {
        app_id: "zoom",
        display_name: "Zoom",
        aliases: &["zoom", "zoom.us"],
        process_names: &["zoom.us", "zoom", "zoom.exe", "caphost"],
    },
    MeetingAppSpec {
        app_id: "teams",
        display_name: "Microsoft Teams",
        aliases: &["microsoft teams", "teams", "ms-teams", "microsoft_teams"],
        process_names: &["teams", "ms-teams", "ms-teams.exe", "microsoft teams"],
    },
    MeetingAppSpec {
        app_id: "slack",
        display_name: "Slack",
        aliases: &["slack"],
        process_names: &["slack", "slack.exe"],
    },
    MeetingAppSpec {
        app_id: "discord",
        display_name: "Discord",
        aliases: &["discord"],
        process_names: &["discord", "discord.exe"],
    },
    MeetingAppSpec {
        app_id: "lark",
        display_name: "Lark",
        aliases: &["lark", "feishu"],
        process_names: &["lark", "feishu", "lark.exe"],
    },
    MeetingAppSpec {
        app_id: "webex",
        display_name: "Webex",
        aliases: &["webex", "ciscowebex"],
        process_names: &["webex", "ciscowebex", "webexmta"],
    },
    MeetingAppSpec {
        app_id: "facetime",
        display_name: "FaceTime",
        aliases: &["facetime"],
        process_names: &["facetime", "avconferenced"],
    },
];

fn extract_process_basename(raw: &str) -> &str {
    let trimmed = raw.trim().trim_matches('"').trim_end_matches(['/', '\\']);
    trimmed
        .rsplit(['/', '\\'])
        .find(|part| !part.is_empty())
        .unwrap_or(trimmed)
        .trim()
}

fn is_app_enabled(spec: &MeetingAppSpec, enabled_normalized: &HashSet<String>) -> bool {
    if enabled_normalized.contains(&spec.display_name.to_ascii_lowercase())
        || enabled_normalized.contains(spec.app_id)
    {
        return true;
    }
    spec.aliases
        .iter()
        .any(|alias| enabled_normalized.contains(*alias))
}

/// Pure cross-OS matching logic against running process names, filtered by `enabled_apps`
/// and deduplicated by `display_name`.
pub fn detect_meeting_apps_from_names(
    running_processes: &[String],
    enabled_apps: &[String],
) -> Vec<DetectedMeetingApp> {
    if enabled_apps.is_empty() || running_processes.is_empty() {
        return Vec::new();
    }

    let enabled_normalized: HashSet<String> = enabled_apps
        .iter()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .collect();

    if enabled_normalized.is_empty() {
        return Vec::new();
    }

    let mut seen_display_names = HashSet::new();
    let mut detected = Vec::new();

    for spec in KNOWN_MEETING_APPS {
        if !is_app_enabled(spec, &enabled_normalized) {
            continue;
        }
        for raw_proc in running_processes {
            let basename = extract_process_basename(raw_proc);
            if basename.is_empty() {
                continue;
            }
            let lower = basename.to_ascii_lowercase();
            if spec.process_names.contains(&lower.as_str())
                && seen_display_names.insert(spec.display_name)
            {
                detected.push(DetectedMeetingApp {
                    app_id: spec.app_id.to_string(),
                    display_name: spec.display_name.to_string(),
                    process_name: basename.to_string(),
                });
                break;
            }
        }
    }

    detected
}

#[cfg(any(unix, test))]
fn parse_ps_comm_output(stdout: &str) -> Vec<String> {
    stdout
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .map(ToString::to_string)
        .collect()
}

#[cfg(any(windows, test))]
fn parse_tasklist_csv(stdout: &str) -> Vec<String> {
    stdout
        .lines()
        .filter_map(|line| {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                return None;
            }
            let image_name = if let Some(rest) = trimmed.strip_prefix('"') {
                rest.split('"').next().unwrap_or("").trim()
            } else {
                trimmed.split(',').next().unwrap_or("").trim()
            };
            if image_name.is_empty() {
                None
            } else {
                Some(image_name.to_string())
            }
        })
        .collect()
}

/// List running process executable names using lightweight OS-native commands.
pub fn list_running_process_names() -> Vec<String> {
    #[cfg(unix)]
    {
        let Ok(output) = Command::new("ps").args(["-eo", "comm="]).output() else {
            return Vec::new();
        };
        if !output.status.success() {
            return Vec::new();
        }
        parse_ps_comm_output(&String::from_utf8_lossy(&output.stdout))
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let Ok(output) = Command::new("tasklist")
            .args(["/FO", "CSV", "/NH"])
            .creation_flags(CREATE_NO_WINDOW)
            .output()
        else {
            return Vec::new();
        };
        if !output.status.success() {
            return Vec::new();
        }
        parse_tasklist_csv(&String::from_utf8_lossy(&output.stdout))
    }
    #[cfg(not(any(unix, windows)))]
    {
        Vec::new()
    }
}

/// Detect currently running meeting apps that match `enabled_apps`.
pub fn detect_running_meetings(enabled_apps: &[String]) -> Vec<DetectedMeetingApp> {
    if enabled_apps.is_empty() {
        return Vec::new();
    }
    let running = list_running_process_names();
    detect_meeting_apps_from_names(&running, enabled_apps)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(items: &[&str]) -> Vec<String> {
        items.iter().map(|v| (*v).to_string()).collect()
    }

    #[test]
    fn detects_cross_os_meeting_apps_and_full_paths() {
        let running = s(&[
            "/Applications/zoom.us.app/Contents/MacOS/zoom.us",
            "C:\\Program Files\\Teams\\ms-teams.exe",
            "/usr/bin/slack",
            "Discord.exe",
            "/Applications/LarkSuite.app/Contents/MacOS/Lark",
            "CiscoWebex",
            "/usr/libexec/avconferenced",
        ]);
        let enabled = s(&[
            "Zoom",
            "Microsoft Teams",
            "Slack",
            "Discord",
            "Lark",
            "Webex",
            "FaceTime",
        ]);

        let detected = detect_meeting_apps_from_names(&running, &enabled);
        let names: Vec<&str> = detected.iter().map(|d| d.display_name.as_str()).collect();
        assert_eq!(
            names,
            vec![
                "Zoom",
                "Microsoft Teams",
                "Slack",
                "Discord",
                "Lark",
                "Webex",
                "FaceTime",
            ]
        );
        assert_eq!(detected[0].app_id, "zoom");
        assert_eq!(detected[0].process_name, "zoom.us");
        assert_eq!(detected[1].process_name, "ms-teams.exe");
        assert_eq!(detected[4].process_name, "Lark");
    }

    #[test]
    fn matching_is_case_insensitive_for_processes_and_enabled_apps() {
        let running = s(&["ZOOM.EXE", "FeIsHu", "WebExMTA"]);
        let enabled = s(&["zoom", "lark", "WEBEX"]);

        let detected = detect_meeting_apps_from_names(&running, &enabled);
        assert_eq!(detected.len(), 3);
        assert_eq!(detected[0].display_name, "Zoom");
        assert_eq!(detected[1].display_name, "Lark");
        assert_eq!(detected[2].display_name, "Webex");
    }

    #[test]
    fn filters_by_enabled_apps_and_handles_empty() {
        let running = s(&["zoom.us", "slack", "discord", "caphost"]);
        assert!(detect_meeting_apps_from_names(&running, &[]).is_empty());

        let only_slack = detect_meeting_apps_from_names(&running, &s(&["Slack", "Google Meet"]));
        assert_eq!(
            only_slack,
            vec![DetectedMeetingApp {
                app_id: "slack".into(),
                display_name: "Slack".into(),
                process_name: "slack".into(),
            }]
        );
    }

    #[test]
    fn deduplicates_multiple_processes_by_display_name() {
        let running = s(&[
            "zoom.us",
            "caphost",
            "Zoom.exe",
            "FaceTime",
            "avconferenced",
            "teams",
            "Microsoft Teams",
        ]);
        let enabled = s(&["Zoom", "FaceTime", "Microsoft Teams"]);
        let detected = detect_meeting_apps_from_names(&running, &enabled);

        assert_eq!(detected.len(), 3);
        assert_eq!(detected[0].display_name, "Zoom");
        assert_eq!(detected[0].process_name, "zoom.us");
        assert_eq!(detected[1].display_name, "Microsoft Teams");
        assert_eq!(detected[1].process_name, "teams");
        assert_eq!(detected[2].display_name, "FaceTime");
        assert_eq!(detected[2].process_name, "FaceTime");
    }

    #[test]
    fn avoids_partial_false_positives() {
        let running = s(&["teamspeak", "zoomer", "slackware-update"]);
        let enabled = s(&["Zoom", "Microsoft Teams", "Slack"]);
        assert!(detect_meeting_apps_from_names(&running, &enabled).is_empty());
    }

    #[test]
    fn parses_unix_ps_and_windows_tasklist_outputs() {
        let ps_out = "/sbin/launchd\n  /Applications/Slack.app/Contents/MacOS/Slack  \n\n";
        assert_eq!(
            parse_ps_comm_output(ps_out),
            vec![
                "/sbin/launchd".to_string(),
                "/Applications/Slack.app/Contents/MacOS/Slack".to_string()
            ]
        );

        let csv_out = "\"System Idle Process\",\"0\",\"Services\",\"0\",\"8 K\"\r\n\"Zoom.exe\",\"4210\",\"Console\",\"1\",\"120,000 K\"\r\n";
        assert_eq!(
            parse_tasklist_csv(csv_out),
            vec!["System Idle Process".to_string(), "Zoom.exe".to_string()]
        );
    }
}
