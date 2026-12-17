//! `meetrec`: Standalone pure-Rust CLI + local MCP server for MeetRecorder (zero Python).

use std::io;
use std::path::PathBuf;

use anyhow::{bail, Result};
use clap::{Parser, Subcommand};

use meetrec_core::assist::ask;
use meetrec_core::doctor::check_system_health;
use meetrec_core::export::{build_export, to_html, to_markdown};
use meetrec_core::history::{action_items, chapters, meeting_row, transcript_slice};
use meetrec_core::llm::{probe_openai_compat, EngineConfig};
use meetrec_core::mcp::serve_stdio;
use meetrec_core::models::{catalog, download_model, models_status};
use meetrec_core::paths::default_state_dir;
use meetrec_core::pipeline::{import_wav, process_session, retention_cleanup};
use meetrec_core::redact::load_secret_words;
use meetrec_core::search::search_meetings;
use meetrec_core::session::scan_meetings;
use meetrec_core::settings::{load_settings, save_settings};
use meetrec_core::summarize::summarize_session_with_template;
use meetrec_core::templates::get_template;

#[derive(Parser)]
#[command(name = "meetrec", version, about = "Local-first, bot-free meeting recorder CLI & MCP server (pure Rust)")]
struct Cli {
    /// Override state directory (default: OS app data dir or MEETREC_STATE_DIR)
    #[arg(long, global = true)]
    state_dir: Option<PathBuf>,

    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Run read-only MCP server over stdio for Claude Code, Cursor, OpenCode, etc.
    Mcp {
        #[arg(long)]
        include_private: bool,
    },
    /// Browse, search, and read meetings
    Meetings {
        #[command(subcommand)]
        cmd: MeetingsCmd,
    },
    /// Ask a cross-meeting question using your configured AI engine (Ollama / OpenAI / Anthropic / Claude / Codex)
    Ask {
        question: String,
        #[arg(long, default_value_t = 60)]
        days: i64,
        #[arg(long)]
        include_private: bool,
        #[arg(long)]
        json: bool,
    },
    /// Generate summary, chapters, decisions, and action items for a session folder
    Summarize {
        session_dir: PathBuf,
        /// Optional summary template ID (e.g. default, one_on_one, standup, client_call, design_review)
        #[arg(long)]
        template: Option<String>,
    },
    /// Transcribe a recorded session folder (mic.wav / system.wav) into transcript.json & transcript.md
    Transcribe {
        session_dir: PathBuf,
    },
    /// Import an existing WAV file into a new recorded session folder
    Import {
        wav_file: PathBuf,
        #[arg(long)]
        title: Option<String>,
        #[arg(long, default_value = "tim")]
        visibility: String,
    },
    /// Clean up expired audio files older than retention_days (transcripts stay intact)
    Retention,
    /// Export one meeting to Markdown or HTML
    Export {
        target: String,
        #[arg(long, default_value = "md")]
        format: String,
        #[arg(long)]
        out: PathBuf,
        #[arg(long)]
        chapter: Option<usize>,
        #[arg(long)]
        no_transcript: bool,
        #[arg(long)]
        include_private: bool,
    },
    /// List or download local Whisper / VAD / speaker models
    Models {
        #[arg(long)]
        download: Option<String>,
    },
    /// Check system audio backend, Whisper STT, AI engine, and storage health
    Doctor {
        #[arg(long)]
        json: bool,
    },
    /// Show or update settings.json
    Settings {
        #[arg(long)]
        summary_engine: Option<String>,
        #[arg(long)]
        openai_base_url: Option<String>,
        #[arg(long)]
        openai_model: Option<String>,
        #[arg(long)]
        stt_language: Option<String>,
        #[arg(long)]
        summary_language: Option<String>,
        #[arg(long)]
        user_name: Option<String>,
        #[arg(long)]
        check: bool,
    },
}

#[derive(Subcommand)]
enum MeetingsCmd {
    List {
        #[arg(long)]
        days: Option<i64>,
        #[arg(long, default_value = "")]
        query: String,
        #[arg(long, default_value_t = 50)]
        limit: usize,
        #[arg(long)]
        include_private: bool,
        #[arg(long)]
        json: bool,
    },
    Show {
        target: String,
        #[arg(long)]
        from: Option<String>,
        #[arg(long)]
        to: Option<String>,
        #[arg(long)]
        speaker: Option<String>,
        #[arg(long)]
        chapter: Option<usize>,
        #[arg(long)]
        md: bool,
        #[arg(long)]
        json: bool,
        #[arg(long)]
        include_private: bool,
    },
    Search {
        query: String,
        #[arg(long)]
        days: Option<i64>,
        #[arg(long, default_value_t = 30)]
        limit: usize,
        #[arg(long)]
        include_private: bool,
        #[arg(long)]
        json: bool,
    },
    Chapters {
        target: String,
        #[arg(long)]
        include_private: bool,
        #[arg(long)]
        json: bool,
    },
    Actions {
        #[arg(long, default_value_t = 30)]
        days: i64,
        #[arg(long)]
        owner: Option<String>,
        #[arg(long)]
        include_done: bool,
        #[arg(long)]
        include_private: bool,
        #[arg(long)]
        json: bool,
    },
}

fn resolve_meeting(
    roots: &[PathBuf],
    target: &str,
    include_private: bool,
) -> Result<meetrec_core::session::Meeting> {
    let list = scan_meetings(roots, None, include_private, None);
    let found = if target == "latest" {
        list.into_iter().next()
    } else {
        list.into_iter().find(|m| m.meta.id == target)
    };
    found.ok_or_else(|| anyhow::anyhow!("meeting {target:?} not found"))
}

fn main() -> Result<()> {
    let cli = Cli::parse();
    let state_dir = cli.state_dir.unwrap_or_else(default_state_dir);
    let mut settings = load_settings(&state_dir);
    let roots = settings.session_roots(&state_dir);

    match cli.command {
        Commands::Mcp { include_private } => {
            let stdin = io::stdin();
            let stdout = io::stdout();
            serve_stdio(stdin.lock(), stdout.lock(), &state_dir, &settings, include_private)?;
        }
        Commands::Meetings { cmd } => match cmd {
            MeetingsCmd::List {
                days,
                query,
                limit,
                include_private,
                json,
            } => {
                let q = query.trim().to_lowercase();
                let rows: Vec<_> = scan_meetings(&roots, days, include_private, None)
                    .iter()
                    .map(meeting_row)
                    .filter(|r| q.is_empty() || r.title.to_lowercase().contains(&q))
                    .take(limit)
                    .collect();
                if json {
                    println!("{}", serde_json::to_string_pretty(&rows)?);
                } else if rows.is_empty() {
                    println!("No meetings found.");
                } else {
                    for r in rows {
                        let dur = r.duration_min.map(|m| format!("{m}m")).unwrap_or_else(|| "-".into());
                        println!("{}  {}  {:>4}  {}", r.id, r.date, dur, r.title);
                    }
                }
            }
            MeetingsCmd::Show {
                target,
                from,
                to,
                speaker,
                chapter,
                md,
                json,
                include_private,
            } => {
                let m = resolve_meeting(&roots, &target, include_private)?;
                let lines = transcript_slice(
                    &m,
                    from.as_deref(),
                    to.as_deref(),
                    speaker.as_deref(),
                    chapter,
                )?;
                if json {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&serde_json::json!({
                            "meeting": meeting_row(&m),
                            "chapters": chapters(&m),
                            "lines": lines
                        }))?
                    );
                } else if md {
                    let doc = build_export(&m, true, chapter)?;
                    print!("{}", to_markdown(&doc));
                } else {
                    println!("{} ({})", m.title, m.meta.id);
                    for l in lines {
                        println!("[{}] {}: {}", l.at, l.speaker, l.text);
                    }
                }
            }
            MeetingsCmd::Search {
                query,
                days,
                limit,
                include_private,
                json,
            } => {
                let meetings = scan_meetings(&roots, days, include_private, None);
                let hits = search_meetings(&meetings, &query, limit, Some(&state_dir), include_private)?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&hits)?);
                } else if hits.is_empty() {
                    println!("No matches.");
                } else {
                    for h in hits {
                        let at = h.at.as_deref().map(|a| format!("[{a}] ")).unwrap_or_default();
                        let who = h.speaker.as_deref().map(|s| format!("{s}: ")).unwrap_or_default();
                        println!("[{}] {} ({}) {at}{who}{}", h.kind, h.title, h.meeting_id, h.text);
                    }
                }
            }
            MeetingsCmd::Chapters {
                target,
                include_private,
                json,
            } => {
                let m = resolve_meeting(&roots, &target, include_private)?;
                let chaps = chapters(&m);
                if json {
                    println!("{}", serde_json::to_string_pretty(&chaps)?);
                } else if chaps.is_empty() {
                    println!("No chapters.");
                } else {
                    for c in chaps {
                        println!("{}. [{}–{}] {} — {}", c.index, c.start, c.end, c.title, c.summary);
                    }
                }
            }
            MeetingsCmd::Actions {
                days,
                owner,
                include_done,
                include_private,
                json,
            } => {
                let meetings = scan_meetings(&roots, Some(days), include_private, None);
                let items = action_items(&meetings, owner.as_deref(), include_done, None);
                if json {
                    println!("{}", serde_json::to_string_pretty(&items)?);
                } else {
                    for i in items {
                        let mark = if i.done { "x" } else { " " };
                        println!(
                            "[{mark}] [{}] {} ({} · {})",
                            i.level.to_uppercase(),
                            i.title,
                            i.owner.as_deref().unwrap_or("-"),
                            i.due.as_deref().unwrap_or("-")
                        );
                    }
                }
            }
        },
        Commands::Ask {
            question,
            days,
            include_private,
            json,
        } => {
            let meetings = scan_meetings(&roots, Some(days), include_private, None);
            let engine = EngineConfig::from_settings(&settings, None, None);
            let res = ask(
                &meetings,
                &question,
                &engine,
                settings.effective_user_name(),
                Some(&state_dir),
                include_private,
                settings.redact,
                load_secret_words(&state_dir),
                &settings.summary_language,
            );
            if json {
                println!("{}", serde_json::to_string_pretty(&res)?);
            } else if res.ok {
                println!("{}", res.answer);
            } else {
                bail!("{}", res.error.unwrap_or_else(|| "ask failed".into()));
            }
        }
        Commands::Summarize {
            session_dir,
            template,
        } => {
            let template_instructions = match template {
                Some(ref id) => {
                    let tpl = get_template(&state_dir, id)
                        .ok_or_else(|| anyhow::anyhow!("unknown summary template: {id}"))?;
                    Some(tpl.instructions)
                }
                None => None,
            };
            let engine = EngineConfig::from_settings(&settings, None, None);
            let doc = summarize_session_with_template(
                &session_dir,
                &engine,
                settings.effective_user_name(),
                settings.redact,
                load_secret_words(&state_dir),
                &settings.summary_language,
                template_instructions.as_deref(),
            )?;
            println!("{}", serde_json::to_string_pretty(&doc)?);
        }
        Commands::Transcribe { session_dir } => {
            let doc = process_session(&session_dir, &state_dir, &settings)?;
            println!("{}", serde_json::to_string_pretty(&doc)?);
        }
        Commands::Import {
            wav_file,
            title,
            visibility,
        } => {
            let sessions_root = settings.active_sessions_root(&state_dir);
            let session_dir =
                import_wav(&wav_file, &sessions_root, &visibility, title.as_deref())?;
            println!("{}", session_dir.display());
        }
        Commands::Retention => {
            let deleted = retention_cleanup(&roots, settings.retention_days, None)?;
            if deleted.is_empty() {
                println!("No expired audio files.");
            } else {
                for path in deleted {
                    println!("{}", path.display());
                }
            }
        }
        Commands::Export {
            target,
            format,
            out,
            chapter,
            no_transcript,
            include_private,
        } => {
            let m = resolve_meeting(&roots, &target, include_private)?;
            let doc = build_export(&m, !no_transcript, chapter)?;
            let rendered = match format.as_str() {
                "md" => to_markdown(&doc),
                "html" => to_html(&doc),
                other => bail!("unsupported format: {other} (use md or html)"),
            };
            if let Some(parent) = out.parent() {
                std::fs::create_dir_all(parent)?;
            }
            std::fs::write(&out, rendered)?;
            println!("{}", out.display());
        }
        Commands::Models { download } => {
            let mdir = settings.resolved_models_dir(&state_dir);
            if let Some(id) = download {
                let spec = catalog()
                    .into_iter()
                    .find(|m| m.id == id)
                    .ok_or_else(|| anyhow::anyhow!("unknown model id: {id}"))?;
                let path = download_model(&spec, &mdir, |done, total| {
                    eprint!("\rDownloading {}: {:.1}%", spec.id, (done as f64 / total as f64) * 100.0);
                })?;
                eprintln!();
                println!("Ready: {}", path.display());
            } else {
                println!("{}", serde_json::to_string_pretty(&models_status(&mdir))?);
            }
        }
        Commands::Doctor { json } => {
            let health = check_system_health(&state_dir, &settings);
            if json {
                println!("{}", serde_json::to_string_pretty(&health)?);
            } else {
                let whisper_label = match &health.whisper_cli_path {
                    Some(p) => format!("{} ({p})", health.whisper_backend),
                    None if health.whisper_backend == "whisper-cli" => {
                        "whisper-cli (not found)".to_string()
                    }
                    None => health.whisper_backend.clone(),
                };
                println!("OS:              {}", health.os);
                println!(
                    "Audio Backend:   {} (system audio: {})",
                    health.audio_backend,
                    if health.supports_system_audio { "yes" } else { "no" }
                );
                println!("Whisper Backend: {whisper_label}");
                println!("Whisper Models:  {} installed", health.installed_whisper_models);
                println!("AI Engine:       {} ({})", health.ai_engine, health.ai_model);
                println!("Sessions Root:   {}", health.sessions_root);
                println!("Models Dir:      {}", health.models_dir);
                if !health.warnings.is_empty() {
                    println!("Warnings:");
                    for w in &health.warnings {
                        println!("  - {w}");
                    }
                }
            }
        }
        Commands::Settings {
            summary_engine,
            openai_base_url,
            openai_model,
            stt_language,
            summary_language,
            user_name,
            check,
        } => {
            let mut changed = false;
            if let Some(v) = summary_engine {
                settings.summary_engine = v;
                changed = true;
            }
            if let Some(v) = openai_base_url {
                settings.openai_base_url = v;
                changed = true;
            }
            if let Some(v) = openai_model {
                settings.openai_model = v;
                changed = true;
            }
            if let Some(v) = stt_language {
                settings.stt_language = if v == "default" { None } else { Some(v) };
                changed = true;
            }
            if let Some(v) = summary_language {
                settings.summary_language = v;
                changed = true;
            }
            if let Some(v) = user_name {
                settings.user_name = if v.trim().is_empty() { None } else { Some(v) };
                changed = true;
            }
            if changed {
                save_settings(&state_dir, &settings)?;
            }
            if check && settings.summary_engine == "openai_compat" {
                let key = std::env::var("OPENAI_API_KEY").ok();
                let (state, detail) =
                    probe_openai_compat(&settings.openai_base_url, &settings.openai_model, key.as_deref());
                println!("{state}: {detail}");
            } else {
                println!("{}", serde_json::to_string_pretty(&settings)?);
            }
        }
    }
    Ok(())
}
