//! The Kimi Harness runtime: durable agent loop, context epochs, verification,
//! poison handling, salvage, measured reporting and event publication.

pub mod poison;
pub mod report;
pub mod verification;

pub use poison::{diagnose, DoctorReport, PoisonFinding};
pub use report::{build_report, summarize_usage, SessionReport, UsageSummary};
pub use verification::{run_verification, VerificationCheck, VerificationReport};

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use kimi_core::{
    build_context_frame, collapse_ws, estimate_message_tokens, new_id, now_unix, prune_tool_output,
    render_state_delta, system_prompt, truncate_chars, Capsule, CapsulePatch, ChatMessage,
    ChatRequest, Config, CoreError, Event, Session, SessionStatus, Store, ToolSchema, WorkingItem,
    PENDING_AWAITING_MODEL, PENDING_AWAITING_TOOLS, PENDING_IDLE,
};
use kimi_provider::{Completion, ProviderError, ProviderEvent, Router};
use kimi_tools::{ToolOutcome as ExecuteOutcome, ToolRegistry};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum HarnessError {
    #[error("core error: {0}")]
    Core(#[from] CoreError),
    #[error("provider error: {0}")]
    Provider(#[from] ProviderError),
    #[error("tool registry error: {0}")]
    Tools(#[from] kimi_tools::ToolError),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("JSON error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("poisoned session: {0}")]
    Poisoned(String),
    #[error("precondition failed: {0}")]
    Precondition(String),
    #[error("{0}")]
    Verification(VerificationReport),
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct RunOptions {
    pub max_turns: Option<u32>,
    pub route: Option<String>,
    pub stream: Option<bool>,
    /// Request automatic salvage when resuming (no new prompt) a poisoned session.
    pub auto_salvage: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RunOutcome {
    pub session_id: String,
    /// completed | paused | failed | poisoned
    pub status: String,
    pub final_text: Option<String>,
    pub model_calls: u32,
    pub tool_calls: u32,
    pub stop_reason: Option<String>,
    pub error: Option<String>,
    pub salvaged_from: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SalvageResult {
    pub from_session: String,
    pub session_id: String,
    pub findings: Vec<PoisonFinding>,
    pub history_copied: usize,
    pub checkpoint_seq: i64,
}

struct RunVars {
    run_id: String,
    max_turns: u32,
    route: Option<String>,
    stream: bool,
    model_calls: u32,
    tool_calls: u32,
    salvaged_from: Option<String>,
}

/// In-process model backend hook (used by PocketLLM on iPadOS to invoke
/// llama.cpp / MLX directly without spinning up a local HTTP server).
pub trait LocalCompletionBackend: Send {
    fn complete(
        &mut self,
        request: &ChatRequest,
        stream: bool,
        run_id: &str,
        session_id: &str,
        on_event: &mut dyn FnMut(ProviderEvent),
    ) -> Result<Completion, ProviderError>;
}

/// A blocking, single-writer harness instance. Each process opened on the same
/// data directory shares durable state through SQLite; do not run two writers on
/// the same session simultaneously.
pub struct Harness {
    pub config: Config,
    pub base_dir: PathBuf,
    pub workspace: PathBuf,
    pub data_dir: PathBuf,
    pub store: Store,
    pub router: Router,
    pub tools: ToolRegistry,
    event_sink: Option<Box<dyn FnMut(Event)>>,
    local_backend: Option<Box<dyn LocalCompletionBackend>>,
}

impl Harness {
    pub fn open(config_path: &Path) -> Result<Self, HarnessError> {
        let config = Config::load(config_path)?;
        let parent = config_path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."));
        let base_dir = std::fs::canonicalize(parent)?;
        Self::from_config(config, &base_dir, None)
    }

    pub fn from_config(
        config: Config,
        base_dir: &Path,
        event_sink: Option<Box<dyn FnMut(Event)>>,
    ) -> Result<Self, HarnessError> {
        config.validate()?;
        let base_dir = std::fs::canonicalize(base_dir)?;
        let workspace = config.workspace(&base_dir);
        if !workspace.is_dir() {
            return Err(HarnessError::Precondition(format!(
                "workspace does not exist or is not a directory: {}",
                workspace.display()
            )));
        }
        let workspace = std::fs::canonicalize(&workspace)?;
        let data_dir = config.data_dir(&base_dir);
        std::fs::create_dir_all(&data_dir)?;
        let data_dir = std::fs::canonicalize(&data_dir)?;
        let store = Store::open(&data_dir.join("kimi.db"))?;
        let router = Router::new(&config, store.clone())?;
        let tools = ToolRegistry::new(&config, &workspace, &data_dir, store.clone())?;
        Ok(Self {
            config,
            base_dir,
            workspace,
            data_dir,
            store,
            router,
            tools,
            event_sink,
            local_backend: None,
        })
    }

    pub fn set_event_sink(&mut self, sink: Box<dyn FnMut(Event)>) {
        self.event_sink = Some(sink);
    }

    pub fn set_local_backend(&mut self, backend: Option<Box<dyn LocalCompletionBackend>>) {
        self.local_backend = backend;
    }

    /// Trigger an immediate epoch rollover (e.g. manual "Compact Now" or an
    /// iPadOS memory-pressure warning). Returns the new epoch number.
    pub fn compact_session(
        &mut self,
        session_id: &str,
        reason: &str,
    ) -> Result<i64, HarnessError> {
        let mut session = self.store.get_session(session_id)?;
        let schemas = self.tools.schemas();
        let (input_limit, _) = self.input_limits(None);
        let context = self.store.load_context(&session.id, session.epoch)?;
        let messages = compose_messages(&context);
        let estimate = estimate_message_tokens(&messages, &schemas);
        self.rollover_context(&mut session, reason, estimate, input_limit)?;
        Ok(session.epoch)
    }

    /// Compact JSON snapshot for embedded UIs (iPad cache & capsule inspector).
    pub fn cache_summary(&self, session_id: &str) -> Result<Value, HarnessError> {
        let session = self.store.get_session(session_id)?;
        let schemas = self.tools.schemas();
        let (input_limit, soft_limit) = self.input_limits(None);
        let context = self.store.load_context(&session.id, session.epoch)?;
        let messages = compose_messages(&context);
        let estimate = estimate_message_tokens(&messages, &schemas);
        let report = build_report(&self.store, &self.config, session_id)?;
        Ok(json!({
            "session_id": session.id,
            "title": session.title,
            "status": session.status.as_str(),
            "epoch": session.epoch,
            "capsule_revision": session.capsule_revision,
            "capsule": session.capsule,
            "working_set": session.working_set,
            "prompt_estimate": estimate,
            "input_limit": input_limit,
            "soft_limit": soft_limit,
            "auto_compact_pct": self.config.harness.auto_compact_pct.clamp(40, 95),
            "usage": {
                "responses": report.usage.responses,
                "prompt_tokens": report.usage.prompt_tokens_reported,
                "completion_tokens": report.usage.completion_tokens_reported,
                "cached_tokens": report.usage.cached_tokens_reported,
                "cache_hit_rate": report.usage.cache_hit_rate,
            },
            "compactions": report.compactions,
            "tool_results_pruned": report.tool_results_pruned,
            "history_entries": report.history_entries,
        }))
    }

    fn emit(&mut self, session_id: &str, kind: &str, data: Value) -> Result<Event, HarnessError> {
        Ok(record_event(
            &self.store,
            &mut self.event_sink,
            session_id,
            kind,
            data,
        )?)
    }

    pub fn doctor(&self, session_id: &str) -> Result<DoctorReport, HarnessError> {
        Ok(diagnose(&self.store, session_id, &self.config)?)
    }

    pub fn report(&self, session_id: &str) -> Result<SessionReport, HarnessError> {
        Ok(build_report(&self.store, &self.config, session_id)?)
    }

    /// Run preflight checks without spending model tokens. When no session id
    /// is supplied the latest readable session is used as context if present.
    pub fn verify(
        &mut self,
        session_id: Option<&str>,
        opts: &RunOptions,
    ) -> Result<VerificationReport, HarnessError> {
        let session = match session_id {
            Some(id) => Some(self.store.get_session(id)?),
            None => self.store.latest_session()?,
        };
        let max_turns = opts
            .max_turns
            .unwrap_or(self.config.harness.max_turns)
            .max(1);
        let run_id = new_id("verify");
        let schemas = self.tools.schemas();
        let report = run_verification(
            &self.config,
            &self.workspace,
            &self.data_dir,
            &self.store,
            &self.router,
            &schemas,
            session.as_ref(),
            max_turns,
            opts.route.as_deref(),
            &run_id,
        );
        if let Some(s) = &session {
            let details = serde_json::to_value(&report)?;
            self.store.record_verification(
                &s.id,
                &run_id,
                "manual_verify",
                report.passed,
                &details,
            )?;
            if matches!(session_id, Some(_)) {
                self.emit(
                    &s.id,
                    if report.passed {
                        "verification.passed"
                    } else {
                        "verification.failed"
                    },
                    details,
                )?;
            }
        }
        Ok(report)
    }

    fn create_new_session(&mut self, task: &str) -> Result<Session, HarnessError> {
        let normalized = collapse_ws(task);
        let goal = truncate_chars(&normalized, 2_000);
        let title = if normalized.is_empty() {
            "Untitled session".to_string()
        } else {
            truncate_chars(&normalized, 80)
        };
        let capsule = Capsule::new(goal);
        let mut session =
            self.store
                .create_session(&self.workspace.to_string_lossy(), &title, &capsule, None)?;
        session.epoch = 1;
        let frame = build_context_frame(
            &session.capsule,
            session.capsule_revision,
            session.epoch,
            &session.working_set,
            &[],
        );
        let epoch = session.epoch;
        let revision = session.capsule_revision;
        let checkpoint = self.store.append_context_message(
            &mut session,
            epoch,
            "checkpoint",
            &ChatMessage::user(frame),
            None,
            &json!({"initial": true, "capsule_revision": revision}),
        )?;
        let user = self.store.append_context_message(
            &mut session,
            epoch,
            "user",
            &ChatMessage::user(task),
            None,
            &json!({}),
        )?;
        session.pending_state = PENDING_AWAITING_MODEL.into();
        session.status = SessionStatus::Paused;
        session.updated_at = now_unix();
        self.store.save_session(&session)?;
        self.emit(
            &session.id,
            "session.created",
            json!({
                "session_id": session.id,
                "title": session.title,
                "goal": session.capsule.goal,
                "workspace": session.workspace,
                "checkpoint_seq": checkpoint.seq,
            }),
        )?;
        self.emit(
            &session.id,
            "user.message",
            json!({"seq": user.seq, "text": task}),
        )?;
        Ok(session)
    }

    fn compact_before_followup(
        &mut self,
        session: &mut Session,
        only_route: Option<&str>,
    ) -> Result<(), HarnessError> {
        let context = self.store.load_context(&session.id, session.epoch)?;
        if context.len() < 3 {
            return Ok(());
        }
        let (input_limit, soft_limit) = self.input_limits(only_route);
        let messages = compose_messages(&context);
        let tools = self.tools.schemas();
        let estimate = estimate_message_tokens(&messages, &tools);
        if estimate > soft_limit {
            self.rollover_context(session, "follow_up", estimate, input_limit)?;
        }
        Ok(())
    }

    fn input_limits(&self, only_route: Option<&str>) -> (usize, usize) {
        let routes = self.config.selected_routes(only_route);
        let widest = routes
            .iter()
            .map(|r| self.config.harness.max_context_tokens.min(r.context_window))
            .max()
            .unwrap_or(self.config.harness.max_context_tokens);
        let input_limit = widest
            .saturating_sub(self.config.harness.reserve_output_tokens)
            .max(1);
        let pct = usize::from(self.config.harness.auto_compact_pct.clamp(40, 95));
        (input_limit, (input_limit.saturating_mul(pct) / 100).max(1))
    }

    fn is_initial_checkpoint_only(
        &self,
        session_id: &str,
        context: &[kimi_core::store::ContextItem],
    ) -> Result<bool, HarnessError> {
        if context.len() != 2 {
            return Ok(false);
        }
        if context[0].message.role != "user" || context[1].message.role != "user" {
            return Ok(false);
        }
        let Some(first) = &context[0].message.content else {
            return Ok(false);
        };
        if !first.starts_with("<kimi_epoch") {
            return Ok(false);
        }
        let history = self.store.history_at(session_id, context[0].seq)?;
        Ok(history
            .map(|h| {
                h.kind == "checkpoint"
                    && h.metadata.get("initial").and_then(|v| v.as_bool()) == Some(true)
            })
            .unwrap_or(false))
    }

    /// Replace the live epoch with a checkpoint containing the capsule, bounded
    /// working set and a few bounded recent-turn excerpts. Full history remains
    /// in SQLite. A rollover is the one intentional prefix-cache break.
    fn rollover_context(
        &mut self,
        session: &mut Session,
        reason: &str,
        old_estimate: usize,
        input_limit: usize,
    ) -> Result<(), HarnessError> {
        let old_epoch = session.epoch;
        let context = self.store.load_context(&session.id, old_epoch)?;
        let excerpt_limit = self
            .config
            .harness
            .max_history_excerpt_chars
            .clamp(160, 4_000);
        let mut excerpts: Vec<String> = Vec::new();
        for item in &context {
            let msg = &item.message;
            let Some(content) = msg.content.as_deref() else {
                continue;
            };
            if content.trim().is_empty() {
                continue;
            }
            if msg.role == "user" {
                if content.starts_with("<kimi_epoch") || content.starts_with("<kimi_state_update") {
                    continue;
                }
                excerpts.push(format!(
                    "[history #{} user] {}",
                    item.seq,
                    truncate_chars(content.trim(), excerpt_limit)
                ));
            } else if msg.role == "assistant" {
                excerpts.push(format!(
                    "[history #{} assistant] {}",
                    item.seq,
                    truncate_chars(content.trim(), excerpt_limit)
                ));
            }
        }
        let keep_turns = self.config.harness.recent_turns.min(20);
        if excerpts.len() > keep_turns {
            excerpts.drain(0..excerpts.len() - keep_turns);
        }
        let max_work = self.config.harness.max_working_items.max(1);
        if session.working_set.len() > max_work {
            session
                .working_set
                .sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
            session.working_set.truncate(max_work);
        }
        session.working_set.sort_by(|a, b| a.path.cmp(&b.path));
        session.epoch = old_epoch + 1;
        let frame = build_context_frame(
            &session.capsule,
            session.capsule_revision,
            session.epoch,
            &session.working_set,
            &excerpts,
        );
        let entry = self.store.append_context_message(
            session,
            session.epoch,
            "checkpoint",
            &ChatMessage::user(frame),
            None,
            &json!({
                "compacted_from_epoch": old_epoch,
                "reason": reason,
                "old_prompt_estimate": old_estimate,
                "input_limit": input_limit,
                "capsule_revision": session.capsule_revision,
                "recent_excerpts": excerpts.len(),
            }),
        )?;
        session.updated_at = now_unix();
        self.store.save_session(session)?;
        self.emit(
            &session.id,
            "context.compacted",
            json!({
                "from_epoch": old_epoch,
                "to_epoch": session.epoch,
                "reason": reason,
                "old_prompt_estimate": old_estimate,
                "input_limit": input_limit,
                "history_seq": entry.seq,
                "recent_excerpts": excerpts.len(),
                "working_items": session.working_set.len(),
            }),
        )?;
        Ok(())
    }

    /// Main entry point. `session_id=None` creates a new session (task required).
    /// On an existing session with `task=None`, pending work is resumed; a
    /// poisoned session is refused unless `auto_salvage` is enabled, in which
    /// case a child session is forked and continued.
    pub fn run(
        &mut self,
        session_id: Option<&str>,
        task: Option<&str>,
        opts: &RunOptions,
    ) -> Result<RunOutcome, HarnessError> {
        let max_turns = opts
            .max_turns
            .unwrap_or(self.config.harness.max_turns)
            .max(1);
        let stream = opts.stream.unwrap_or(self.config.harness.stream);
        let only_route = opts.route.clone();
        let mut salvaged_from: Option<String> = None;
        let mut is_resumed = false;
        let mut session: Session;

        match session_id {
            None => {
                let task = task.ok_or_else(|| {
                    HarnessError::Precondition("a new session needs a non-empty task".into())
                })?;
                if task.trim().is_empty() {
                    return Err(HarnessError::Precondition("task must not be empty".into()));
                }
                session = self.create_new_session(task)?;
            }
            Some(id) => {
                let doc = diagnose(&self.store, id, &self.config)?;
                let mut sid = id.to_string();
                if doc.poisoned {
                    if task.is_none() && (opts.auto_salvage || self.config.harness.auto_salvage) {
                        let salvaged = self.salvage(&sid)?;
                        salvaged_from = Some(sid);
                        sid = salvaged.session_id;
                    } else {
                        return Err(HarnessError::Poisoned(format!(
                            "session {id} is poisoned ({}). Inspect with `doctor` and salvage it before continuing. Findings: {}",
                            doc.critical_codes().join(", "),
                            doc.summary()
                        )));
                    }
                }
                let mut s = self.store.get_session(&sid)?;
                if let Some(t) = task {
                    if s.quarantined || s.status == SessionStatus::Salvaged {
                        return Err(HarnessError::Precondition(format!(
                            "session {} is quarantined/salvaged; continue its child or start a new session",
                            s.id
                        )));
                    }
                    if s.pending_state != PENDING_IDLE || s.status == SessionStatus::Running {
                        return Err(HarnessError::Precondition(format!(
                            "session {} has unfinished work; resume it without a new prompt first",
                            s.id
                        )));
                    }
                    if t.trim().is_empty() {
                        return Err(HarnessError::Precondition(
                            "follow-up prompt must not be empty".into(),
                        ));
                    }
                    self.compact_before_followup(&mut s, only_route.as_deref())?;
                    let followup_epoch = s.epoch;
                    let entry = self.store.append_context_message(
                        &mut s,
                        followup_epoch,
                        "user",
                        &ChatMessage::user(t),
                        None,
                        &json!({}),
                    )?;
                    s.pending_state = PENDING_AWAITING_MODEL.into();
                    s.status = SessionStatus::Paused;
                    s.last_error = None;
                    s.updated_at = now_unix();
                    self.store.save_session(&s)?;
                    self.emit(&s.id, "user.message", json!({"seq": entry.seq, "text": t}))?;
                } else {
                    if s.pending_state == PENDING_IDLE {
                        return Err(HarnessError::Precondition(format!(
                            "session {} is idle; nothing to resume (use --prompt to continue)",
                            s.id
                        )));
                    }
                    is_resumed = true;
                }
                session = s;
            }
        }

        let vars = RunVars {
            run_id: new_id("run"),
            max_turns,
            route: only_route,
            stream,
            model_calls: 0,
            tool_calls: 0,
            salvaged_from,
        };
        let run_id = vars.run_id.clone();
        self.emit(
            &session.id,
            "run.started",
            json!({
                "run_id": run_id,
                "session_id": session.id,
                "max_turns": max_turns,
                "route": vars.route,
                "stream": stream,
                "resumed": is_resumed,
                "salvaged_from": vars.salvaged_from,
            }),
        )?;
        self.emit(
            &session.id,
            "verification.started",
            json!({"run_id": run_id}),
        )?;
        let schemas = self.tools.schemas();
        let vreport = run_verification(
            &self.config,
            &self.workspace,
            &self.data_dir,
            &self.store,
            &self.router,
            &schemas,
            Some(&session),
            max_turns,
            vars.route.as_deref(),
            &run_id,
        );
        let vvalue = serde_json::to_value(&vreport)?;
        self.store
            .record_verification(&session.id, &run_id, "pre_run", vreport.passed, &vvalue)?;
        if !vreport.passed {
            session.status = SessionStatus::Paused;
            session.updated_at = now_unix();
            self.store.save_session(&session)?;
            self.emit(
                &session.id,
                "verification.failed",
                json!({
                    "run_id": run_id,
                    "long_run": vreport.long_run,
                    "checks": vreport.checks,
                }),
            )?;
            let _ = self.emit(
                &session.id,
                "run.failed",
                json!({
                    "run_id": run_id,
                    "phase": "verification",
                    "error": "verification failed; no model call was made",
                    "checks": vreport.checks,
                }),
            );
            return Err(HarnessError::Verification(vreport));
        }
        self.emit(
            &session.id,
            "verification.passed",
            json!({
                "run_id": run_id,
                "long_run": vreport.long_run,
                "checks": vreport.checks,
            }),
        )?;
        session.status = SessionStatus::Running;
        session.last_error = None;
        session.updated_at = now_unix();
        self.store.save_session(&session)?;
        self.router.begin_run();

        let mut vars = vars;
        let mut needs_resume_snapshot = is_resumed;
        let mut emergency_fresh_epoch = false;

        'run: loop {
            match session.pending_state.as_str() {
                PENDING_AWAITING_TOOLS => {
                    self.process_pending_tools(&mut session, &mut vars)?;
                    let doc = diagnose(&self.store, &session.id, &self.config)?;
                    if doc.poisoned {
                        let error = doc.summary();
                        session.status = SessionStatus::Poisoned;
                        session.last_error = Some(error.clone());
                        session.updated_at = now_unix();
                        self.store.save_session(&session)?;
                        self.emit(&session.id, "poison.detected", json!({"report": doc}))?;
                        let outcome = RunOutcome {
                            session_id: session.id.clone(),
                            status: "poisoned".into(),
                            final_text: None,
                            model_calls: vars.model_calls,
                            tool_calls: vars.tool_calls,
                            stop_reason: Some("poison_detected".into()),
                            error: Some(error),
                            salvaged_from: vars.salvaged_from.clone(),
                        };
                        let data = serde_json::to_value(&outcome)?;
                        self.emit(&session.id, "run.completed", data)?;
                        return Ok(outcome);
                    }
                    continue;
                }
                PENDING_AWAITING_MODEL => {}
                _ => {
                    return Err(HarnessError::Precondition(format!(
                        "session {} has invalid pending_state '{}'",
                        session.id, session.pending_state
                    )));
                }
            }

            if vars.model_calls >= vars.max_turns {
                session.status = SessionStatus::Paused;
                session.updated_at = now_unix();
                self.store.save_session(&session)?;
                let outcome = RunOutcome {
                    session_id: session.id.clone(),
                    status: "paused".into(),
                    final_text: None,
                    model_calls: vars.model_calls,
                    tool_calls: vars.tool_calls,
                    stop_reason: Some("max_turns".into()),
                    error: None,
                    salvaged_from: vars.salvaged_from.clone(),
                };
                let data = serde_json::to_value(&outcome)?;
                self.emit(&session.id, "run.paused", data.clone())?;
                self.emit(&session.id, "run.completed", data)?;
                return Ok(outcome);
            }

            let schemas = self.tools.schemas();
            let (input_limit, soft_limit) = self.input_limits(vars.route.as_deref());
            let mut context = self.store.load_context(&session.id, session.epoch)?;
            let mut messages = compose_messages(&context);
            let mut estimate = estimate_message_tokens(&messages, &schemas);
            let mut fresh_epoch = emergency_fresh_epoch;

            let initial_only = self.is_initial_checkpoint_only(&session.id, &context)?;
            let needs_rollover = estimate > input_limit || (!initial_only && estimate > soft_limit);
            if needs_rollover {
                let reason = if estimate > input_limit {
                    "context_limit"
                } else {
                    "soft_limit"
                };
                self.rollover_context(&mut session, reason, estimate, input_limit)?;
                context = self.store.load_context(&session.id, session.epoch)?;
                messages = compose_messages(&context);
                estimate = estimate_message_tokens(&messages, &schemas);
                fresh_epoch = true;
                needs_resume_snapshot = false;
            }

            if needs_resume_snapshot {
                let snapshot = format!(
                    "<kimi_state_update revision=\"{}\" full=\"true\">\n{}\n</kimi_state_update>",
                    session.capsule_revision,
                    session.capsule.render()
                );
                let snapshot_epoch = session.epoch;
                let snapshot_revision = session.capsule_revision;
                self.store.append_context_message(
                    &mut session,
                    snapshot_epoch,
                    "state_snapshot",
                    &ChatMessage::user(snapshot),
                    None,
                    &json!({"capsule_revision": snapshot_revision, "resumed": true}),
                )?;
                session.updated_at = now_unix();
                self.store.save_session(&session)?;
                needs_resume_snapshot = false;
                context = self.store.load_context(&session.id, session.epoch)?;
                messages = compose_messages(&context);
                estimate = estimate_message_tokens(&messages, &schemas);
                if estimate > soft_limit {
                    self.rollover_context(&mut session, "resume_snapshot", estimate, input_limit)?;
                    context = self.store.load_context(&session.id, session.epoch)?;
                    messages = compose_messages(&context);
                    estimate = estimate_message_tokens(&messages, &schemas);
                    fresh_epoch = true;
                }
            }

            if estimate > input_limit {
                let error = format!(
                    "context estimate {estimate} tokens exceeds the best eligible input limit {input_limit}; no model call was made"
                );
                session.status = SessionStatus::Failed;
                session.last_error = Some(error.clone());
                session.updated_at = now_unix();
                self.store.save_session(&session)?;
                self.emit(
                    &session.id,
                    "provider.error",
                    json!({
                        "run_id": vars.run_id, "message": error, "error_type": "context_fit_failed",
                        "http_status": null, "poisonous": false, "attempts": [],
                    }),
                )?;
                let outcome = RunOutcome {
                    session_id: session.id.clone(),
                    status: "failed".into(),
                    final_text: None,
                    model_calls: vars.model_calls,
                    tool_calls: vars.tool_calls,
                    stop_reason: Some("context_fit_failed".into()),
                    error: Some(error),
                    salvaged_from: vars.salvaged_from.clone(),
                };
                let _ = self.emit(&session.id, "run.failed", serde_json::to_value(&outcome)?);
                return Ok(outcome);
            }

            let context_chars = estimate_context_chars(&messages, &schemas);
            let request = ChatRequest {
                model: String::new(),
                messages,
                tools: schemas.clone(),
                tool_choice: if schemas.is_empty() {
                    None
                } else {
                    Some("auto".into())
                },
                max_tokens: None,
                temperature: self.config.harness.temperature,
                extra_body: Default::default(),
            };
            let provider_result = self.call_provider(
                &request,
                vars.route.as_deref(),
                vars.stream,
                &vars.run_id,
                &session.id,
            )?;
            let completion: Completion = match provider_result {
                Ok(c) => c,
                Err(err) => {
                    let is_context_length =
                        matches!(err, ProviderError::ContextLengthExceeded { .. });
                    let poisonous = is_context_length
                        || match &err {
                            ProviderError::AllFailed {
                                error_type,
                                message,
                                ..
                            } => classify_session_poison(error_type.as_deref(), message),
                            _ => false,
                        };
                    let details = provider_error_details(&err, poisonous, &vars.run_id);
                    self.emit(&session.id, "provider.error", details)?;
                    if is_context_length && !fresh_epoch {
                        // One emergency checkpoint and retry; if the fresh epoch
                        // also overflows, stop and let doctor/salvage handle it.
                        self.rollover_context(
                            &mut session,
                            "context_length_exceeded",
                            estimate,
                            input_limit,
                        )?;
                        emergency_fresh_epoch = true;
                        needs_resume_snapshot = false;
                        continue 'run;
                    }
                    let message = err.to_string();
                    session.status = SessionStatus::Failed;
                    session.last_error = Some(message.clone());
                    session.updated_at = now_unix();
                    self.store.save_session(&session)?;
                    let outcome = RunOutcome {
                        session_id: session.id.clone(),
                        status: "failed".into(),
                        final_text: None,
                        model_calls: vars.model_calls,
                        tool_calls: vars.tool_calls,
                        stop_reason: Some("provider_error".into()),
                        error: Some(message.clone()),
                        salvaged_from: vars.salvaged_from.clone(),
                    };
                    self.emit(
                        &session.id,
                        "run.failed",
                        json!({
                            "run_id": vars.run_id,
                            "phase": "provider",
                            "error": message,
                            "outcome": outcome,
                        }),
                    )?;
                    return Ok(outcome);
                }
            };

            vars.model_calls += 1;
            emergency_fresh_epoch = false;
            let route_name = completion.route.name.clone();
            let model = completion
                .response
                .model
                .clone()
                .unwrap_or_else(|| completion.route.model.clone());
            let usage = completion.response.usage.clone();
            self.store.record_usage(
                &session.id,
                &route_name,
                &model,
                &usage,
                completion.response.raw_usage.as_ref(),
                completion.prompt_estimate.max(estimate),
                completion.context_chars.max(context_chars),
            )?;
            let cache_hit_rate = match (usage.cached_tokens, usage.prompt_tokens) {
                (Some(cached), Some(prompt)) if prompt > 0 => Some(cached as f64 / prompt as f64),
                _ => None,
            };
            self.emit(
                &session.id,
                "response.completed",
                json!({
                    "run_id": vars.run_id,
                    "turn": vars.model_calls,
                    "route": route_name,
                    "model": model,
                    "finish_reason": completion.response.finish_reason,
                    "usage_reported": usage.has_any(),
                    "prompt_tokens": usage.prompt_tokens,
                    "completion_tokens": usage.completion_tokens,
                    "total_tokens": usage.total_tokens,
                    "cached_tokens": usage.cached_tokens,
                    "cache_creation_tokens": usage.cache_creation_tokens,
                    "uncached_prompt_tokens": usage.uncached_prompt_tokens,
                    "cache_reported": usage.cached_tokens.is_some(),
                    "cache_hit_rate": cache_hit_rate,
                    "prompt_estimate": completion.prompt_estimate,
                    "context_chars": completion.context_chars,
                    "attempts": completion.attempts,
                }),
            )?;

            let mut response = completion.response;
            let assistant_seq = session.next_seq + 1;
            // Provider call ids are not guaranteed unique across turns (some
            // local servers reuse "call_0"). Namespace them per stored message
            // so the durable tool journal and resume logic are unambiguous.
            for (index, call) in response.tool_calls.iter_mut().enumerate() {
                call.id = format!("call_{assistant_seq}_{index}");
                if call.kind.is_empty() {
                    call.kind = "function".into();
                }
            }

            if response.tool_calls.is_empty() {
                let final_text = response.content.clone().unwrap_or_default();
                if final_text.trim().is_empty() {
                    let error = format!(
                        "assistant returned no final text and no tool calls (finish_reason={:?})",
                        response.finish_reason
                    );
                    self.emit(
                        &session.id,
                        "provider.error",
                        json!({
                            "run_id": vars.run_id, "message": error, "error_type": "empty_response",
                            "http_status": null, "poisonous": false, "attempts": [],
                        }),
                    )?;
                    session.status = SessionStatus::Failed;
                    session.last_error = Some(error.clone());
                    session.updated_at = now_unix();
                    self.store.save_session(&session)?;
                    let outcome = RunOutcome {
                        session_id: session.id.clone(),
                        status: "failed".into(),
                        final_text: None,
                        model_calls: vars.model_calls,
                        tool_calls: vars.tool_calls,
                        stop_reason: Some("empty_response".into()),
                        error: Some(error),
                        salvaged_from: vars.salvaged_from.clone(),
                    };
                    let _ = self.emit(&session.id, "run.failed", json!({
                        "run_id": vars.run_id, "phase": "provider", "error": outcome.error, "outcome": outcome,
                    }));
                    return Ok(outcome);
                }
                let msg = ChatMessage {
                    role: "assistant".into(),
                    content: Some(final_text.clone()),
                    reasoning_content: response.reasoning_content.clone(),
                    ..Default::default()
                };
                let final_epoch = session.epoch;
                let entry = self.store.append_context_message(
                    &mut session,
                    final_epoch,
                    "assistant_final",
                    &msg,
                    None,
                    &json!({"finish_reason": response.finish_reason}),
                )?;
                debug_assert_eq!(entry.seq, assistant_seq);
                self.emit(
                    &session.id,
                    "assistant.message",
                    json!({"seq": entry.seq, "content": final_text, "has_tool_calls": false}),
                )?;
                let before = session.capsule.clone();
                let mut done = before.clone();
                done.current_step = "delivered final response".into();
                done.next_step = "awaiting a user follow-up".into();
                let changed = done.clone().normalized() != before;
                if changed {
                    self.store.update_capsule(&mut session, &done, entry.seq)?;
                }
                session.pending_state = PENDING_IDLE.into();
                session.status = SessionStatus::Idle;
                session.last_error = None;
                session.updated_at = now_unix();
                self.store.save_session(&session)?;
                if changed {
                    self.emit(
                        &session.id,
                        "state.updated",
                        json!({
                            "revision": session.capsule_revision,
                            "capsule": session.capsule,
                            "changed": changed_fields(&before, &session.capsule),
                        }),
                    )?;
                }
                let outcome = RunOutcome {
                    session_id: session.id.clone(),
                    status: "completed".into(),
                    final_text: Some(final_text),
                    model_calls: vars.model_calls,
                    tool_calls: vars.tool_calls,
                    stop_reason: None,
                    error: None,
                    salvaged_from: vars.salvaged_from.clone(),
                };
                self.emit(
                    &session.id,
                    "run.completed",
                    serde_json::to_value(&outcome)?,
                )?;
                return Ok(outcome);
            }

            let tool_calls = response.tool_calls.clone();
            let msg = ChatMessage::assistant_tool_calls(
                response.content.clone(),
                tool_calls.clone(),
                response.reasoning_content.clone(),
            );
            let assistant_epoch = session.epoch;
            let entry = self.store.append_context_message(
                &mut session,
                assistant_epoch,
                "assistant_tool_call",
                &msg,
                response.content.as_deref(),
                &json!({
                    "tool_calls": tool_calls,
                    "finish_reason": response.finish_reason,
                    "reasoning_chars": response.reasoning_content.as_deref().map(|r| r.chars().count()).unwrap_or(0),
                }),
            )?;
            debug_assert_eq!(entry.seq, assistant_seq);
            self.emit(
                &session.id,
                "assistant.message",
                json!({
                    "seq": entry.seq,
                    "content": response.content.clone().unwrap_or_default(),
                    "has_tool_calls": true,
                    "tool_calls": tool_calls.iter().map(|c| json!({
                        "id": c.id, "name": c.function.name,
                        "arguments_preview": truncate_chars(&c.function.arguments, 300),
                    })).collect::<Vec<_>>(),
                }),
            )?;
            session.pending_state = PENDING_AWAITING_TOOLS.into();
            session.status = SessionStatus::Running;
            session.updated_at = now_unix();
            self.store.save_session(&session)?;
        }
    }

    fn call_provider(
        &mut self,
        request: &ChatRequest,
        only: Option<&str>,
        stream: bool,
        run_id: &str,
        session_id: &str,
    ) -> Result<Result<Completion, ProviderError>, HarnessError> {
        let mut sink = self.event_sink.take();
        let store = self.store.clone();
        let sid = session_id.to_string();
        let mut callback_error: Option<CoreError> = None;
        let mut callback = |pe: ProviderEvent| {
            let data = match pe.data {
                Value::Object(mut map) => {
                    map.insert("route".into(), Value::String(pe.route.clone()));
                    Value::Object(map)
                }
                other => json!({"route": pe.route, "data": other}),
            };
            if let Err(e) = record_event(&store, &mut sink, &sid, &pe.kind, data) {
                callback_error = Some(e);
            }
        };
        let result = if let Some(mut backend) = self.local_backend.take() {
            let res = backend.complete(request, stream, run_id, session_id, &mut callback);
            self.local_backend = Some(backend);
            res
        } else {
            self.router
                .complete(request, only, stream, run_id, &mut callback)
        };
        self.event_sink = sink;
        if let Some(e) = callback_error {
            return Err(HarnessError::Core(e));
        }
        Ok(result)
    }

    fn apply_update_state(
        &mut self,
        session: &mut Session,
        args_json: &str,
        predicted_seq: i64,
    ) -> ExecuteOutcome {
        let fail = |message: String| ExecuteOutcome {
            content: format!("Error: {message}"),
            is_error: true,
        };
        let value: Value = match serde_json::from_str(args_json) {
            Ok(v) => v,
            Err(e) => return fail(format!("update_state arguments are not valid JSON: {e}")),
        };
        let patch = match CapsulePatch::from_json(&value) {
            Ok(p) => p,
            Err(e) => return fail(e.to_string()),
        };
        let before = session.capsule.clone();
        let mut updated = before.clone();
        if let Err(e) = updated.apply_patch(&patch) {
            return fail(format!("update_state rejected: {e}"));
        }
        if updated == before {
            return ExecuteOutcome {
                content: format!(
                    "State unchanged at revision {}. A no-op update is not recorded.",
                    session.capsule_revision
                ),
                is_error: false,
            };
        }
        match self.store.update_capsule(session, &updated, predicted_seq) {
            Ok(true) => ExecuteOutcome {
                content: format!(
                    "State capsule updated to revision {}. The harness will append a compact state delta after this tool batch.",
                    session.capsule_revision
                ),
                is_error: false,
            },
            Ok(false) => ExecuteOutcome {
                content: format!(
                    "State unchanged at revision {}.",
                    session.capsule_revision
                ),
                is_error: false,
            },
            Err(e) => fail(format!("failed to persist state update: {e}")),
        }
    }

    /// Complete every tool call of the last assistant message. Durable ordering:
    /// mark running -> execute -> persist journal outcome -> append live/history.
    /// A crash therefore either replays a read-only call, reuses the stored
    /// outcome, or (for an uncertain side-effecting call) inserts a clear
    /// interrupted notice instead of risking a duplicate side effect.
    fn process_pending_tools(
        &mut self,
        session: &mut Session,
        vars: &mut RunVars,
    ) -> Result<(), HarnessError> {
        let context = self.store.load_context(&session.id, session.epoch)?;
        let existing_results: HashSet<String> = context
            .iter()
            .filter(|c| c.message.role == "tool")
            .filter_map(|c| c.message.tool_call_id.clone())
            .collect();
        let assistant = context
            .iter()
            .rev()
            .find(|c| {
                c.message.role == "assistant"
                    && c.message.tool_calls.as_ref().map(|v| !v.is_empty()).unwrap_or(false)
            })
            .cloned()
            .ok_or_else(|| {
                HarnessError::Core(CoreError::Invalid(
                    "pending_state=awaiting_tools but no assistant tool call exists in the live epoch"
                        .into(),
                ))
            })?;
        let calls = assistant.message.tool_calls.clone().unwrap_or_default();
        let state_before = session.capsule.clone();

        for call in calls {
            let name = call.function.name.clone();
            let args_value: Value =
                serde_json::from_str(&call.function.arguments).unwrap_or(Value::Null);
            let max_work = self.config.harness.max_working_items.max(1);

            if existing_results.contains(&call.id) {
                // Result already appended before a crash. Do not re-execute or
                // duplicate the tool message; repair working-set memory if the
                // previous process stopped before saving it.
                if let Some(ex) = self.store.tool_execution(&session.id, &call.id)? {
                    if let Some(result) = &ex.result {
                        update_working_set(
                            session,
                            &ex.tool_name,
                            &args_value,
                            result,
                            ex.status != "completed",
                            max_work,
                        );
                    }
                }
                continue;
            }

            let side_effecting = self.tools.side_effecting(&name);
            let existing = match self.store.tool_execution(&session.id, &call.id)? {
                Some(ex) => Some(ex),
                None => {
                    let ex = self.store.begin_tool_execution(
                        &session.id,
                        &call.id,
                        &name,
                        &call.function.arguments,
                        side_effecting,
                    )?;
                    Some(ex)
                }
            }
            .expect("journal row was just created");

            let (result, status, is_error, executed_now) = if matches!(
                existing.status.as_str(),
                "completed" | "error" | "interrupted"
            ) {
                // Outcome was persisted before the crash but its live
                // message was not appended yet: append it now, never re-run.
                let result = existing.result.clone().unwrap_or_default();
                let status = existing.status.clone();
                let is_error = status != "completed";
                (result, status, is_error, false)
            } else {
                self.emit(
                    &session.id,
                    "tool.started",
                    json!({
                        "call_id": call.id,
                        "name": name,
                        "args_preview": truncate_chars(&call.function.arguments, 500),
                        "resumed": existing.status == "running",
                    }),
                )?;
                if existing.status == "running" && existing.side_effecting {
                    let content = format!(
                            "Tool call `{name}` was interrupted by a harness stop or crash while running. Its side effects are UNKNOWN and it was not retried automatically. Inspect the workspace state before retrying this operation."
                        );
                    self.store.finish_tool_execution(
                        &session.id,
                        &call.id,
                        &content,
                        "interrupted",
                    )?;
                    (content, "interrupted".to_string(), true, false)
                } else {
                    let _ = self.store.mark_tool_running(&session.id, &call.id)?;
                    let outcome: ExecuteOutcome = if name == "update_state" {
                        let predicted = session.next_seq + 1;
                        self.apply_update_state(session, &call.function.arguments, predicted)
                    } else {
                        self.tools
                            .execute(&name, &call.function.arguments, &session.id)
                    };
                    let status = if outcome.is_error {
                        "error"
                    } else {
                        "completed"
                    };
                    self.store.finish_tool_execution(
                        &session.id,
                        &call.id,
                        &outcome.content,
                        status,
                    )?;
                    (outcome.content, status.to_string(), outcome.is_error, true)
                }
            };

            update_working_set(session, &name, &args_value, &result, is_error, max_work);

            let predicted = session.next_seq + 1;
            let prune_limit = self.config.harness.max_tool_result_chars.max(256);
            let (live_output, pruned) = prune_tool_output(&result, prune_limit, predicted);
            let tool_message = ChatMessage::tool(&call.id, &name, live_output);
            let metadata = json!({
                "call_id": call.id,
                "tool": name,
                "status": status,
                "is_error": is_error,
                "pruned": pruned,
                "full_chars": result.chars().count(),
            });
            let tool_epoch = session.epoch;
            let entry = self.store.append_context_message(
                session,
                tool_epoch,
                "tool_result",
                &tool_message,
                Some(&result),
                &metadata,
            )?;
            debug_assert_eq!(entry.seq, predicted);
            vars.tool_calls += 1;
            self.emit(
                &session.id,
                "tool.completed",
                json!({
                    "call_id": call.id,
                    "name": name,
                    "status": status,
                    "is_error": is_error,
                    "pruned": pruned,
                    "output_chars": result.chars().count(),
                    "output_preview": truncate_chars(&result, 500),
                    "history_seq": entry.seq,
                    "recovered": !executed_now,
                }),
            )?;
            session.updated_at = now_unix();
            self.store.save_session(session)?;
        }

        if session.capsule != state_before {
            let delta =
                render_state_delta(session.capsule_revision, &state_before, &session.capsule);
            let state_epoch = session.epoch;
            let state_revision = session.capsule_revision;
            self.store.append_context_message(
                session,
                state_epoch,
                "state_update",
                &ChatMessage::user(delta),
                None,
                &json!({
                    "capsule_revision": state_revision,
                    "automatic": true,
                }),
            )?;
            self.emit(
                &session.id,
                "state.updated",
                json!({
                    "revision": session.capsule_revision,
                    "capsule": session.capsule,
                    "changed": changed_fields(&state_before, &session.capsule),
                }),
            )?;
        }
        session.pending_state = PENDING_AWAITING_MODEL.into();
        session.updated_at = now_unix();
        self.store.save_session(session)?;
        Ok(())
    }

    /// Quarantine a poisoned/corrupt session and fork a healthy child from the
    /// last valid capsule revision. The child starts with a fresh epoch and a
    /// compact handoff; full prior history is copied for bounded local search.
    pub fn salvage(&mut self, session_id: &str) -> Result<SalvageResult, HarnessError> {
        let doctor = diagnose(&self.store, session_id, &self.config)?;
        let original = match self.store.get_session(session_id) {
            Ok(s) => Some(s),
            Err(CoreError::Invalid(_)) | Err(CoreError::Json(_)) => None,
            Err(e) => return Err(HarnessError::Core(e)),
        };
        if let Some(old) = &original {
            if let Some(existing_child) = &old.salvaged_to {
                return Err(HarnessError::Precondition(format!(
                    "session {session_id} was already salvaged to {existing_child}"
                )));
            }
        }
        let workspace = self.store.session_workspace(session_id)?;
        let old_title = original
            .as_ref()
            .map(|s| s.title.clone())
            .unwrap_or_else(|| {
                format!(
                    "session {}",
                    &session_id.chars().take(24).collect::<String>()
                )
            });
        let working_set = original
            .as_ref()
            .map(|s| s.working_set.clone())
            .unwrap_or_default();
        let revisions = self.store.capsule_revisions(session_id)?;
        let base_capsule = revisions
            .last()
            .map(|r| r.capsule.clone())
            .or_else(|| original.as_ref().map(|s| s.capsule.clone()))
            .unwrap_or_else(|| {
                Capsule::new(format!("Recover and complete the task from {old_title}"))
            });
        let codes = doctor.critical_codes();
        let reason = if codes.is_empty() {
            "manual recovery".to_string()
        } else {
            codes.join(", ")
        };
        let old_next = if base_capsule.next_step.trim().is_empty() {
            "continue toward the goal".to_string()
        } else {
            base_capsule.next_step.clone()
        };
        let note = truncate_chars(
            &format!(
                "Salvaged from session {session_id} ({reason}). The poisoned transcript was dropped from live context and remains searchable in full history. Verify workspace state before retrying any uncertain action."
            ),
            1_800,
        );
        let mut next_capsule = base_capsule.clone();
        next_capsule.progress = truncate_chars(
            &format!("{} [salvaged checkpoint]", next_capsule.progress),
            1_500,
        );
        next_capsule.current_step = truncate_chars(
            "Recovered from a quarantined session; verify workspace state before continuing",
            1_200,
        );
        next_capsule.next_step = truncate_chars(
            &format!("Verify workspace state and history, then: {old_next}"),
            1_500,
        );
        if next_capsule.decisions.len() >= 47 {
            let drain = next_capsule.decisions.len() - 45;
            next_capsule.decisions.drain(0..drain);
        }
        if !next_capsule.decisions.contains(&note) {
            next_capsule.decisions.push(note.clone());
        }
        if next_capsule.goal.trim().is_empty() {
            next_capsule.goal = "Recover and complete the task from the salvaged session".into();
        }
        next_capsule = next_capsule.normalized();
        let mut next_capsule = if next_capsule.validate().is_ok() {
            next_capsule
        } else {
            let mut fallback = Capsule::new("Recover and complete the salvaged task");
            fallback.decisions.push(note);
            fallback.current_step =
                "Recovered from a quarantined session; inspect workspace and history first".into();
            fallback.next_step =
                truncate_chars(&format!("Verify workspace state, then: {old_next}"), 1_500);
            fallback
        };
        next_capsule.normalize();

        let new_title = truncate_chars(&format!("salvaged: {old_title}"), 80);
        let mut child =
            self.store
                .create_session(&workspace, &new_title, &next_capsule, Some(session_id))?;
        self.emit(
            &session_id,
            "session.quarantined",
            json!({"salvaged_to": child.id, "codes": codes}),
        )
        .ok();
        let history_copied = self.store.clone_history(session_id, &child.id)?;
        child = self.store.get_session(&child.id)?;
        child.epoch = 1;
        child.pending_state = PENDING_AWAITING_MODEL.into();
        child.status = SessionStatus::Paused;
        child.working_set = working_set;
        let max_work = self.config.harness.max_working_items.max(1);
        if child.working_set.len() > max_work {
            child
                .working_set
                .sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
            child.working_set.truncate(max_work);
        }
        let frame = build_context_frame(
            &child.capsule,
            child.capsule_revision,
            child.epoch,
            &child.working_set,
            &[],
        );
        let child_epoch = child.epoch;
        let child_revision = child.capsule_revision;
        let entry = self.store.append_context_message(
            &mut child,
            child_epoch,
            "checkpoint",
            &ChatMessage::user(frame),
            None,
            &json!({
                "salvaged_from": session_id,
                "reason": reason,
                "history_copied": history_copied,
                "capsule_revision": child_revision,
            }),
        )?;
        child.updated_at = now_unix();
        self.store.save_session(&child)?;
        self.store.quarantine_session(session_id, &child.id)?;
        if let Some(mut old) = original {
            old.quarantined = true;
            old.salvaged_to = Some(child.id.clone());
            old.status = SessionStatus::Salvaged;
            old.updated_at = now_unix();
            let _ = self.store.save_session(&old);
        }
        self.emit(
            &child.id,
            "session.created",
            json!({
                "session_id": child.id,
                "title": child.title,
                "goal": child.capsule.goal,
                "workspace": child.workspace,
                "salvaged_from": session_id,
            }),
        )?;
        self.emit(
            &child.id,
            "session.salvaged",
            json!({
                "from_session": session_id,
                "to_session": child.id,
                "findings": doctor.findings,
                "history_copied": history_copied,
                "checkpoint_seq": entry.seq,
            }),
        )?;
        Ok(SalvageResult {
            from_session: session_id.to_string(),
            session_id: child.id,
            findings: doctor.findings,
            history_copied,
            checkpoint_seq: entry.seq,
        })
    }
}

fn record_event(
    store: &Store,
    sink: &mut Option<Box<dyn FnMut(Event)>>,
    session_id: &str,
    kind: &str,
    data: Value,
) -> Result<Event, CoreError> {
    let event = store.append_event(session_id, kind, &data)?;
    if let Some(callback) = sink.as_mut() {
        callback(event.clone());
    }
    Ok(event)
}

fn compose_messages(context: &[kimi_core::store::ContextItem]) -> Vec<ChatMessage> {
    let mut messages = Vec::with_capacity(context.len() + 1);
    messages.push(ChatMessage::system(system_prompt()));
    messages.extend(context.iter().map(|c| c.message.clone()));
    messages
}

fn estimate_context_chars(messages: &[ChatMessage], tools: &[ToolSchema]) -> usize {
    let messages_len: usize = messages
        .iter()
        .map(|m| {
            serde_json::to_string(m)
                .map(|s| s.chars().count())
                .unwrap_or(0)
        })
        .sum();
    let tools_len: usize = tools
        .iter()
        .map(|t| {
            serde_json::to_string(t)
                .map(|s| s.chars().count())
                .unwrap_or(0)
        })
        .sum();
    messages_len + tools_len
}

fn changed_fields(before: &Capsule, after: &Capsule) -> Vec<&'static str> {
    let mut changed = Vec::new();
    if before.goal != after.goal {
        changed.push("goal");
    }
    if before.progress != after.progress {
        changed.push("progress");
    }
    if before.current_step != after.current_step {
        changed.push("current_step");
    }
    if before.decisions != after.decisions {
        changed.push("decisions");
    }
    if before.constraints != after.constraints {
        changed.push("constraints");
    }
    if before.blockers != after.blockers {
        changed.push("blockers");
    }
    if before.next_step != after.next_step {
        changed.push("next_step");
    }
    changed
}

fn update_working_set(
    session: &mut Session,
    name: &str,
    args: &Value,
    _result: &str,
    is_error: bool,
    max_items: usize,
) {
    if is_error {
        return;
    }
    let summary = match name {
        "read_file" => "read (bounded excerpt)",
        "write_file" => "written (unified diff returned)",
        "edit_file" => "edited (unified diff returned)",
        _ => return,
    };
    let Some(path) = args.get("path").and_then(|p| p.as_str()) else {
        return;
    };
    let path = path.trim();
    if path.is_empty() {
        return;
    }
    let updated_at = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let item = WorkingItem {
        path: path.to_string(),
        summary: summary.to_string(),
        updated_at,
    };
    session.working_set.retain(|w| w.path != path);
    session.working_set.push(item);
    if session.working_set.len() > max_items {
        session
            .working_set
            .sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
        session.working_set.truncate(max_items);
    }
    session.working_set.sort_by(|a, b| a.path.cmp(&b.path));
}

fn classify_session_poison(error_type: Option<&str>, message: &str) -> bool {
    let et = error_type.unwrap_or("").to_ascii_lowercase();
    if et.contains("context_length") || et.contains("context_window") {
        return true;
    }
    let msg = message.to_ascii_lowercase();
    [
        "context length",
        "context_length",
        "maximum context",
        "too many tokens",
        "token limit",
        "tool_call_id",
        "tool_calls",
        "message ordering",
        "invalid message",
        "messages parameter",
    ]
    .iter()
    .any(|needle| msg.contains(needle))
}

fn provider_error_details(err: &ProviderError, poisonous: bool, run_id: &str) -> Value {
    let (message, error_type, http_status) = match err {
        ProviderError::NoRoutes(message) => (message.clone(), Some("no_route".to_string()), None),
        ProviderError::AllFailed {
            message,
            error_type,
            http_status,
            ..
        } => (message.clone(), error_type.clone(), *http_status),
        ProviderError::ContextLengthExceeded { message, .. } => (
            message.clone(),
            Some("context_length_exceeded".to_string()),
            None,
        ),
        ProviderError::StreamInterrupted { message, .. } => (
            message.clone(),
            Some("stream_interrupted".to_string()),
            None,
        ),
        ProviderError::Config(message) => {
            (message.clone(), Some("provider_config".to_string()), None)
        }
    };
    json!({
        "run_id": run_id,
        "message": message,
        "error_type": error_type,
        "http_status": http_status,
        "poisonous": poisonous,
        "attempts": serde_json::to_value(err.attempts()).unwrap_or(Value::Null),
    })
}
