//! `kimi-harness` command line interface.
//!
//! The CLI is a thin, script-friendly surface over `kimi-engine`: stdout is
//! reserved for final results (and streamed answer deltas in human mode), while
//! progress and structured events go to stderr.

use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use clap::{Parser, Subcommand};
use kimi_core::{collapse_ws, Config, Event, RouteConfig, Session};
use kimi_engine::{Harness, HarnessError, RunOptions, RunOutcome};
use serde::Serialize;
use serde_json::json;
use toml_edit::{value, ArrayOfTables, Item, Table};

#[derive(Parser, Debug)]
#[command(
    name = "kimi-harness",
    version,
    about = "State-capsule-first, cache-aware native agent harness",
    long_about = "Kimi Harness keeps a compact state capsule and a small append-only working context. Full history is stored locally and retrieved in bounded excerpts. Run `kimi-harness init` to create kimi.toml."
)]
struct Cli {
    /// Path to kimi.toml (paths inside it resolve relative to this file).
    #[arg(long, global = true, default_value = "kimi.toml")]
    config: PathBuf,
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand, Debug)]
enum Command {
    /// Write a starter kimi.toml (does not need an existing config).
    Init {
        #[arg(long)]
        force: bool,
    },
    /// Show configured routes and whether each is ready for a live run.
    ///
    /// The report says whether a credential resolves (and from where); it
    /// never prints an API key or header value.
    Config {
        #[arg(long)]
        json: bool,
    },
    /// Create or update the primary route in kimi.toml (used by the GUI setup
    /// screen and scriptable installs). The API key is read from stdin
    /// (`--api-key-stdin`) or a file (`--api-key-file`), never from a process
    /// argument, and is stored as `api_key` in the route.
    Configure {
        /// OpenAI-compatible base URL, e.g. https://api.your-provider.com/v1
        #[arg(long)]
        base_url: Option<String>,
        /// Model ID your account can call on that endpoint.
        #[arg(long)]
        model: Option<String>,
        /// Route to update (defaults to "primary", else the first route).
        #[arg(long)]
        route: Option<String>,
        /// Read the API key from stdin and store it as `api_key` in the route.
        #[arg(long)]
        api_key_stdin: bool,
        /// Read the API key from this file and remove it afterwards.
        #[arg(long, value_name = "PATH", conflicts_with = "api_key_stdin")]
        api_key_file: Option<PathBuf>,
        #[arg(long)]
        json: bool,
    },
    /// Start a new session and run it to completion (or pause).
    Run {
        #[arg(required = true, num_args = 1.., value_name = "TASK")]
        task: Vec<String>,
        #[arg(long)]
        max_turns: Option<u32>,
        #[arg(long)]
        route: Option<String>,
        #[arg(long, conflicts_with = "no_stream")]
        stream: bool,
        #[arg(long, conflicts_with = "stream")]
        no_stream: bool,
        #[arg(long)]
        json: bool,
        #[arg(long)]
        events: bool,
    },
    /// Resume pending work in a session, or send a follow-up prompt when idle.
    Resume {
        session_id: String,
        #[arg(long, num_args = 1.., value_name = "TASK")]
        prompt: Option<Vec<String>>,
        #[arg(long)]
        max_turns: Option<u32>,
        #[arg(long)]
        route: Option<String>,
        #[arg(long, conflicts_with = "no_stream")]
        stream: bool,
        #[arg(long, conflicts_with = "stream")]
        no_stream: bool,
        #[arg(long)]
        auto_salvage: bool,
        #[arg(long)]
        json: bool,
        #[arg(long)]
        events: bool,
    },
    /// List recent sessions.
    Sessions {
        #[arg(long, default_value_t = 20)]
        limit: usize,
        #[arg(long)]
        json: bool,
    },
    /// Show a session's capsule, working set and current status.
    Show {
        session_id: String,
        #[arg(long)]
        json: bool,
    },
    /// Print persisted lifecycle events, optionally following new ones.
    Events {
        session_id: String,
        #[arg(long, default_value_t = 0)]
        after: i64,
        #[arg(long, default_value_t = 200)]
        limit: usize,
        #[arg(long)]
        follow: bool,
        #[arg(long)]
        json: bool,
    },
    /// Full-text search the complete local history with bounded excerpts.
    Search {
        session_id: String,
        #[arg(required = true, num_args = 1.., value_name = "QUERY")]
        query: Vec<String>,
        #[arg(long, default_value_t = 5)]
        limit: usize,
        #[arg(long, default_value_t = 1200)]
        max_chars: usize,
        #[arg(long)]
        json: bool,
    },
    /// Show measured usage, cache reporting coverage, context and tool totals.
    Report {
        session_id: String,
        #[arg(long)]
        json: bool,
    },
    /// Diagnose poisoned/corrupt sessions.
    Doctor {
        session_id: String,
        #[arg(long)]
        json: bool,
    },
    /// Quarantine a poisoned session and fork a healthy child from its last
    /// valid capsule, with full history copied for local search.
    Salvage {
        session_id: String,
        #[arg(long)]
        resume: bool,
        #[arg(long)]
        max_turns: Option<u32>,
        #[arg(long)]
        route: Option<String>,
        #[arg(long, conflicts_with = "no_stream")]
        stream: bool,
        #[arg(long, conflicts_with = "stream")]
        no_stream: bool,
        #[arg(long)]
        json: bool,
        #[arg(long)]
        events: bool,
    },
    /// Run preflight checks without spending model tokens; long-run checks may
    /// execute configured verification commands.
    Verify {
        #[arg(long)]
        session: Option<String>,
        #[arg(long)]
        max_turns: Option<u32>,
        #[arg(long)]
        route: Option<String>,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Default)]
struct SinkState {
    streamed_text: bool,
}

fn main() {
    let cli = Cli::parse();
    match dispatch(cli) {
        Ok(code) => std::process::exit(code),
        Err(e) => {
            eprintln!("error: {e}");
            std::process::exit(1);
        }
    }
}

fn dispatch(cli: Cli) -> Result<i32> {
    let config_path = cli.config;
    match cli.command {
        Command::Init { force } => cmd_init(&config_path, force),
        Command::Config { json } => cmd_config(&config_path, json),
        Command::Configure {
            base_url,
            model,
            route,
            api_key_stdin,
            api_key_file,
            json,
        } => cmd_configure(
            &config_path,
            ConfigureOptions {
                base_url,
                model,
                route,
                api_key_stdin,
                api_key_file,
            },
            json,
        ),
        Command::Run {
            task,
            max_turns,
            route,
            stream,
            no_stream,
            json,
            events,
        } => {
            let mut h = open_harness(&config_path)?;
            let state = install_sink(&mut h, json, events);
            let opts = RunOptions {
                max_turns,
                route,
                stream: stream_choice(stream, no_stream),
                auto_salvage: false,
            };
            let task = task.join(" ");
            let result = h.run(None, Some(&task), &opts);
            finish_run(result, json, &state, &config_path)
        }
        Command::Resume {
            session_id,
            prompt,
            max_turns,
            route,
            stream,
            no_stream,
            auto_salvage,
            json,
            events,
        } => {
            let mut h = open_harness(&config_path)?;
            let state = install_sink(&mut h, json, events);
            let opts = RunOptions {
                max_turns,
                route,
                stream: stream_choice(stream, no_stream),
                auto_salvage,
            };
            let prompt = prompt.map(|p| p.join(" "));
            let result = h.run(Some(&session_id), prompt.as_deref(), &opts);
            finish_run(result, json, &state, &config_path)
        }
        Command::Sessions { limit, json } => {
            let h = open_harness(&config_path)?;
            let sessions = h.store.list_sessions(limit.max(1))?;
            if json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&json!({"sessions": sessions}))?
                );
            } else if sessions.is_empty() {
                println!("No sessions yet. Start one with: kimi-harness run \"your task\"");
            } else {
                for s in &sessions {
                    println!(
                        "{}  {:<9}  {}  {}",
                        s.id,
                        s.status,
                        timestamp(s.updated_at),
                        truncate(&collapse_ws(&s.title), 72)
                    );
                    println!(
                        "    goal: {} | epoch {} | capsule rev {}",
                        truncate(&collapse_ws(&s.capsule.goal), 100),
                        s.epoch,
                        s.capsule_revision
                    );
                }
            }
            Ok(0)
        }
        Command::Show { session_id, json } => {
            let h = open_harness(&config_path)?;
            let s = h.store.get_session(&session_id)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&s)?);
            } else {
                print_session(&s);
            }
            Ok(0)
        }
        Command::Events {
            session_id,
            after,
            limit,
            follow,
            json,
        } => {
            let h = open_harness(&config_path)?;
            ensure_session(&h, &session_id)?;
            if !follow {
                let events = h.store.events(&session_id, after, limit.max(1))?;
                if json {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&json!({"events": events}))?
                    );
                } else {
                    for ev in &events {
                        print_event_human(ev);
                    }
                }
                return Ok(0);
            }
            let mut cursor = after;
            loop {
                let events = h.store.events(&session_id, cursor, limit.clamp(1, 500))?;
                if events.is_empty() {
                    std::thread::sleep(Duration::from_millis(250));
                    continue;
                }
                for ev in events {
                    cursor = ev.seq;
                    if json {
                        println!("{}", serde_json::to_string(&ev)?);
                    } else {
                        print_event_human(&ev);
                    }
                }
                std::io::stdout().flush().ok();
            }
        }
        Command::Search {
            session_id,
            query,
            limit,
            max_chars,
            json,
        } => {
            let h = open_harness(&config_path)?;
            ensure_session(&h, &session_id)?;
            let query = query.join(" ");
            let hits = h
                .store
                .search_history(&session_id, &query, limit, max_chars.max(64))?;
            if json {
                println!("{}", serde_json::to_string_pretty(&json!({"hits": hits}))?);
            } else if hits.is_empty() {
                println!("No history matches for '{query}'. Full history is searched locally (FTS5 + LIKE fallback).");
            } else {
                for hit in &hits {
                    let actor = hit.role.as_deref().or(hit.name.as_deref()).unwrap_or("-");
                    println!(
                        "[history #{} | {}/{}] {}",
                        hit.seq, hit.kind, actor, hit.excerpt
                    );
                }
            }
            Ok(0)
        }
        Command::Report { session_id, json } => {
            let h = open_harness(&config_path)?;
            let report = h.report(&session_id)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&report)?);
            } else {
                print!("{}", report.render_text());
            }
            Ok(0)
        }
        Command::Doctor { session_id, json } => {
            let h = open_harness(&config_path)?;
            let doc = h.doctor(&session_id)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&doc)?);
            } else {
                println!("{}", doc.summary());
                println!(
                    "session {} | status={} | pending={} | last_valid_capsule_revision={}",
                    doc.session_id,
                    doc.status.as_deref().unwrap_or("unreadable"),
                    doc.pending_state.as_deref().unwrap_or("unreadable"),
                    doc.last_valid_capsule_revision
                        .map(|r| r.to_string())
                        .unwrap_or_else(|| "none".into())
                );
                if doc.poisoned {
                    println!("Next: kimi-harness doctor {} --json  (inspect) then kimi-harness salvage {} --resume", session_id, session_id);
                }
            }
            Ok(if doc.poisoned { 2 } else { 0 })
        }
        Command::Salvage {
            session_id,
            resume,
            max_turns,
            route,
            stream,
            no_stream,
            json,
            events,
        } => {
            let mut h = open_harness(&config_path)?;
            let state = install_sink(&mut h, json, events);
            let salvaged = h.salvage(&session_id)?;
            if !resume {
                if json {
                    println!("{}", serde_json::to_string_pretty(&salvaged)?);
                } else {
                    println!(
                        "Salvaged session {} -> {}",
                        salvaged.from_session, salvaged.session_id
                    );
                    for f in &salvaged.findings {
                        println!("  [{}] {}: {}", f.severity, f.code, f.message);
                    }
                    println!("History records copied: {}", salvaged.history_copied);
                    println!("Resume with: kimi-harness resume {}", salvaged.session_id);
                }
                return Ok(0);
            }
            let opts = RunOptions {
                max_turns,
                route,
                stream: stream_choice(stream, no_stream),
                auto_salvage: false,
            };
            let outcome_result = h.run(Some(&salvaged.session_id), None, &opts);
            if json {
                match outcome_result {
                    Ok(outcome) => {
                        println!(
                            "{}",
                            serde_json::to_string_pretty(
                                &json!({"salvage": salvaged, "run": outcome})
                            )?
                        );
                        Ok(exit_code(&outcome))
                    }
                    Err(e) => {
                        println!(
                            "{}",
                            serde_json::to_string_pretty(
                                &json!({"salvage": salvaged, "error": e.to_string()})
                            )?
                        );
                        Err(e.into())
                    }
                }
            } else {
                eprintln!(
                    "Salvaged {} -> {} ({} history records copied)",
                    salvaged.from_session, salvaged.session_id, salvaged.history_copied
                );
                finish_run(outcome_result, false, &state, &config_path)
            }
        }
        Command::Verify {
            session,
            max_turns,
            route,
            json,
        } => {
            let mut h = open_harness(&config_path)?;
            let state = install_sink(&mut h, json, false);
            let opts = RunOptions {
                max_turns,
                route,
                stream: None,
                auto_salvage: false,
            };
            let report = h.verify(session.as_deref(), &opts)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&report)?);
            } else {
                print!("{report}");
            }
            let _ = state;
            Ok(if report.passed { 0 } else { 1 })
        }
    }
}

fn cmd_init(config_path: &Path, force: bool) -> Result<i32> {
    if config_path.exists() && !force {
        bail!(
            "{} already exists; pass --force to overwrite it",
            config_path.display()
        );
    }
    if let Some(parent) = config_path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)
                .with_context(|| format!("create {}", parent.display()))?;
        }
    }
    std::fs::write(config_path, Config::template())
        .with_context(|| format!("write {}", config_path.display()))?;
    println!("Wrote {}", config_path.display());
    println!("Next steps:");
    println!("  1. Edit [[routes]]: set base_url, model, and api_key_env for your OpenAI-compatible endpoint.");
    println!(
        "  2. Set the API key env var you chose, and review quotas and verification.commands."
    );
    println!(
        "  3. Run: kimi-harness --config {} verify",
        config_path.display()
    );
    println!(
        "  4. Run: kimi-harness --config {} run \"Inspect this workspace and summarize it\"",
        config_path.display()
    );
    Ok(0)
}

/* ------------------------------------------------------------------ */
/* Route configuration status and updates                              */
/* ------------------------------------------------------------------ */

/// A route as reported to callers. It deliberately carries no `api_key`,
/// header, or `extra_body` values: only whether a credential resolves.
#[derive(Debug, Clone, Serialize)]
struct RouteStatus {
    name: String,
    base_url: String,
    model: String,
    enabled: bool,
    priority: u32,
    context_window: usize,
    api_key_env: Option<String>,
    /// "env" when `api_key_env` resolved, "config" for an inline `api_key`.
    key_source: Option<&'static str>,
    has_api_key: bool,
    /// True when the route declares a credential source but none resolves.
    missing_api_key: bool,
    /// True for the template's example endpoint/model.
    placeholder: bool,
    ready: bool,
}

#[derive(Debug, Clone, Serialize)]
struct ConfigStatus {
    path: String,
    exists: bool,
    valid: bool,
    error: Option<String>,
    workspace: Option<String>,
    data_dir: Option<String>,
    routes: Vec<RouteStatus>,
    needs_setup: bool,
    /// config_missing | invalid_config | no_enabled_routes | missing_api_key |
    /// placeholder_endpoint | no_ready_route; null when a live run can start.
    reason: Option<&'static str>,
}

fn looks_like_placeholder(route: &RouteConfig) -> bool {
    let url = route.base_url.trim().to_ascii_lowercase();
    let authority = url.split("://").nth(1).unwrap_or(&url);
    let authority = authority.split(['/', '?', '#']).next().unwrap_or("");
    let host_port = authority.rsplit('@').next().unwrap_or(authority);
    let host = host_port.split(':').next().unwrap_or(host_port);
    host.ends_with(".example")
        || host == "example.com"
        || host.ends_with(".example.com")
        || route.model.trim().eq_ignore_ascii_case("your-model-id")
}

fn route_status(route: &RouteConfig) -> RouteStatus {
    let env_present = route
        .api_key_env
        .as_deref()
        .filter(|name| !name.is_empty())
        .and_then(|name| std::env::var(name).ok())
        .filter(|secret| !secret.is_empty())
        .is_some();
    let inline_present = route
        .api_key
        .as_deref()
        .filter(|key| !key.is_empty())
        .is_some();
    let has_api_key = route.api_key().is_some();
    let key_source = if env_present {
        Some("env")
    } else if inline_present {
        Some("config")
    } else {
        None
    };
    // A route that declares neither `api_key_env` nor `api_key` is a keyless
    // local endpoint (allowed). A declared source that does not resolve is a
    // missing credential and keeps the GUI in setup.
    let declares_key = route.api_key_env.is_some() || route.api_key.is_some();
    let missing_api_key = declares_key && !has_api_key;
    let placeholder = looks_like_placeholder(route);
    RouteStatus {
        name: route.name.clone(),
        base_url: route.base_url.clone(),
        model: route.model.clone(),
        enabled: route.enabled,
        priority: route.priority,
        context_window: route.context_window,
        api_key_env: route.api_key_env.clone(),
        key_source,
        has_api_key,
        missing_api_key,
        placeholder,
        ready: !placeholder && !missing_api_key,
    }
}

fn inspect_config_text(path: &Path, raw: Option<&str>) -> ConfigStatus {
    let path_text = path.display().to_string();
    let Some(raw) = raw else {
        return ConfigStatus {
            path: path_text,
            exists: false,
            valid: false,
            error: None,
            workspace: None,
            data_dir: None,
            routes: Vec::new(),
            needs_setup: true,
            reason: Some("config_missing"),
        };
    };
    match Config::from_toml_str(raw) {
        Err(error) => ConfigStatus {
            path: path_text,
            exists: true,
            valid: false,
            error: Some(error.to_string()),
            workspace: None,
            data_dir: None,
            routes: Vec::new(),
            needs_setup: true,
            reason: Some("invalid_config"),
        },
        Ok(config) => {
            let base = path
                .parent()
                .filter(|parent| !parent.as_os_str().is_empty())
                .unwrap_or_else(|| Path::new("."));
            let routes: Vec<RouteStatus> = config.routes.iter().map(route_status).collect();
            let enabled: Vec<&RouteStatus> =
                routes.iter().filter(|route| route.enabled).collect();
            let reason = if enabled.is_empty() {
                Some("no_enabled_routes")
            } else if enabled.iter().any(|route| route.ready) {
                None
            } else if enabled.iter().any(|route| route.missing_api_key) {
                Some("missing_api_key")
            } else if enabled.iter().any(|route| route.placeholder) {
                Some("placeholder_endpoint")
            } else {
                Some("no_ready_route")
            };
            ConfigStatus {
                path: path_text,
                exists: true,
                valid: true,
                error: None,
                workspace: Some(config.workspace(base).display().to_string()),
                data_dir: Some(config.data_dir(base).display().to_string()),
                routes,
                needs_setup: reason.is_some(),
                reason,
            }
        }
    }
}

fn inspect_config(path: &Path) -> ConfigStatus {
    match std::fs::read_to_string(path) {
        Ok(raw) => inspect_config_text(path, Some(&raw)),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            inspect_config_text(path, None)
        }
        Err(error) => {
            let mut status = inspect_config_text(path, None);
            status.exists = true;
            status.error = Some(format!("cannot read config {}: {error}", path.display()));
            status.reason = Some("invalid_config");
            status
        }
    }
}

fn print_config_status(status: &ConfigStatus) {
    println!("Config: {}", status.path);
    if !status.exists {
        println!(
            "Status: not found ({}); run `kimi-harness init` or configure an endpoint in the GUI.",
            status.reason.unwrap_or("config_missing")
        );
        return;
    }
    if !status.valid {
        println!(
            "Status: invalid ({}) — {}",
            status.reason.unwrap_or("invalid_config"),
            status.error.as_deref().unwrap_or("unknown error")
        );
        return;
    }
    println!(
        "Status: {}",
        if status.needs_setup {
            format!("needs setup ({})", status.reason.unwrap_or("unknown"))
        } else {
            "ready".to_string()
        }
    );
    if let Some(workspace) = &status.workspace {
        println!("Workspace: {workspace}");
    }
    if let Some(data_dir) = &status.data_dir {
        println!("Data dir: {data_dir}");
    }
    if status.routes.is_empty() {
        println!("Routes: none");
        return;
    }
    println!("Routes:");
    for route in &status.routes {
        let env = route
            .api_key_env
            .as_deref()
            .filter(|name| !name.is_empty())
            .map(|name| format!(" (env {name})"))
            .unwrap_or_default();
        let key = match (route.has_api_key, route.key_source) {
            (true, Some("env")) => format!("provided via environment{env}"),
            (true, Some("config")) => "provided inline in kimi.toml".to_string(),
            (true, _) => "provided".to_string(),
            (false, _) if route.missing_api_key => format!("missing{env}"),
            (false, _) => "not required".to_string(),
        };
        println!(
            "  {} {} — {}  model={}  key={}  priority={}{}",
            if route.enabled { "[enabled]" } else { "[disabled]" },
            route.name,
            route.base_url,
            route.model,
            key,
            route.priority,
            if route.placeholder {
                "  placeholder=yes"
            } else {
                ""
            }
        );
    }
}

fn cmd_config(config_path: &Path, json: bool) -> Result<i32> {
    let status = inspect_config(config_path);
    if json {
        println!("{}", serde_json::to_string_pretty(&status)?);
    } else {
        print_config_status(&status);
    }
    Ok(0)
}

#[derive(Debug, Default)]
struct ConfigureOptions {
    base_url: Option<String>,
    model: Option<String>,
    route: Option<String>,
    api_key_stdin: bool,
    api_key_file: Option<PathBuf>,
}

#[derive(Debug, Default)]
struct EndpointUpdate<'a> {
    base_url: Option<&'a str>,
    model: Option<&'a str>,
    route: Option<&'a str>,
    api_key: Option<&'a str>,
}

fn normalize_base_url(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("base URL must not be empty");
    }
    if trimmed
        .chars()
        .any(|character| character.is_whitespace() || character.is_control())
    {
        bail!("base URL must be a single URL without whitespace");
    }
    let rest = if let Some(rest) = trimmed.strip_prefix("https://") {
        rest
    } else if let Some(rest) = trimmed.strip_prefix("http://") {
        rest
    } else {
        bail!("base URL must start with http:// or https://");
    };
    let host = rest.split(['/', '?', '#']).next().unwrap_or("");
    if host.is_empty() || host.starts_with(':') {
        bail!("base URL needs a host after the scheme");
    }
    Ok(trimmed.trim_end_matches('/').to_string())
}

/// Find the target route table, or append a fresh default one when the file
/// has no routes. `--route NAME` is strict: an unknown name is an error.
fn find_or_create_route(
    document: &mut toml_edit::DocumentMut,
    requested: Option<&str>,
) -> Result<usize> {
    if document.get("routes").is_none() {
        document["routes"] = Item::ArrayOfTables(ArrayOfTables::new());
    }
    let routes = document["routes"]
        .as_array_of_tables_mut()
        .ok_or_else(|| anyhow!("kimi.toml `routes` must be an array of tables ([[routes]])"))?;
    let target_name = requested
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .unwrap_or("primary");
    if let Some(index) = routes
        .iter()
        .position(|table| table.get("name").and_then(|item| item.as_str()) == Some(target_name))
    {
        return Ok(index);
    }
    if !routes.is_empty() {
        if requested.is_some() {
            bail!("route '{target_name}' was not found in kimi.toml");
        }
        // Default target on a config whose routes have custom names: the first.
        return Ok(0);
    }
    let mut table = Table::new();
    table["name"] = value(target_name);
    table["base_url"] = value("https://your-provider.example/v1");
    table["model"] = value("your-model-id");
    table["api_key_env"] = value("LLM_API_KEY");
    table["priority"] = value(10i64);
    table["context_window"] = value(128_000i64);
    table["max_output_tokens"] = value(4096i64);
    routes.push(table);
    Ok(routes.len() - 1)
}

/// Produce the updated kimi.toml text without touching the filesystem.
/// Comments and unrelated settings are preserved by `toml_edit`.
fn update_route_toml(existing: Option<&str>, update: &EndpointUpdate<'_>) -> Result<String> {
    if update.base_url.is_none() && update.model.is_none() && update.api_key.is_none() {
        bail!("nothing to configure; pass --base-url, --model and/or --api-key-stdin");
    }
    if let Some(existing) = existing {
        Config::from_toml_str(existing)
            .map_err(|error| anyhow!("cannot update kimi.toml because it is invalid: {error}"))?;
    }
    let base_url = match update.base_url {
        Some(raw) => Some(normalize_base_url(raw)?),
        None => None,
    };
    let model = match update.model {
        Some(raw) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                bail!("--model must not be empty");
            }
            Some(trimmed.to_string())
        }
        None => None,
    };
    let api_key = match update.api_key {
        Some(raw) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                bail!("the API key from stdin is empty");
            }
            if trimmed.contains(['\r', '\n']) {
                bail!("the API key must be a single line");
            }
            Some(trimmed.to_string())
        }
        None => None,
    };
    let text = existing.unwrap_or_else(|| Config::template());
    let mut document: toml_edit::DocumentMut =
        text.parse().context("parse kimi.toml as TOML")?;
    let index = find_or_create_route(&mut document, update.route)?;
    let routes = document["routes"]
        .as_array_of_tables_mut()
        .ok_or_else(|| anyhow!("kimi.toml `routes` must be an array of tables ([[routes]])"))?;
    let route = routes
        .get_mut(index)
        .ok_or_else(|| anyhow!("could not access route {index} in kimi.toml"))?;
    if let Some(url) = &base_url {
        route["base_url"] = value(url.clone());
    }
    if let Some(model) = &model {
        route["model"] = value(model.clone());
    }
    if let Some(key) = &api_key {
        route["api_key"] = value(key.clone());
    }
    let rendered = document.to_string();
    Config::from_toml_str(&rendered)
        .map_err(|error| anyhow!("refusing to write an invalid configuration: {error}"))?;
    Ok(rendered)
}

fn write_config_atomic(path: &Path, text: &str) -> Result<()> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)
                .with_context(|| format!("create {}", parent.display()))?;
        }
    }
    let file_name = path
        .file_name()
        .ok_or_else(|| anyhow!("invalid config path {}", path.display()))?
        .to_string_lossy()
        .into_owned();
    let temporary = path.with_file_name(format!(".{file_name}.tmp-{}", std::process::id()));
    std::fs::write(&temporary, text)
        .with_context(|| format!("write {}", temporary.display()))?;
    if let Err(error) = std::fs::rename(&temporary, path) {
        let _ = std::fs::remove_file(&temporary);
        return Err(anyhow!("replace {}: {error}", path.display()));
    }
    Ok(())
}

fn read_api_key_file(path: &Path) -> Result<String> {
    let raw = std::fs::read_to_string(path)
        .with_context(|| format!("read API key file {}", path.display()))?;
    // The staged file is a one-shot hand-off: remove it as soon as it is read.
    let _ = std::fs::remove_file(path);
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("the API key file {} was empty", path.display());
    }
    Ok(trimmed.to_string())
}

fn cmd_configure(config_path: &Path, options: ConfigureOptions, json: bool) -> Result<i32> {
    let mut api_key: Option<String> = None;
    if options.api_key_stdin {
        let mut buffer = String::new();
        std::io::stdin()
            .read_to_string(&mut buffer)
            .context("read API key from stdin")?;
        let trimmed = buffer.trim();
        if trimmed.is_empty() {
            bail!("--api-key-stdin was given but stdin contained no API key");
        }
        api_key = Some(trimmed.to_string());
    }
    if let Some(path) = options.api_key_file.as_deref() {
        api_key = Some(read_api_key_file(path)?);
    }
    let existing = match std::fs::read_to_string(config_path) {
        Ok(text) => Some(text),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => return Err(anyhow!("cannot read config {}: {error}", config_path.display())),
    };
    let update = EndpointUpdate {
        base_url: options.base_url.as_deref(),
        model: options.model.as_deref(),
        route: options.route.as_deref(),
        api_key: api_key.as_deref(),
    };
    let rendered = update_route_toml(existing.as_deref(), &update)?;
    write_config_atomic(config_path, &rendered)?;
    let status = inspect_config(config_path);
    if json {
        println!("{}", serde_json::to_string_pretty(&status)?);
    } else {
        println!("Updated {}", config_path.display());
        print_config_status(&status);
    }
    Ok(0)
}

fn open_harness(config_path: &Path) -> Result<Harness, HarnessError> {
    if !config_path.exists() {
        return Err(HarnessError::Precondition(format!(
            "config not found at {}; run `kimi-harness --config {} init` first",
            config_path.display(),
            config_path.display()
        )));
    }
    Ok(Harness::open(config_path)?)
}

fn stream_choice(stream: bool, no_stream: bool) -> Option<bool> {
    if stream {
        Some(true)
    } else if no_stream {
        Some(false)
    } else {
        None
    }
}

fn install_sink(h: &mut Harness, json: bool, show_events: bool) -> Arc<Mutex<SinkState>> {
    let state = Arc::new(Mutex::new(SinkState::default()));
    let sink_state = state.clone();
    h.set_event_sink(Box::new(move |ev| {
        handle_event(&ev, json, show_events, &sink_state);
    }));
    state
}

fn handle_event(ev: &Event, json: bool, show_events: bool, state: &Arc<Mutex<SinkState>>) {
    if json {
        if show_events {
            if let Ok(line) = serde_json::to_string(ev) {
                eprintln!("{line}");
            }
        }
        return;
    }
    let data = &ev.data;
    match ev.kind.as_str() {
        "text.delta" => {
            if let Some(delta) = data
                .get("delta")
                .or_else(|| data.get("text"))
                .and_then(|v| v.as_str())
            {
                print!("{delta}");
                let _ = std::io::stdout().flush();
                state.lock().unwrap().streamed_text = true;
            }
            return;
        }
        "reasoning.delta" => return,
        _ => {}
    }
    if show_events {
        eprintln!(
            "#{} {} {}",
            ev.seq,
            ev.kind,
            truncate(&serde_json::to_string(data).unwrap_or_default(), 600)
        );
        return;
    }
    let s = |key: &str| data.get(key).and_then(|v| v.as_str()).unwrap_or("");
    let n = |key: &str| data.get(key).and_then(|v| v.as_u64());
    match ev.kind.as_str() {
        "session.created" => eprintln!(
            "session {} — {}",
            s("session_id"),
            truncate(&collapse_ws(s("title")), 80)
        ),
        "verification.passed" => eprintln!(
            "verification passed (long_run={})",
            data.get("long_run")
                .and_then(|v| v.as_bool())
                .unwrap_or(false)
        ),
        "verification.failed" => {
            eprintln!("verification FAILED — run aborted before any model call")
        }
        "route.selected" => eprintln!("route {} selected ({})", s("route"), s("model")),
        "route.failed" => eprintln!(
            "route {} failed: {} ({})",
            s("route"),
            truncate(&collapse_ws(s("error")), 180),
            s("error_type")
        ),
        "tool.started" => eprintln!(
            "→ {}({})",
            s("name"),
            truncate(&collapse_ws(s("args_preview")), 140)
        ),
        "tool.completed" => eprintln!(
            "← {} {} ({} chars){}",
            s("name"),
            s("status"),
            n("output_chars").unwrap_or(0),
            if data.get("recovered").and_then(|v| v.as_bool()) == Some(true) {
                " [recovered]"
            } else {
                ""
            }
        ),
        "response.completed" => {
            let usage = if data.get("usage_reported").and_then(|v| v.as_bool()) == Some(true) {
                match n("prompt_tokens") {
                    Some(p) => format!(
                        "prompt={} completion={} cached={}",
                        p,
                        n("completion_tokens").unwrap_or(0),
                        n("cached_tokens")
                            .map(|c| c.to_string())
                            .unwrap_or_else(|| "n/a".into())
                    ),
                    None => "usage partially reported".into(),
                }
            } else {
                "usage not reported".into()
            };
            let cache = match data.get("cache_reported").and_then(|v| v.as_bool()) {
                Some(true) => format!(
                    "cache hit {:.2}%",
                    data.get("cache_hit_rate")
                        .and_then(|v| v.as_f64())
                        .unwrap_or(0.0)
                        * 100.0
                ),
                _ => "cache hit not reported".into(),
            };
            eprintln!(
                "response via {}/{}: {}; {}",
                s("route"),
                s("model"),
                usage,
                cache
            );
        }
        "state.updated" => eprintln!(
            "state capsule updated: revision {} ({})",
            n("revision").unwrap_or(0),
            data.get("changed")
                .and_then(|v| v.as_array())
                .map(|a| a
                    .iter()
                    .filter_map(|v| v.as_str())
                    .collect::<Vec<_>>()
                    .join(", "))
                .unwrap_or_default()
        ),
        "context.compacted" => eprintln!(
            "context compacted: epoch {} → {} ({})",
            n("from_epoch").unwrap_or(0),
            n("to_epoch").unwrap_or(0),
            s("reason")
        ),
        "poison.detected" => eprintln!(
            "POISON DETECTED: {}",
            truncate(
                &collapse_ws(&serde_json::to_string(data).unwrap_or_default()),
                500
            )
        ),
        "provider.error" => eprintln!(
            "provider error [{}]: {}",
            s("error_type"),
            truncate(&collapse_ws(s("message")), 300)
        ),
        "session.salvaged" => eprintln!(
            "salvaged {} → {} ({} history records copied)",
            s("from_session"),
            s("to_session"),
            n("history_copied").unwrap_or(0)
        ),
        "run.failed" => eprintln!(
            "run failed ({}): {}",
            s("phase"),
            truncate(&collapse_ws(s("error")), 300)
        ),
        _ => {}
    }
}

fn finish_run(
    result: std::result::Result<RunOutcome, HarnessError>,
    json: bool,
    state: &Arc<Mutex<SinkState>>,
    config_path: &Path,
) -> Result<i32> {
    let outcome = match result {
        Ok(o) => o,
        Err(e) => {
            if json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&json!({"error": e.to_string()}))?
                );
            }
            return Err(anyhow!(e));
        }
    };
    if json {
        println!("{}", serde_json::to_string_pretty(&outcome)?);
        return Ok(exit_code(&outcome));
    }
    let streamed = state.lock().unwrap().streamed_text;
    match outcome.status.as_str() {
        "completed" => {
            if streamed {
                println!();
            } else if let Some(text) = &outcome.final_text {
                println!("{text}");
            }
        }
        "paused" => {
            if streamed {
                println!();
            }
            eprintln!(
                "Paused ({}). Resume with:\n  kimi-harness --config {} resume {}",
                outcome.stop_reason.as_deref().unwrap_or("paused"),
                config_path.display(),
                outcome.session_id
            );
        }
        "poisoned" => {
            if streamed {
                println!();
            }
            eprintln!(
                "Session poisoned: {}\nInspect: kimi-harness --config {} doctor {}\nSalvage: kimi-harness --config {} salvage {} --resume",
                outcome.error.as_deref().unwrap_or("see doctor output"),
                config_path.display(),
                outcome.session_id,
                config_path.display(),
                outcome.session_id
            );
        }
        _ => {
            if streamed {
                println!();
            }
            eprintln!(
                "Run {} ({}): {}",
                outcome.status,
                outcome.stop_reason.as_deref().unwrap_or("error"),
                outcome.error.as_deref().unwrap_or("unknown error")
            );
        }
    }
    Ok(exit_code(&outcome))
}

fn exit_code(outcome: &RunOutcome) -> i32 {
    match outcome.status.as_str() {
        "completed" => 0,
        "paused" => 2,
        _ => 1,
    }
}

fn ensure_session(h: &Harness, id: &str) -> Result<()> {
    if !h.store.session_exists(id)? {
        bail!("session not found: {id}");
    }
    Ok(())
}

fn print_event_human(ev: &Event) {
    println!(
        "#{} [{}] {}",
        ev.seq,
        ev.kind,
        truncate(&serde_json::to_string(&ev.data).unwrap_or_default(), 500)
    );
}

fn print_session(s: &Session) {
    println!("Session: {} — {}", s.id, s.title);
    println!(
        "Status: {} | pending: {} | epoch: {} | capsule rev: {}",
        s.status, s.pending_state, s.epoch, s.capsule_revision
    );
    println!("Workspace: {}", s.workspace);
    println!(
        "Created: {} | updated: {}",
        timestamp(s.created_at),
        timestamp(s.updated_at)
    );
    if let Some(p) = &s.parent_id {
        println!("Salvaged from: {p}");
    }
    if let Some(c) = &s.salvaged_to {
        println!("Quarantined; salvaged to: {c}");
    }
    if let Some(e) = &s.last_error {
        println!("Last error: {e}");
    }
    println!();
    println!("{}", s.capsule.render());
    println!("\nWorking set:");
    if s.working_set.is_empty() {
        println!("  (none)");
    } else {
        for w in &s.working_set {
            println!("  - {}: {}", w.path, w.summary);
        }
    }
}

fn truncate(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        s.to_string()
    } else {
        let mut out: String = s.chars().take(max.saturating_sub(1)).collect();
        out.push('…');
        out
    }
}

/// UTC timestamp from seconds since Unix epoch, std-only (civil-from-days).
fn timestamp(ts: f64) -> String {
    let total = ts.max(0.0).floor() as i64;
    let days = total / 86_400;
    let sod = total % 86_400;
    let z = days + 719_468;
    let era = if z >= 0 {
        z / 146_097
    } else {
        (z - 146_096) / 146_097
    };
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let mut year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = mp + if mp < 10 { 3 } else { -9 };
    if month <= 2 {
        year += 1;
    }
    format!(
        "{year:04}-{month:02}-{day:02} {:02}:{:02}:{:02}Z",
        sod / 3600,
        (sod % 3_600) / 60,
        sod % 60
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::CommandFactory;

    #[test]
    fn cli_definition_is_valid() {
        Cli::command().debug_assert();
    }

    #[test]
    fn parses_run_and_resume_options() {
        let cli = Cli::try_parse_from([
            "kimi-harness",
            "--config",
            "x.toml",
            "run",
            "fix",
            "the",
            "bug",
            "--max-turns",
            "3",
            "--json",
            "--no-stream",
        ])
        .unwrap();
        assert_eq!(cli.config, PathBuf::from("x.toml"));
        match cli.command {
            Command::Run {
                task,
                max_turns,
                no_stream,
                json,
                ..
            } => {
                assert_eq!(task.join(" "), "fix the bug");
                assert_eq!(max_turns, Some(3));
                assert!(no_stream);
                assert!(json);
            }
            _ => panic!("wrong command"),
        }
        let cli = Cli::try_parse_from(["kimi-harness", "resume", "s_1", "--auto-salvage"]).unwrap();
        match cli.command {
            Command::Resume {
                session_id,
                prompt,
                auto_salvage,
                ..
            } => {
                assert_eq!(session_id, "s_1");
                assert!(prompt.is_none());
                assert!(auto_salvage);
            }
            _ => panic!("wrong command"),
        }
    }

    #[test]
    fn timestamps_render_utc() {
        assert_eq!(timestamp(0.0), "1970-01-01 00:00:00Z");
        assert_eq!(timestamp(1_700_000_000.0), "2023-11-14 22:13:20Z");
    }

    fn route(
        name: &str,
        base_url: &str,
        model: &str,
        api_key_env: Option<&str>,
        api_key: Option<&str>,
    ) -> RouteConfig {
        RouteConfig {
            name: name.into(),
            base_url: base_url.into(),
            model: model.into(),
            api_key_env: api_key_env.map(str::to_string),
            api_key: api_key.map(str::to_string),
            enabled: true,
            priority: 10,
            context_window: 128_000,
            max_output_tokens: 4096,
            headers: Default::default(),
            quota: Default::default(),
            extra_body: Default::default(),
        }
    }

    fn config_with_route(route: &RouteConfig) -> String {
        format!(
            "[harness]\nworkspace = \".\"\ndata_dir = \".kimi\"\n\n[[routes]]\nname = \"{}\"\nbase_url = \"{}\"\nmodel = \"{}\"\n{}{}",
            route.name,
            route.base_url,
            route.model,
            if route.enabled { "" } else { "enabled = false\n" },
            match (&route.api_key_env, &route.api_key) {
                (Some(env), Some(key)) => format!("api_key_env = \"{env}\"\napi_key = \"{key}\"\n"),
                (Some(env), None) => format!("api_key_env = \"{env}\"\n"),
                (None, Some(key)) => format!("api_key = \"{key}\"\n"),
                (None, None) => String::new(),
            }
        )
    }

    #[test]
    fn parses_config_and_configure_commands() {
        let cli = Cli::try_parse_from([
            "kimi-harness",
            "--config",
            "x.toml",
            "configure",
            "--base-url",
            "https://api.openai.com/v1",
            "--model",
            "gpt-test",
            "--api-key-stdin",
            "--json",
        ])
        .unwrap();
        assert_eq!(cli.config, PathBuf::from("x.toml"));
        match cli.command {
            Command::Configure {
                base_url,
                model,
                api_key_stdin,
                json,
                ..
            } => {
                assert_eq!(base_url.as_deref(), Some("https://api.openai.com/v1"));
                assert_eq!(model.as_deref(), Some("gpt-test"));
                assert!(api_key_stdin);
                assert!(json);
            }
            _ => panic!("wrong command"),
        }
        let cli = Cli::try_parse_from(["kimi-harness", "config", "--json"]).unwrap();
        assert!(matches!(cli.command, Command::Config { json: true }));
        let cli = Cli::try_parse_from(["kimi-harness", "configure", "--api-key-file", "key.tmp"])
            .unwrap();
        match cli.command {
            Command::Configure { api_key_file, .. } => {
                assert_eq!(api_key_file, Some(PathBuf::from("key.tmp")));
            }
            _ => panic!("wrong command"),
        }
        assert!(Cli::try_parse_from([
            "kimi-harness",
            "configure",
            "--api-key-file",
            "key.tmp",
            "--api-key-stdin"
        ])
        .is_err());
    }

    #[test]
    fn api_key_file_is_read_trimmed_and_removed() {
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = std::env::temp_dir().join(format!(
            "kimi-key-file-test-{}-{stamp}.tmp",
            std::process::id()
        ));
        std::fs::write(&path, "  sk-from-file\n").unwrap();
        assert_eq!(read_api_key_file(&path).unwrap(), "sk-from-file");
        assert!(!path.exists(), "the staged key file must be removed after reading");
        assert!(read_api_key_file(&path).is_err());
        std::fs::write(&path, "  \n").unwrap();
        assert!(read_api_key_file(&path).is_err());
        assert!(!path.exists(), "an empty staged key file must also be removed");
    }

    #[test]
    fn missing_template_credential_needs_setup() {
        let status = route_status(&route(
            "primary",
            "https://your-provider.example/v1",
            "your-model-id",
            Some("KIMI_HARNESS_TEST_SURELY_UNSET_KEY_1"),
            None,
        ));
        assert!(status.placeholder);
        assert!(status.missing_api_key);
        assert!(!status.has_api_key);
        assert!(status.key_source.is_none());
        assert!(!status.ready);
    }

    #[test]
    fn inline_key_resolves_without_being_reported() {
        let secret = "sk-test-super-secret-value-123";
        let status = route_status(&route(
            "primary",
            "https://api.openai.com/v1",
            "gpt-test",
            Some("KIMI_HARNESS_TEST_SURELY_UNSET_KEY_2"),
            Some(secret),
        ));
        assert!(status.has_api_key);
        assert_eq!(status.key_source, Some("config"));
        assert!(!status.missing_api_key);
        assert!(!status.placeholder);
        assert!(status.ready);

        let raw = config_with_route(&route(
            "primary",
            "https://api.openai.com/v1",
            "gpt-test",
            Some("KIMI_HARNESS_TEST_SURELY_UNSET_KEY_2"),
            Some(secret),
        ));
        let report = inspect_config_text(Path::new("kimi.toml"), Some(&raw));
        assert!(report.valid && report.exists);
        assert!(!report.needs_setup);
        assert_eq!(report.reason, None);
        assert_eq!(report.routes.len(), 1);
        assert!(report.workspace.is_some() && report.data_dir.is_some());
        let output = serde_json::to_string(&report).unwrap();
        assert!(!output.contains(secret), "status leaked the API key");
        assert!(!output.contains("api_key\":\""), "status leaked a key field");
    }

    #[test]
    fn keyless_local_route_is_allowed() {
        let status = route_status(&route(
            "local",
            "http://127.0.0.1:11434/v1",
            "local-model",
            None,
            None,
        ));
        assert!(!status.missing_api_key);
        assert!(status.ready);
        let raw = config_with_route(&route(
            "local",
            "http://127.0.0.1:11434/v1",
            "local-model",
            None,
            None,
        ));
        let report = inspect_config_text(Path::new("kimi.toml"), Some(&raw));
        assert!(!report.needs_setup);
        assert_eq!(report.reason, None);
    }

    #[test]
    fn placeholder_endpoint_keeps_setup_open_even_with_key() {
        let status = route_status(&route(
            "primary",
            "https://your-provider.example/v1",
            "my-model",
            None,
            Some("sk-key"),
        ));
        assert!(status.placeholder);
        assert!(status.has_api_key);
        let raw = config_with_route(&route(
            "primary",
            "https://your-provider.example/v1",
            "my-model",
            None,
            Some("sk-key"),
        ));
        let report = inspect_config_text(Path::new("kimi.toml"), Some(&raw));
        assert!(report.needs_setup);
        assert_eq!(report.reason, Some("placeholder_endpoint"));

        let placeholder_model = route_status(&route(
            "primary",
            "https://api.openai.com/v1",
            "your-model-id",
            None,
            Some("sk-key"),
        ));
        assert!(placeholder_model.placeholder);
        assert!(!placeholder_model.ready);
    }

    #[test]
    fn missing_key_and_invalid_states_are_reported() {
        let raw = config_with_route(&route(
            "primary",
            "https://api.openai.com/v1",
            "gpt-test",
            Some("KIMI_HARNESS_TEST_SURELY_UNSET_KEY_3"),
            None,
        ));
        let report = inspect_config_text(Path::new("D:\\kimi-harness\\kimi.toml"), Some(&raw));
        assert!(report.valid);
        assert!(report.needs_setup);
        assert_eq!(report.reason, Some("missing_api_key"));
        assert!(report.routes[0].missing_api_key);

        let missing = inspect_config_text(Path::new("D:\\kimi-harness\\kimi.toml"), None);
        assert!(!missing.exists && !missing.valid);
        assert!(missing.needs_setup);
        assert_eq!(missing.reason, Some("config_missing"));

        let invalid = inspect_config_text(Path::new("kimi.toml"), Some("[harness\nmax_turns = "));
        assert!(invalid.exists && !invalid.valid);
        assert!(invalid.needs_setup);
        assert_eq!(invalid.reason, Some("invalid_config"));
        assert!(invalid.error.as_deref().unwrap_or("").contains("invalid kimi.toml"));

        let mut disabled = route(
            "primary",
            "https://api.openai.com/v1",
            "gpt-test",
            None,
            Some("sk-key"),
        );
        disabled.enabled = false;
        let raw = config_with_route(&disabled);
        let report = inspect_config_text(Path::new("kimi.toml"), Some(&raw));
        assert!(report.needs_setup);
        assert_eq!(report.reason, Some("no_enabled_routes"));
    }

    #[test]
    fn update_route_toml_edits_primary_and_preserves_comments() {
        let rendered = update_route_toml(
            Some(Config::template()),
            &EndpointUpdate {
                base_url: Some(" https://api.openai.com/v1/ "),
                model: Some(" gpt-test "),
                api_key: Some("sk-inline-secret"),
                route: None,
            },
        )
        .unwrap();
        assert!(rendered.contains("# Kimi Harness configuration"));
        let config = Config::from_toml_str(&rendered).unwrap();
        assert_eq!(config.routes.len(), 1);
        let primary = &config.routes[0];
        assert_eq!(primary.name, "primary");
        assert_eq!(primary.base_url, "https://api.openai.com/v1");
        assert_eq!(primary.model, "gpt-test");
        assert_eq!(primary.api_key.as_deref(), Some("sk-inline-secret"));
        assert_eq!(primary.api_key_env.as_deref(), Some("LLM_API_KEY"));
        assert_eq!(primary.priority, 10);
        assert_eq!(config.harness.max_turns, 12);
        assert!(!rendered.contains("name = \"kimi\""));

        let report = inspect_config_text(Path::new("kimi.toml"), Some(&rendered));
        assert!(!report.needs_setup, "{:?}", report.reason);
        let output = serde_json::to_string_pretty(&report).unwrap();
        assert!(!output.contains("sk-inline-secret"));
    }

    #[test]
    fn update_route_toml_keeps_existing_key_when_only_endpoint_changes() {
        let first = update_route_toml(
            Some(Config::template()),
            &EndpointUpdate {
                base_url: Some("https://api.openai.com/v1"),
                model: Some("gpt-test"),
                api_key: Some("sk-keep-me"),
                route: None,
            },
        )
        .unwrap();
        let second = update_route_toml(
            Some(&first),
            &EndpointUpdate {
                base_url: Some("https://gateway.openai.com/v1"),
                model: None,
                api_key: None,
                route: None,
            },
        )
        .unwrap();
        let config = Config::from_toml_str(&second).unwrap();
        assert_eq!(config.routes[0].base_url, "https://gateway.openai.com/v1");
        assert_eq!(config.routes[0].model, "gpt-test");
        assert_eq!(config.routes[0].api_key.as_deref(), Some("sk-keep-me"));
    }

    #[test]
    fn update_route_toml_adds_a_primary_route_when_none_exist() {
        let existing = "[harness]\nmax_turns = 3\n";
        let rendered = update_route_toml(
            Some(existing),
            &EndpointUpdate {
                base_url: Some("https://api.deepseek.com/v1"),
                model: Some("deepseek-chat"),
                api_key: Some("sk-added"),
                route: None,
            },
        )
        .unwrap();
        let config = Config::from_toml_str(&rendered).unwrap();
        assert_eq!(config.routes.len(), 1);
        let primary = &config.routes[0];
        assert_eq!(primary.name, "primary");
        assert_eq!(primary.base_url, "https://api.deepseek.com/v1");
        assert_eq!(primary.model, "deepseek-chat");
        assert_eq!(primary.api_key.as_deref(), Some("sk-added"));
        assert_eq!(primary.api_key_env.as_deref(), Some("LLM_API_KEY"));
        assert_eq!(config.harness.max_turns, 3);
    }

    #[test]
    fn update_route_toml_creates_a_config_from_the_template_when_missing() {
        let rendered = update_route_toml(
            None,
            &EndpointUpdate {
                base_url: Some("https://api.openai.com/v1"),
                model: Some("gpt-test"),
                api_key: None,
                route: None,
            },
        )
        .unwrap();
        let config = Config::from_toml_str(&rendered).unwrap();
        assert_eq!(config.routes.len(), 1);
        assert_eq!(config.routes[0].name, "primary");
        assert_eq!(config.routes[0].base_url, "https://api.openai.com/v1");
        assert_eq!(config.routes[0].api_key, None);
        let report = inspect_config_text(Path::new("kimi.toml"), Some(&rendered));
        assert_eq!(report.reason, Some("missing_api_key"));
    }

    #[test]
    fn update_route_toml_rejects_invalid_inputs() {
        let template = Some(Config::template());
        for bad_url in ["", "ftp://example.com/v1", "https://", "https:///v1", "https://a b/v1"] {
            let result = update_route_toml(
                template,
                &EndpointUpdate {
                    base_url: Some(bad_url),
                    ..Default::default()
                },
            );
            assert!(result.is_err(), "base URL {bad_url:?} should be rejected");
        }
        assert!(update_route_toml(
            template,
            &EndpointUpdate {
                model: Some("   "),
                ..Default::default()
            }
        )
        .is_err());
        assert!(update_route_toml(
            template,
            &EndpointUpdate {
                api_key: Some("  "),
                ..Default::default()
            }
        )
        .is_err());
        assert!(update_route_toml(template, &EndpointUpdate::default()).is_err());
        let invalid = update_route_toml(
            Some("[harness\nmax_turns = "),
            &EndpointUpdate {
                model: Some("m"),
                ..Default::default()
            },
        )
        .unwrap_err()
        .to_string();
        assert!(invalid.contains("invalid"), "{invalid}");
        let missing_route = update_route_toml(
            template,
            &EndpointUpdate {
                model: Some("m"),
                route: Some("does-not-exist"),
                ..Default::default()
            },
        )
        .unwrap_err()
        .to_string();
        assert!(missing_route.contains("not found"), "{missing_route}");
    }
}
