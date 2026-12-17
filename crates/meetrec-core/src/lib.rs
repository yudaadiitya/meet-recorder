//! `meetrec-core`: Pure-Rust cross-platform meeting recorder core library (no Python).

pub mod assist;
pub mod audio;
pub mod config_files;
pub mod detector;
pub mod doctor;
pub mod export;
pub mod history;
pub mod llm;
pub mod mcp;
pub mod models;
pub mod paths;
pub mod pipeline;
pub mod redact;
pub mod routines;
pub mod schedule;
pub mod search;
pub mod session;
pub mod settings;
pub mod stt;
pub mod summarize;
pub mod templates;
pub mod voices;

#[cfg(test)]
mod tests {
    use std::collections::HashSet;
    use std::io::Cursor;

    use chrono::Utc;
    use tempfile::tempdir;

    use crate::audio::echo_gate::{apply_echo_gate, collapse_repeats, is_noise_text};
    use crate::audio::wav::{read_wav_mono, repair_wav_header, resample_linear, write_wav_mono_i16};
    use crate::export::{build_export, to_html, to_markdown};
    use crate::history::{action_items, chapters, parse_time, transcript_slice};
    use crate::llm::{extract_json_object, strict_schema};
    use crate::mcp::serve_stdio;
    use crate::redact::Redactor;
    use crate::search::{search_meetings, SearchIndex, INDEX_FILENAME};
    use crate::session::{
        scan_meetings, ActionItem, Anchor, Annotations, Chapter, Evidence, Segment, SessionMeta,
        SummaryDoc, TranscriptDoc,
    };
    use crate::settings::{load_settings, save_settings, Settings};
    use crate::stt::{apply_corrections, build_prompt, default_prompt_for, load_corrections};
    use crate::summarize::validate_chapters;
    use crate::voices::{save_voices, suggest_speakers, SessionVoices};

    fn make_session(
        root: &std::path::Path,
        id: &str,
        title: &str,
        visibility: &str,
        segments: Vec<Segment>,
        summary: Option<SummaryDoc>,
    ) -> std::path::PathBuf {
        let dir = root.join(id);
        std::fs::create_dir_all(&dir).unwrap();
        let now = Utc::now();
        let meta = SessionMeta {
            schema: 1,
            id: id.into(),
            app: "chrome".into(),
            visibility: Some(visibility.into()),
            status: "recorded".into(),
            started_at: now - chrono::Duration::minutes(30),
            ended_at: Some(now),
            title: Some(title.into()),
        };
        std::fs::write(dir.join("meta.json"), serde_json::to_string(&meta).unwrap()).unwrap();
        let tx = TranscriptDoc {
            schema: "meetrec.transcript.v1".into(),
            session_id: id.into(),
            title: Some(title.into()),
            attendees: vec!["Rina".into(), "Dimas".into()],
            segments,
        };
        std::fs::write(
            dir.join("transcript.json"),
            serde_json::to_string(&tx).unwrap(),
        )
        .unwrap();
        if let Some(s) = summary {
            std::fs::write(dir.join("summary.json"), serde_json::to_string(&s).unwrap()).unwrap();
        }
        dir
    }

    #[test]
    fn redactor_masks_and_restores_nested_json() {
        let mut r = Redactor::new(vec!["Acme Corp".into()]);
        let masked = r.redact("Email budi@acme.io at Acme Corp or https://secret.dev/doc");
        assert!(!masked.contains("budi@acme.io"));
        assert!(!masked.contains("Acme Corp"));
        assert!(!masked.contains("https://secret.dev/doc"));
        let val = serde_json::json!({
            "title": masked,
            "chapters": [{"title": "Talk with [RAHASIA_1]", "summary": "Send to [EMAIL_1]"}]
        });
        let restored = r.restore_value(val);
        assert_eq!(restored["chapters"][0]["title"], "Talk with Acme Corp");
        assert_eq!(restored["chapters"][0]["summary"], "Send to budi@acme.io");
    }

    #[test]
    fn fts5_search_respects_privacy_fuzzy_and_cross_item_ranking() {
        let tmp = tempdir().unwrap();
        let sessions = tmp.path().join("sessions");
        let state = tmp.path().join("state");

        let pub_dir = make_session(
            &sessions,
            "2026-12-10T09-00-00_chrome",
            "Platform Launch",
            "tim",
            vec![
                Segment {
                    id: Some(0),
                    start: 5.0,
                    end: 10.0,
                    text: "We will deploy staging tomorrow".into(),
                    speaker: "Speaker 1".into(),
                },
                Segment {
                    id: Some(1),
                    start: 15.0,
                    end: 20.0,
                    text: "Secret salary adjustment off record".into(),
                    speaker: "You".into(),
                },
            ],
            Some(SummaryDoc {
                status: "ok".into(),
                title: Some("Platform Launch".into()),
                summary: vec!["Staging deploy approved".into()],
                chapters: vec![Chapter {
                    title: "Staging Plan".into(),
                    start: "00:00:00".into(),
                    end: "00:01:00".into(),
                    summary: "Migration checklist".into(),
                }],
                decisions: vec!["Ship Friday".into()],
                action_items: vec![
                    ActionItem {
                        id: "A1".into(),
                        title: "Verify migration".into(),
                        description: "Run smoke tests".into(),
                        mentioned_owner: Some("Rina".into()),
                        due: Some("2026-12-18".into()),
                        target: "sprint".into(),
                        priority: Some("High".into()),
                        confidence: 0.9,
                        evidence: Evidence {
                            quote: "deploy staging".into(),
                            at: "00:00:05".into(),
                        },
                        include: true,
                        done: false,
                    },
                    ActionItem {
                        id: "A2".into(),
                        title: "Unticked xyzzy item".into(),
                        description: String::new(),
                        mentioned_owner: None,
                        due: None,
                        target: "pribadi".into(),
                        priority: None,
                        confidence: 0.5,
                        evidence: Evidence::default(),
                        include: false,
                        done: false,
                    },
                ],
                ..Default::default()
            }),
        );
        Annotations {
            schema: 1,
            speakers: [("Speaker 1".into(), "Rina".into())].into_iter().collect(),
            edits: Default::default(),
            off_record: vec![Anchor {
                start: 15.0,
                end: 20.0,
                text: "Secret salary".into(),
            }],
        }
        .save(&pub_dir)
        .unwrap();

        make_session(
            &sessions,
            "2026-12-11T09-00-00_manual",
            "Private Review",
            "privat",
            vec![Segment {
                id: Some(0),
                start: 1.0,
                end: 3.0,
                text: "migrasia migrasib migrasic migrasid compensation".into(),
                speaker: "You".into(),
            }],
            None,
        );

        let all = scan_meetings(std::slice::from_ref(&sessions), None, true, None);
        let mut idx = SearchIndex::open(&state.join(INDEX_FILENAME)).unwrap();
        let st1 = idx.sync(&all, true).unwrap();
        assert_eq!(st1.indexed, 2);
        let st2 = idx.sync(&all, true).unwrap();
        assert_eq!(st2.skipped, 2);

        // Privacy checks
        assert!(idx.search("salary", None, true, 10).unwrap().is_empty());
        assert!(idx.search("xyzzy", None, true, 10).unwrap().is_empty());
        assert!(idx.search("compensation", None, false, 10).unwrap().is_empty());
        assert_eq!(idx.search("compensation", None, true, 10).unwrap().len(), 1);

        // Prefix, cross-item, and fuzzy fallback
        let pub_meetings = scan_meetings(&[sessions], None, false, None);
        let hits = search_meetings(&pub_meetings, "stag", 10, Some(&state), false).unwrap();
        assert!(!hits.is_empty());
        let cross = search_meetings(&pub_meetings, "platform migration", 10, Some(&state), false).unwrap();
        assert!(!cross.is_empty());
        let fuzzy = search_meetings(&pub_meetings, "stagging", 10, Some(&state), false).unwrap();
        assert!(!fuzzy.is_empty());
    }

    #[test]
    fn time_parsing_slicing_export_and_mcp_stdio() {
        assert_eq!(parse_time("45").unwrap(), 45.0);
        assert_eq!(parse_time("02:30").unwrap(), 150.0);
        assert_eq!(parse_time("01:02:03").unwrap(), 3723.0);
        assert!(parse_time("00:99").is_err());

        let tmp = tempdir().unwrap();
        let state = tmp.path().join("state");
        let sessions = state.join("sessions");
        make_session(
            &sessions,
            "m1",
            "Design Sync",
            "tim",
            vec![
                Segment {
                    id: Some(0),
                    start: 10.0,
                    end: 15.0,
                    text: "Opening agenda".into(),
                    speaker: "Rina".into(),
                },
                Segment {
                    id: Some(1),
                    start: 70.0,
                    end: 75.0,
                    text: "API design details".into(),
                    speaker: "You".into(),
                },
            ],
            Some(SummaryDoc {
                status: "ok".into(),
                title: Some("Design Sync".into()),
                summary: vec!["Aligned on API".into()],
                chapters: vec![
                    Chapter {
                        title: "Intro".into(),
                        start: "00:00:00".into(),
                        end: "00:01:00".into(),
                        summary: "Agenda".into(),
                    },
                    Chapter {
                        title: "API".into(),
                        start: "00:01:00".into(),
                        end: "00:02:00".into(),
                        summary: "Endpoints".into(),
                    },
                ],
                decisions: vec!["Use REST".into()],
                action_items: vec![],
                ..Default::default()
            }),
        );

        let ms = scan_meetings(&[sessions], None, false, None);
        assert_eq!(chapters(&ms[0]).len(), 2);
        let ch2 = transcript_slice(&ms[0], None, None, None, Some(2)).unwrap();
        assert_eq!(ch2.len(), 1);
        assert_eq!(ch2[0].text, "API design details");

        let exp = build_export(&ms[0], true, Some(2)).unwrap();
        let md = to_markdown(&exp);
        assert!(md.contains("## Chapters") && md.contains("API design details") && !md.contains("Opening agenda"));
        assert!(to_html(&exp).contains("<h2>Chapters</h2>"));

        // MCP JSON-RPC stdio round-trip
        let reqs = concat!(
            r#"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#, "\n",
            r#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#, "\n",
            r#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_chapters","arguments":{"meeting_id":"m1"}}}"#, "\n"
        );
        let mut out = Vec::new();
        serve_stdio(Cursor::new(reqs), &mut out, &state, &Settings::default(), false).unwrap();
        let lines: Vec<String> = String::from_utf8(out).unwrap().lines().map(str::to_string).collect();
        assert_eq!(lines.len(), 3);
        assert!(lines[2].contains("Endpoints"));
    }

    #[test]
    fn wav_echo_gate_stt_chapters_and_voice_suggestions() {
        let tmp = tempdir().unwrap();
        let wav = tmp.path().join("tone.wav");
        let samples: Vec<f32> = (0..1600).map(|i| (i as f32 * 0.05).sin() * 0.5).collect();
        write_wav_mono_i16(&wav, &samples, 16_000).unwrap();
        let (read_back, rate) = read_wav_mono(&wav).unwrap();
        assert_eq!(rate, 16_000);
        assert_eq!(read_back.len(), 1600);
        assert_eq!(resample_linear(&read_back, 16_000, 8_000).len(), 800);
        assert!(repair_wav_header(&wav).unwrap() >= 3200);

        // Echo gate mutes bleed-only mic frames
        let sys = vec![0.4_f32; 3200];
        let mic = vec![0.1_f32; 3200];
        let (gated, muted_frac) = apply_echo_gate(&mic, &sys, 16_000, 8.0);
        assert!(muted_frac > 0.9);
        assert!(gated.iter().all(|&x| x == 0.0));

        assert!(is_noise_text("[Musik]"));
        assert_eq!(collapse_repeats("hai hai hai hai hai hai hai", 6, 3), "hai hai hai");

        let vocab = tmp.path().join("vocab.txt");
        std::fs::write(&vocab, "Kubernetes <= kuber netis\n").unwrap();
        let rules = load_corrections(&vocab);
        assert_eq!(apply_corrections("deploy ke kuber netis", &rules), "deploy ke Kubernetes");
        assert_eq!(default_prompt_for("auto"), "");
        assert_eq!(build_prompt("", &["Rust".into(), "Tauri".into()], 100), "Rust, Tauri");

        // Chapter validation drops out-of-range & inverted timestamps
        let valid = validate_chapters(Some(&serde_json::json!([
            {"title": "Good", "start": "00:00:00", "end": "00:01:00", "summary": "ok"},
            {"title": "BadSec", "start": "00:01:99", "end": "00:02:00", "summary": "bad"},
            {"title": "Inverted", "start": "00:05:00", "end": "00:02:00", "summary": "bad"}
        ])));
        assert_eq!(valid.len(), 1);
        assert_eq!(valid[0].title, "Good");

        // LLM helpers + Settings round-trip
        assert_eq!(
            extract_json_object("```json\n{\"a\": 1}\n```").unwrap()["a"],
            1
        );
        let s = strict_schema(&serde_json::json!({"type":"object","properties":{"x":{"type":"string"}}}));
        assert_eq!(s["additionalProperties"], false);

        let cfg = Settings {
            stt_language: Some("en".into()),
            ..Default::default()
        };
        save_settings(tmp.path(), &cfg).unwrap();
        assert_eq!(load_settings(tmp.path()).effective_stt_language(), "en");

        // Voice suggestion matching
        let sessions = tmp.path().join("sessions");
        let m_known = make_session(&sessions, "s1", "Known", "tim", vec![], None);
        let m_new = make_session(&sessions, "s2", "New", "tim", vec![], None);
        save_voices(
            &m_known,
            &SessionVoices {
                schema: 1,
                labels: [
                    ("Speaker 1".into(), vec![1.0, 0.0, 0.0]),
                    ("Speaker 2".into(), vec![0.0, 1.0, 0.0]),
                ]
                .into_iter()
                .collect(),
                rejected: Default::default(),
            },
        )
        .unwrap();
        Annotations {
            schema: 1,
            speakers: [
                ("Speaker 1".into(), "Rina".into()),
                ("Speaker 2".into(), "Dimas".into()),
            ]
            .into_iter()
            .collect(),
            ..Default::default()
        }
        .save(&m_known)
        .unwrap();
        save_voices(
            &m_new,
            &SessionVoices {
                schema: 1,
                labels: [("Speaker 1".into(), vec![0.99, 0.05, 0.0])].into_iter().collect(),
                rejected: Default::default(),
            },
        )
        .unwrap();
        let all = scan_meetings(&[sessions], None, false, None);
        let suggs = suggest_speakers(&m_new, &all, &HashSet::new());
        assert_eq!(suggs.len(), 1);
        assert_eq!(suggs[0].name, "Rina");
        assert!(action_items(&all, None, false, None).is_empty());
    }
}
