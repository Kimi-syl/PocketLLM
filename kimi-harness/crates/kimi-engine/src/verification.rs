//! Pre-run verification.
//!
//! Every run gets cheap local preflight checks. Runs that could be long
//! (turn budget above the threshold, or an initially large context) also run
//! the user's configured verification commands, optionally probe provider
//! credentials via `GET /models`, and must show enough local quota headroom for
//! several requests. Checks fail closed before the first model call.

use std::fmt;
use std::io::Read;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use kimi_core::{
    build_context_frame, estimate_message_tokens, new_id, now_unix, system_prompt, ChatMessage,
    Config, Session, Store, ToolSchema,
};
use kimi_provider::{ProviderError, Router};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct VerificationCheck {
    pub name: String,
    pub passed: bool,
    pub detail: String,
    pub duration_ms: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct VerificationReport {
    pub passed: bool,
    pub long_run: bool,
    pub session_id: Option<String>,
    pub run_id: String,
    pub checks: Vec<VerificationCheck>,
    pub created_at: f64,
}

impl fmt::Display for VerificationReport {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        writeln!(
            f,
            "verification {} (long_run={})",
            if self.passed { "PASSED" } else { "FAILED" },
            self.long_run
        )?;
        for c in &self.checks {
            writeln!(
                f,
                "  [{}] {} ({} ms): {}",
                if c.passed { "PASS" } else { "FAIL" },
                c.name,
                c.duration_ms,
                c.detail
            )?;
        }
        Ok(())
    }
}

fn check(
    name: &str,
    passed: bool,
    detail: impl Into<String>,
    started: Instant,
) -> VerificationCheck {
    VerificationCheck {
        name: name.into(),
        passed,
        detail: detail.into(),
        duration_ms: started.elapsed().as_millis() as u64,
    }
}

/// Run preflight and, when applicable, long-run checks. This function never
/// calls a chat completion endpoint and never spends model tokens.
#[allow(clippy::too_many_arguments)]
pub fn run_verification(
    config: &Config,
    workspace: &Path,
    data_dir: &Path,
    store: &Store,
    router: &Router,
    tools: &[ToolSchema],
    session: Option<&Session>,
    max_turns: u32,
    only_route: Option<&str>,
    run_id: &str,
) -> VerificationReport {
    let mut checks: Vec<VerificationCheck> = Vec::new();
    let eligible_routes = config.selected_routes(only_route);
    let route_desc = if eligible_routes.is_empty() {
        format!(
            "no enabled routes{}",
            only_route
                .map(|r| format!(" matching '{r}'"))
                .unwrap_or_default()
        )
    } else {
        eligible_routes
            .iter()
            .map(|r| format!("{}:{}", r.name, r.model))
            .collect::<Vec<_>>()
            .join(", ")
    };

    // 1. Config.
    let started = Instant::now();
    let config_ok = config.validate().is_ok();
    checks.push(check(
        "configuration",
        config_ok,
        if config_ok {
            format!("valid; max_turns={max_turns}; routes: {route_desc}")
        } else {
            config.validate().unwrap_err().to_string()
        },
        started,
    ));

    // 2. Local database health.
    let started = Instant::now();
    let storage_detail = match store.quick_check() {
        Ok(()) => "SQLite quick_check: ok".to_string(),
        Err(e) => format!("SQLite quick_check failed: {e}"),
    };
    checks.push(check(
        "storage",
        storage_detail.starts_with("SQLite quick_check: ok"),
        storage_detail,
        started,
    ));

    // 3. Workspace exists and is writable.
    let started = Instant::now();
    let ws_detail = match probe_writable_dir(workspace) {
        Ok(()) => format!("{} exists and accepted a write probe", workspace.display()),
        Err(e) => format!("workspace {} is not writable: {e}", workspace.display()),
    };
    let ws_ok = ws_detail.contains("accepted a write probe");
    checks.push(check("workspace_writable", ws_ok, ws_detail, started));

    // 4. Harness data directory is writable.
    let started = Instant::now();
    let dir_detail =
        match std::fs::create_dir_all(data_dir).and_then(|_| probe_writable_dir(data_dir)) {
            Ok(()) => format!("{} accepted a write probe", data_dir.display()),
            Err(e) => format!("data dir {} is not writable: {e}", data_dir.display()),
        };
    let dir_ok = dir_detail.contains("accepted a write probe");
    checks.push(check("data_dir_writable", dir_ok, dir_detail, started));

    // 5. Pre-run message estimate (system + current live context + tool schemas).
    let mut base_messages = vec![ChatMessage::system(system_prompt())];
    let mut context_loaded = true;
    if let Some(session) = session {
        match store.load_context(&session.id, session.epoch) {
            Ok(items) => base_messages.extend(items.into_iter().map(|i| i.message)),
            Err(e) => {
                context_loaded = false;
                base_messages.push(ChatMessage::user(format!(
                    "<context_load_error>{e}</context_load_error>"
                )));
            }
        }
    } else {
        base_messages.push(ChatMessage::user(build_context_frame(
            &kimi_core::Capsule::new("preflight verification"),
            1,
            1,
            &[],
            &[],
        )));
    }
    let prompt_estimate = estimate_message_tokens(&base_messages, tools);
    let long_run = max_turns > config.verification.long_run_threshold
        || prompt_estimate > config.verification.initial_context_threshold;

    // 6. Eligible routes and context fit.
    let started = Instant::now();
    let mut fit_routes: Vec<&kimi_core::RouteConfig> = Vec::new();
    let mut fit_notes = Vec::new();
    for route in &eligible_routes {
        let budget = config.harness.max_context_tokens.min(route.context_window);
        let input_limit = budget.saturating_sub(config.harness.reserve_output_tokens);
        if context_loaded && prompt_estimate <= input_limit && input_limit > 0 {
            fit_routes.push(route);
            fit_notes.push(format!(
                "{} fits (estimate {prompt_estimate} <= input limit {input_limit})",
                route.name
            ));
        } else {
            fit_notes.push(format!(
                "{} cannot fit estimate {prompt_estimate} (input limit {input_limit})",
                route.name
            ));
        }
    }
    let routes_ok = !eligible_routes.is_empty();
    checks.push(check(
        "eligible_routes",
        routes_ok,
        if routes_ok {
            format!("{route_desc}")
        } else {
            route_desc.clone()
        },
        started,
    ));
    let started = Instant::now();
    let fit_context = !eligible_routes.is_empty()
        && match session {
            Some(session) => {
                session.capsule_revision <= 1
                    || store
                        .capsule_revisions(&session.id)
                        .map(|v| !v.is_empty())
                        .unwrap_or(false)
            }
            None => true,
        };
    let fit_ok = context_loaded && fit_context && !fit_routes.is_empty();
    checks.push(check(
        "context_fit",
        fit_ok,
        if fit_ok {
            fit_notes.join("; ")
        } else {
            format!(
                "no eligible route fits the prompt; {}",
                fit_notes.join("; ")
            )
        },
        started,
    ));

    // 7. Local quota and cooldown headroom.
    let started = Instant::now();
    let wanted_requests: u64 = if long_run {
        (max_turns.max(1) as u64).min(5)
    } else {
        1
    };
    let cap_needed: u32 = if long_run { max_turns.max(1) } else { 1 };
    let mut quota_ok_route = false;
    let mut quota_notes = Vec::new();
    let now = now_unix();
    let cooldowns = store.route_cooldowns().unwrap_or_default();
    for route in &fit_routes {
        let max_tokens = route
            .max_output_tokens
            .min(config.harness.max_output_tokens)
            .min(config.harness.reserve_output_tokens as u32)
            .max(1) as usize;
        let tokens_per_request = (prompt_estimate + max_tokens) as u64;
        let day_needed = tokens_per_request * if long_run { max_turns.max(1) as u64 } else { 1 };
        let cooldown = cooldowns
            .iter()
            .find(|c| c.route == route.name && c.cooldown_until > now);
        if let Some(c) = cooldown {
            quota_notes.push(format!(
                "{}: cooling down for {:.0}s",
                route.name,
                c.cooldown_until - now
            ));
            continue;
        }
        let minute_usage = match store.quota_usage(&route.name, now - 60.0) {
            Ok(u) => u,
            Err(e) => {
                quota_notes.push(format!("{}: quota ledger error: {e}", route.name));
                continue;
            }
        };
        let day_usage = store
            .quota_usage(&route.name, now - 86_400.0)
            .unwrap_or_default();
        let mut reason: Option<String> = None;
        if let Some(cap) = route.quota.max_requests_per_run {
            if cap < cap_needed {
                reason = Some(format!("per-run cap {cap} < required {cap_needed}"));
            }
        }
        if reason.is_none() {
            if let Some(rpm) = route.quota.requests_per_minute {
                if minute_usage.requests + wanted_requests > rpm as u64 {
                    reason = Some(format!(
                        "RPM headroom exhausted (used {} + wanted {} > local cap {rpm})",
                        minute_usage.requests, wanted_requests
                    ));
                }
            }
        }
        if reason.is_none() {
            if let Some(tpm) = route.quota.tokens_per_minute {
                let needed = tokens_per_request.saturating_mul(wanted_requests);
                if minute_usage.tokens + needed > tpm {
                    reason = Some(format!(
                        "TPM headroom exhausted (used {} + needed {} > local cap {tpm})",
                        minute_usage.tokens, needed
                    ));
                }
            }
        }
        if reason.is_none() {
            if let Some(tpd) = route.quota.tokens_per_day {
                if day_usage.tokens + day_needed > tpd {
                    reason = Some(format!(
                        "daily token headroom exhausted (used {} + needed {} > local cap {tpd})",
                        day_usage.tokens, day_needed
                    ));
                }
            }
        }
        match reason {
            Some(r) => quota_notes.push(format!("{}: {r}", route.name)),
            None => {
                quota_ok_route = true;
                quota_notes.push(format!(
                    "{}: headroom for {wanted_requests} request(s) at estimate {} tokens (local budgets; provider limits may differ)",
                    route.name, tokens_per_request
                ));
            }
        }
    }
    if fit_routes.is_empty() {
        quota_notes.push("no context-fitting route to evaluate".into());
    }
    checks.push(check(
        "local_quota_headroom",
        quota_ok_route,
        quota_notes.join("; "),
        started,
    ));

    if long_run {
        // 8. Optional credential probe via GET /models. No completion is sent.
        if config.verification.probe_provider {
            let started = Instant::now();
            let (probe_ok, detail) = match router.probe(only_route) {
                Ok(outcomes) => {
                    let ok = outcomes.iter().any(|o| o.ok);
                    let text = outcomes
                        .iter()
                        .map(|o| {
                            format!(
                                "{}: {} (status {}){}",
                                o.route,
                                if o.ok { "ok" } else { "failed" },
                                o.status
                                    .map(|s| s.to_string())
                                    .unwrap_or_else(|| "n/a".into()),
                                o.error
                                    .as_ref()
                                    .map(|e| format!(" — {e}"))
                                    .unwrap_or_default()
                            )
                        })
                        .collect::<Vec<_>>()
                        .join("; ");
                    (ok, text)
                }
                Err(ProviderError::NoRoutes(msg)) => (false, msg),
                Err(e) => (false, e.to_string()),
            };
            checks.push(check("provider_probe", probe_ok, detail, started));
        }

        // 9. User-configured verification commands.
        let started = Instant::now();
        if config.verification.commands.is_empty() {
            checks.push(check(
                "verification_commands",
                true,
                "no verification.commands configured; only local checks ran",
                started,
            ));
        } else {
            let timeout = Duration::from_secs(config.verification.command_timeout_secs.max(1));
            let mut details = Vec::new();
            let mut all_ok = true;
            for (i, command) in config.verification.commands.iter().enumerate() {
                let (ok, detail) = run_command_with_timeout(command, workspace, timeout);
                all_ok &= ok;
                details.push(format!(
                    "cmd[{i}] `{command}` {}: {}",
                    if ok { "passed" } else { "FAILED" },
                    detail
                ));
            }
            checks.push(check(
                "verification_commands",
                all_ok,
                details.join(" | "),
                started,
            ));
        }
    }

    let passed = checks.iter().all(|c| c.passed);
    VerificationReport {
        passed,
        long_run,
        session_id: session.map(|s| s.id.clone()),
        run_id: run_id.to_string(),
        checks,
        created_at: now,
    }
}

fn probe_writable_dir(dir: &Path) -> std::io::Result<()> {
    if !dir.is_dir() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::NotFound,
            "directory does not exist",
        ));
    }
    let file = dir.join(format!(".kimi-write-probe-{}", new_id("p")));
    let mut f = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&file)?;
    use std::io::Write;
    let result = f.write_all(b"kimi harness write probe\n");
    drop(f);
    let _ = std::fs::remove_file(&file);
    result
}

fn tail_chars(s: &str, max: usize) -> String {
    let chars: Vec<char> = s.chars().collect();
    if chars.len() <= max {
        return s.to_string();
    }
    chars[chars.len() - max..].iter().collect()
}

fn run_command_with_timeout(command: &str, workspace: &Path, timeout: Duration) -> (bool, String) {
    use wait_timeout::ChildExt;
    let mut cmd = if cfg!(windows) {
        let mut c = Command::new("cmd");
        c.arg("/C").arg(command);
        c
    } else {
        let mut c = Command::new("sh");
        c.arg("-c").arg(command);
        c
    };
    cmd.current_dir(workspace)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => return (false, format!("failed to spawn: {e}")),
    };
    let stdout = child.stdout.take();
    let stderr = child.stderr.take();
    let out_handle = std::thread::spawn(move || {
        let mut buf = Vec::new();
        if let Some(mut r) = stdout {
            let _ = r.read_to_end(&mut buf);
        }
        buf
    });
    let err_handle = std::thread::spawn(move || {
        let mut buf = Vec::new();
        if let Some(mut r) = stderr {
            let _ = r.read_to_end(&mut buf);
        }
        buf
    });
    let status = match child.wait_timeout(timeout) {
        Ok(Some(status)) => Some(status),
        Ok(None) => {
            let _ = child.kill();
            let _ = child.wait();
            None
        }
        Err(e) => {
            let _ = child.kill();
            let _ = child.wait();
            let _ = out_handle.join();
            let _ = err_handle.join();
            return (false, format!("wait failed: {e}"));
        }
    };
    let out = out_handle.join().unwrap_or_default();
    let err = err_handle.join().unwrap_or_default();
    let stdout_text = String::from_utf8_lossy(&out);
    let stderr_text = String::from_utf8_lossy(&err);
    let combined = format!(
        "stdout tail: {} | stderr tail: {}",
        tail_chars(stdout_text.trim(), 320),
        tail_chars(stderr_text.trim(), 320)
    );
    match status {
        Some(s) if s.success() => (true, combined),
        Some(s) => (
            false,
            format!(
                "exit {}; {combined}",
                s.code()
                    .map(|c| c.to_string())
                    .unwrap_or_else(|| "signal".into())
            ),
        ),
        None => (
            false,
            format!("timed out after {}s; {combined}", timeout.as_secs()),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use kimi_core::{QuotaConfig, RouteConfig, Store};

    fn test_config(dir: &Path, max_turns: u32) -> Config {
        Config {
            harness: kimi_core::HarnessConfig {
                workspace: dir.to_string_lossy().into(),
                data_dir: dir.join(".kimi").to_string_lossy().into(),
                max_turns,
                ..Default::default()
            },
            verification: kimi_core::VerificationConfig {
                long_run_threshold: 4,
                commands: vec![],
                probe_provider: false,
                command_timeout_secs: 20,
                initial_context_threshold: 100_000,
            },
            routes: vec![RouteConfig {
                name: "local".into(),
                base_url: "http://127.0.0.1:1/v1".into(),
                model: "m".into(),
                api_key: Some("test".into()),
                api_key_env: None,
                enabled: true,
                priority: 1,
                context_window: 32_000,
                max_output_tokens: 1024,
                headers: Default::default(),
                quota: QuotaConfig {
                    requests_per_minute: Some(20),
                    tokens_per_minute: Some(1_000_000),
                    tokens_per_day: Some(10_000_000),
                    max_requests_per_run: None,
                },
                extra_body: Default::default(),
            }],
            mcp_servers: Default::default(),
        }
    }

    #[test]
    fn short_and_long_verification_paths() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        let cfg = test_config(dir, 2);
        let store = Store::open(&dir.join(".kimi/kimi.db")).unwrap();
        let router = Router::new(&cfg, store.clone()).unwrap();
        let tools = vec![ToolSchema::new(
            "ping",
            "ping",
            serde_json::json!({"type":"object","properties":{}}),
        )];
        let short = run_verification(
            &cfg,
            dir,
            &dir.join(".kimi"),
            &store,
            &router,
            &tools,
            None,
            2,
            None,
            "r1",
        );
        assert!(short.passed, "{}", short);
        assert!(!short.long_run);
        let long = run_verification(
            &cfg,
            dir,
            &dir.join(".kimi"),
            &store,
            &router,
            &tools,
            None,
            5,
            None,
            "r2",
        );
        assert!(long.passed, "{}", long);
        assert!(long.long_run);
    }

    #[test]
    fn failing_verification_command_blocks_long_run() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        let mut cfg = test_config(dir, 5);
        cfg.verification.commands = vec!["exit 7".into()];
        let store = Store::open(&dir.join(".kimi/kimi.db")).unwrap();
        let router = Router::new(&cfg, store.clone()).unwrap();
        let report = run_verification(
            &cfg,
            dir,
            &dir.join(".kimi"),
            &store,
            &router,
            &[],
            None,
            5,
            None,
            "r",
        );
        assert!(!report.passed);
        assert!(
            !report.long_run
                || report
                    .checks
                    .iter()
                    .any(|c| c.name == "verification_commands" && !c.passed)
        );
    }

    #[test]
    fn exhausted_quota_fails_preflight() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        let cfg = test_config(dir, 2);
        let store = Store::open(&dir.join(".kimi/kimi.db")).unwrap();
        store.add_quota_usage("local", 20, 0, now_unix()).unwrap();
        let router = Router::new(&cfg, store.clone()).unwrap();
        let report = run_verification(
            &cfg,
            dir,
            &dir.join(".kimi"),
            &store,
            &router,
            &[],
            None,
            2,
            None,
            "r",
        );
        assert!(!report.passed);
        assert!(report
            .checks
            .iter()
            .any(|c| c.name == "local_quota_headroom" && !c.passed));
    }
}
