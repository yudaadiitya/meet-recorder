//! Lightweight, zero-extra-dependency RFC 5545 (`.ics` / iCalendar) schedule parser.

use std::collections::HashSet;
use std::fs;
use std::path::Path;

use chrono::{DateTime, Duration, Local, NaiveDate, NaiveDateTime, TimeZone, Utc};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CalendarEvent {
    pub uid: String,
    pub title: String,
    pub start: DateTime<Utc>,
    pub end: Option<DateTime<Utc>>,
    pub start_display: String,
    pub attendees: Vec<String>,
    pub location: Option<String>,
    pub url: Option<String>,
}

/// Unfold RFC 5545 folded lines (`\r\n ` / `\r\n\t` / `\n ` / `\n\t`).
fn unfold_ics_lines(ics_text: &str) -> Vec<String> {
    let mut unfolded: Vec<String> = Vec::new();
    for raw in ics_text.split('\n') {
        let line = raw.strip_suffix('\r').unwrap_or(raw);
        if let Some(cont) = line.strip_prefix(' ').or_else(|| line.strip_prefix('\t')) {
            if let Some(prev) = unfolded.last_mut() {
                prev.push_str(cont);
                continue;
            }
        }
        unfolded.push(line.to_string());
    }
    unfolded
}

/// Split an ICS content line into `(NAME_UPPER, raw_params, value)` on the first unquoted `:`.
fn split_ics_property(line: &str) -> Option<(String, Vec<String>, &str)> {
    let mut in_quotes = false;
    let mut colon_idx = None;
    for (idx, ch) in line.char_indices() {
        match ch {
            '"' => in_quotes = !in_quotes,
            ':' if !in_quotes => {
                colon_idx = Some(idx);
                break;
            }
            _ => {}
        }
    }
    let idx = colon_idx?;
    let head = &line[..idx];
    let value = &line[idx + 1..];

    let mut parts = Vec::new();
    let mut start = 0;
    in_quotes = false;
    for (i, ch) in head.char_indices() {
        match ch {
            '"' => in_quotes = !in_quotes,
            ';' if !in_quotes => {
                parts.push(head[start..i].to_string());
                start = i + 1;
            }
            _ => {}
        }
    }
    parts.push(head[start..].to_string());

    let name = parts.first()?.trim().to_ascii_uppercase();
    if name.is_empty() {
        return None;
    }
    let params = parts.into_iter().skip(1).collect();
    Some((name, params, value))
}

fn find_param(params: &[String], key: &str) -> Option<String> {
    for p in params {
        if let Some((k, v)) = p.split_once('=') {
            if k.trim().eq_ignore_ascii_case(key) {
                let trimmed = v.trim();
                let unquoted = trimmed
                    .strip_prefix('"')
                    .and_then(|s| s.strip_suffix('"'))
                    .unwrap_or(trimmed);
                return Some(unquoted.to_string());
            }
        }
    }
    None
}

fn unescape_ics_text(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut chars = input.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\\' {
            match chars.next() {
                Some('n') | Some('N') => out.push('\n'),
                Some(',') => out.push(','),
                Some(';') => out.push(';'),
                Some('\\') => out.push('\\'),
                Some(other) => {
                    out.push('\\');
                    out.push(other);
                }
                None => out.push('\\'),
            }
        } else {
            out.push(c);
        }
    }
    out
}

fn parse_ics_datetime(value: &str, params: &[String]) -> Option<DateTime<Utc>> {
    let v = value.trim();
    if v.is_empty() {
        return None;
    }

    // UTC form: YYYYMMDDTHHMMSSZ
    if v.ends_with('Z') || v.ends_with('z') {
        let trimmed = &v[..v.len() - 1];
        if let Ok(ndt) = NaiveDateTime::parse_from_str(trimmed, "%Y%m%dT%H%M%S") {
            return Some(DateTime::<Utc>::from_naive_utc_and_offset(ndt, Utc));
        }
        return None;
    }

    let tzid = find_param(params, "TZID");
    let tz_is_utc = tzid
        .as_deref()
        .map(|z| {
            let up = z.trim().to_ascii_uppercase();
            matches!(up.as_str(), "UTC" | "GMT" | "ETC/UTC" | "ETC/GMT" | "Z")
        })
        .unwrap_or(false);

    // Date-time form: YYYYMMDDTHHMMSS
    if let Ok(ndt) = NaiveDateTime::parse_from_str(v, "%Y%m%dT%H%M%S") {
        if tz_is_utc {
            return Some(DateTime::<Utc>::from_naive_utc_and_offset(ndt, Utc));
        }
        let local_dt = Local
            .from_local_datetime(&ndt)
            .earliest()
            .or_else(|| Local.from_local_datetime(&ndt).latest());
        return local_dt
            .map(|dt| dt.with_timezone(&Utc))
            .or_else(|| Some(DateTime::<Utc>::from_naive_utc_and_offset(ndt, Utc)));
    }

    // All-day date form: YYYYMMDD
    if let Ok(date) = NaiveDate::parse_from_str(v, "%Y%m%d") {
        let ndt = date.and_hms_opt(0, 0, 0)?;
        if tz_is_utc {
            return Some(DateTime::<Utc>::from_naive_utc_and_offset(ndt, Utc));
        }
        let local_dt = Local
            .from_local_datetime(&ndt)
            .earliest()
            .or_else(|| Local.from_local_datetime(&ndt).latest());
        return local_dt
            .map(|dt| dt.with_timezone(&Utc))
            .or_else(|| Some(DateTime::<Utc>::from_naive_utc_and_offset(ndt, Utc)));
    }

    None
}

fn parse_attendee(value: &str, params: &[String]) -> Option<String> {
    if let Some(cn) = find_param(params, "CN") {
        let clean = unescape_ics_text(&cn).trim().to_string();
        if !clean.is_empty() {
            return Some(clean);
        }
    }
    let raw = value.trim();
    let stripped = if raw.len() >= 7 && raw[..7].eq_ignore_ascii_case("mailto:") {
        &raw[7..]
    } else {
        raw
    };
    let clean = stripped.trim().to_string();
    if clean.is_empty() {
        None
    } else {
        Some(clean)
    }
}

#[derive(Default)]
struct RawEvent {
    uid: Option<String>,
    summary: Option<String>,
    dtstart: Option<DateTime<Utc>>,
    dtend: Option<DateTime<Utc>>,
    attendees: Vec<String>,
    attendee_seen: HashSet<String>,
    location: Option<String>,
    url: Option<String>,
    cancelled: bool,
}

impl RawEvent {
    fn into_calendar_event(self, now: DateTime<Utc>, window_end: DateTime<Utc>) -> Option<CalendarEvent> {
        if self.cancelled {
            return None;
        }
        let start = self.dtstart?;
        let effective_end = self.dtend.unwrap_or(start);
        if effective_end < now || start > window_end {
            return None;
        }
        let title = self
            .summary
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("Untitled meeting")
            .to_string();
        let uid = self
            .uid
            .filter(|u| !u.trim().is_empty())
            .unwrap_or_else(|| format!("{}-{}", start.timestamp(), title));
        let local_start = start.with_timezone(&Local);
        let start_display = local_start.format("%Y-%m-%d %H:%M").to_string();
        Some(CalendarEvent {
            uid,
            title,
            start,
            end: self.dtend,
            start_display,
            attendees: self.attendees,
            location: self.location,
            url: self.url,
        })
    }
}

/// Parse RFC 5545 `.ics` events occurring within `[now, now + days_ahead]` (including ongoing events).
pub fn parse_ics_events(ics_text: &str, now: DateTime<Utc>, days_ahead: i64) -> Vec<CalendarEvent> {
    let window_end = now + Duration::days(days_ahead.max(0));
    let lines = unfold_ics_lines(ics_text);

    let mut events = Vec::new();
    let mut current: Option<RawEvent> = None;
    let mut subcomponent_depth: usize = 0;

    for line in lines {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Some((name, params, value)) = split_ics_property(&line) else {
            continue;
        };

        if name == "BEGIN" {
            let comp = value.trim().to_ascii_uppercase();
            if comp == "VEVENT" {
                current = Some(RawEvent::default());
                subcomponent_depth = 0;
            } else if current.is_some() {
                subcomponent_depth += 1;
            }
            continue;
        }

        if name == "END" {
            let comp = value.trim().to_ascii_uppercase();
            if comp == "VEVENT" {
                if let Some(ev) = current.take() {
                    if let Some(cal_ev) = ev.into_calendar_event(now, window_end) {
                        events.push(cal_ev);
                    }
                }
                subcomponent_depth = 0;
            } else if current.is_some() && subcomponent_depth > 0 {
                subcomponent_depth -= 1;
            }
            continue;
        }

        // Ignore properties from nested subcomponents (e.g. VALARM).
        if subcomponent_depth > 0 {
            continue;
        }

        let Some(ref mut ev) = current else {
            continue;
        };

        match name.as_str() {
            "UID" => {
                let u = value.trim();
                if !u.is_empty() {
                    ev.uid = Some(u.to_string());
                }
            }
            "SUMMARY" => {
                let s = unescape_ics_text(value).replace('\n', " ");
                let s = s.trim().to_string();
                if !s.is_empty() {
                    ev.summary = Some(s);
                }
            }
            "DTSTART" => {
                ev.dtstart = parse_ics_datetime(value, &params);
            }
            "DTEND" => {
                ev.dtend = parse_ics_datetime(value, &params);
            }
            "ATTENDEE" => {
                if let Some(att) = parse_attendee(value, &params) {
                    let key = att.to_ascii_lowercase();
                    if ev.attendee_seen.insert(key) {
                        ev.attendees.push(att);
                    }
                }
            }
            "LOCATION" => {
                let loc = unescape_ics_text(value).trim().to_string();
                if !loc.is_empty() {
                    ev.location = Some(loc);
                }
            }
            "URL" => {
                let u = value.trim().to_string();
                if !u.is_empty() {
                    ev.url = Some(u);
                }
            }
            "STATUS" if value.trim().eq_ignore_ascii_case("CANCELLED") => {
                ev.cancelled = true;
            }
            _ => {}
        }
    }

    events.sort_by(|a, b| a.start.cmp(&b.start).then_with(|| a.title.cmp(&b.title)));
    events
}

/// Read an `.ics` file from disk and parse upcoming events; returns empty if missing or unreadable.
pub fn load_upcoming_schedule(ics_path: Option<&str>, days_ahead: i64) -> Vec<CalendarEvent> {
    let Some(path_str) = ics_path.map(str::trim).filter(|s| !s.is_empty()) else {
        return Vec::new();
    };
    let path = Path::new(path_str);
    let Ok(raw) = fs::read_to_string(path) else {
        return Vec::new();
    };
    parse_ics_events(&raw, Utc::now(), days_ahead)
}

#[cfg(test)]
mod tests {
    use chrono::TimeZone;

    use super::*;

    #[test]
    fn parses_folded_lines_attendees_location_and_url() {
        let ics = concat!(
            "BEGIN:VCALENDAR\r\n",
            "VERSION:2.0\r\n",
            "BEGIN:VEVENT\r\n",
            "UID:evt-1@meetrec\r\n",
            "SUMMARY:Q4 Architecture & Platform\r\n",
            "  Review Sync\r\n",
            "DTSTART:20261217T100000Z\r\n",
            "DTEND:20261217T110000Z\r\n",
            "ATTENDEE;CUTYPE=INDIVIDUAL;CN=\"Rina, Putri\":mailto:rina@acme.io\r\n",
            "ATTENDEE:MAILTO:dimas@acme.io\r\n",
            "ATTENDEE;CN=Rina\\, Putri:mailto:rina@acme.io\r\n",
            "LOCATION:Room 4A\\, Jakarta\r\n",
            "URL:https://meet.google.com/abc-defg-hij\r\n",
            "BEGIN:VALARM\r\n",
            "ACTION:DISPLAY\r\n",
            "SUMMARY:Alarm should not overwrite event summary\r\n",
            "END:VALARM\r\n",
            "END:VEVENT\r\n",
            "END:VCALENDAR\r\n"
        );

        let now = Utc.with_ymd_and_hms(2026, 12, 17, 9, 0, 0).unwrap();
        let events = parse_ics_events(ics, now, 7);
        assert_eq!(events.len(), 1);
        let ev = &events[0];
        assert_eq!(ev.uid, "evt-1@meetrec");
        assert_eq!(ev.title, "Q4 Architecture & Platform Review Sync");
        assert_eq!(
            ev.start,
            Utc.with_ymd_and_hms(2026, 12, 17, 10, 0, 0).unwrap()
        );
        assert_eq!(
            ev.end,
            Some(Utc.with_ymd_and_hms(2026, 12, 17, 11, 0, 0).unwrap())
        );
        assert_eq!(
            ev.attendees,
            vec!["Rina, Putri".to_string(), "dimas@acme.io".to_string()]
        );
        assert_eq!(ev.location.as_deref(), Some("Room 4A, Jakarta"));
        assert_eq!(
            ev.url.as_deref(),
            Some("https://meet.google.com/abc-defg-hij")
        );
    }

    #[test]
    fn handles_tzid_and_local_timestamps_and_utc_tzid() {
        let local_start = Local
            .with_ymd_and_hms(2026, 12, 18, 14, 30, 0)
            .unwrap()
            .with_timezone(&Utc);
        let utc_start = Utc.with_ymd_and_hms(2026, 12, 18, 12, 0, 0).unwrap();
        let now = local_start.min(utc_start) - Duration::hours(2);

        let ics = concat!(
            "BEGIN:VCALENDAR\n",
            "BEGIN:VEVENT\n",
            "UID:local-1\n",
            "SUMMARY:Design Review\n",
            "DTSTART;TZID=\"Asia/Jakarta\":20261218T143000\n",
            "DTEND;TZID=Asia/Jakarta:20261218T153000\n",
            "END:VEVENT\n",
            "BEGIN:VEVENT\n",
            "UID:utc-tzid\n",
            "SUMMARY:Global Standup\n",
            "DTSTART;TZID=Etc/UTC:20261218T120000\n",
            "END:VEVENT\n",
            "END:VCALENDAR\n"
        );

        let events = parse_ics_events(ics, now, 3);
        assert_eq!(events.len(), 2);
        let local_ev = events.iter().find(|e| e.uid == "local-1").unwrap();
        assert_eq!(local_ev.start, local_start);
        assert_eq!(local_ev.end, Some(local_start + Duration::hours(1)));

        let utc_ev = events.iter().find(|e| e.uid == "utc-tzid").unwrap();
        assert_eq!(
            utc_ev.start,
            Utc.with_ymd_and_hms(2026, 12, 18, 12, 0, 0).unwrap()
        );
    }

    #[test]
    fn filters_by_date_window_cancelled_and_sorts_chronologically() {
        let now = Utc.with_ymd_and_hms(2026, 12, 17, 10, 0, 0).unwrap();
        let ics = concat!(
            "BEGIN:VCALENDAR\r\n",
            "BEGIN:VEVENT\r\n",
            "UID:past\r\n",
            "SUMMARY:Ended Earlier\r\n",
            "DTSTART:20261217T080000Z\r\n",
            "DTEND:20261217T090000Z\r\n",
            "END:VEVENT\r\n",
            "BEGIN:VEVENT\r\n",
            "UID:ongoing\r\n",
            "SUMMARY:Ongoing Sync\r\n",
            "DTSTART:20261217T093000Z\r\n",
            "DTEND:20261217T103000Z\r\n",
            "END:VEVENT\r\n",
            "BEGIN:VEVENT\r\n",
            "UID:later\r\n",
            "SUMMARY:Tomorrow Planning\r\n",
            "DTSTART:20261218T090000Z\r\n",
            "DTEND:20261218T100000Z\r\n",
            "END:VEVENT\r\n",
            "BEGIN:VEVENT\r\n",
            "UID:cancelled\r\n",
            "SUMMARY:Cancelled Call\r\n",
            "DTSTART:20261217T110000Z\r\n",
            "STATUS:CANCELLED\r\n",
            "END:VEVENT\r\n",
            "BEGIN:VEVENT\r\n",
            "UID:too-far\r\n",
            "SUMMARY:Next Month Review\r\n",
            "DTSTART:20270115T090000Z\r\n",
            "END:VEVENT\r\n",
            "END:VCALENDAR\r\n"
        );

        let events = parse_ics_events(ics, now, 7);
        let ids: Vec<&str> = events.iter().map(|e| e.uid.as_str()).collect();
        assert_eq!(ids, vec!["ongoing", "later"]);
    }
}
