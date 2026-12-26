//! Quota-aware routing, HTTP execution and wire parsing.

use std::collections::{BTreeMap, HashMap};
use std::io::{BufRead, BufReader, Read};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use kimi_core::model::now_unix;
use kimi_core::prompt::{estimate_message_tokens, estimate_tokens};
use kimi_core::{
    ChatRequest, ChatResponse, Config, FunctionCall, RouteConfig, Store, ToolCall, Usage,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use ureq::Agent;

use crate::retry::parse_retry_after;
use crate::usage::normalize_usage;
use crate::{Attempt, Completion, ProviderError, ProviderEvent};

/// Upper bound on a successful non-streaming response body.
const MAX_SUCCESS_BODY: usize = 64 * 1024 * 1024;
/// Upper bound on an error body kept for classification/diagnostics.
const MAX_ERROR_BODY: usize = 256 * 1024;
/// Upper bound on stored/emitted error text.
const MAX_ERROR_TEXT_CHARS: usize = 500;

/// Result of a credential check against `GET {base_url}/models`.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct ProbeOutcome {
    pub route: String,
    /// True only for a 2xx response.
    pub ok: bool,
    /// HTTP status when a response was received at all.
    pub status: Option<u16>,
    /// Sanitised failure detail (never contains the API key).
    pub error: Option<String>,
}

/// Quota-aware, priority-ordered OpenAI-compatible router.
///
/// All budgets are *local* guards from `RouteConfig::quota`; they are not
/// claims about provider-side limits. `Router` never sleeps between attempts:
/// a failed route gets a persisted cooldown and the next eligible route is
/// tried immediately.
pub struct Router {
    config: Config,
    store: Store,
    /// Per-run dispatched request counts keyed by `run_id + route`.
    run_counts: Mutex<HashMap<String, u32>>,
    /// Consecutive failure counts per route (drives exponential backoff).
    failures: Mutex<HashMap<String, u32>>,
}

impl Router {
    /// Validate the configuration and build a router sharing `store`.
    pub fn new(config: &Config, store: Store) -> Result<Self, ProviderError> {
        config
            .validate()
            .map_err(|e| ProviderError::Config(e.to_string()))?;
        Ok(Self {
            config: config.clone(),
            store,
            run_counts: Mutex::new(HashMap::new()),
            failures: Mutex::new(HashMap::new()),
        })
    }

    /// Reset per-run request counters and prune quota-ledger rows that can no
    /// longer fall inside the 24-hour window. Call once at the start of a run.
    pub fn begin_run(&self) {
        self.lock_run_counts().clear();
        let _ = self.store.prune_quota_ledger(now_unix() - 86_400.0);
    }

    /// Names of the enabled routes in priority order.
    pub fn route_names(&self) -> Vec<String> {
        self.config
            .selected_routes(None)
            .into_iter()
            .map(|r| r.name)
            .collect()
    }

    /// Reset request-count state for a new run.
    fn lock_run_counts(&self) -> std::sync::MutexGuard<'_, HashMap<String, u32>> {
        self.run_counts.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn lock_failures(&self) -> std::sync::MutexGuard<'_, HashMap<String, u32>> {
        self.failures.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn run_key(run_id: &str, route: &str) -> String {
        format!("{run_id}\u{1f}{route}")
    }

    fn run_count(&self, run_id: &str, route: &str) -> u32 {
        self.lock_run_counts()
            .get(&Self::run_key(run_id, route))
            .copied()
            .unwrap_or(0)
    }

    fn note_dispatch(&self, run_id: &str, route: &str) {
        let mut counts = self.lock_run_counts();
        let entry = counts.entry(Self::run_key(run_id, route)).or_insert(0);
        *entry = entry.saturating_add(1);
    }

    fn note_failure(&self, route: &str) -> u32 {
        let mut failures = self.lock_failures();
        let entry = failures.entry(route.to_string()).or_insert(0);
        *entry = entry.saturating_add(1);
        *entry
    }

    fn note_success(&self, route: &str) {
        self.lock_failures().remove(route);
    }

    /// Record one dispatched attempt in the local quota ledger. Exactly one row
    /// with `requests = 1` is inserted per dispatched attempt.
    fn record_ledger(&self, route: &str, tokens: u64) -> Result<(), ProviderError> {
        self.store
            .add_quota_usage(route, 1, tokens, now_unix())
            .map_err(|e| {
                ProviderError::Config(format!(
                    "failed to record local quota usage for route {route}: {e}"
                ))
            })
    }

    /// GET `{base_url}/models` for each enabled route selected by `only`.
    ///
    /// The probe is a credential check: it never calls completions, never
    /// records ledger usage and never touches cooldowns. Routes in cooldown or
    /// over local budgets are still probed because the probe does not consume
    /// provider quota. Returns `Err(NoRoutes)` when no enabled route matches.
    pub fn probe(&self, only: Option<&str>) -> Result<Vec<ProbeOutcome>, ProviderError> {
        let routes = self.config.selected_routes(only);
        if routes.is_empty() {
            return Err(self.no_selected_routes(only));
        }
        let agent = ureq::AgentBuilder::new()
            .timeout_connect(Duration::from_secs(5))
            .timeout(Duration::from_secs(15))
            .build();
        let mut outcomes = Vec::with_capacity(routes.len());
        for route in &routes {
            let url = route.endpoint("models");
            let request =
                apply_route_headers(agent.get(&url).set("Accept", "application/json"), route);
            let outcome = match request.call() {
                Ok(response) => {
                    let status = response.status();
                    if (200..300).contains(&status) {
                        ProbeOutcome {
                            route: route.name.clone(),
                            ok: true,
                            status: Some(status),
                            error: None,
                        }
                    } else {
                        let status_text = response.status_text().to_string();
                        let body = read_response_error(response, MAX_ERROR_BODY);
                        let info = extract_error_info(&body);
                        let error = sanitize_error(
                            &describe_http_error(status, &status_text, &info),
                            route,
                        );
                        ProbeOutcome {
                            route: route.name.clone(),
                            ok: false,
                            status: Some(status),
                            error: Some(error),
                        }
                    }
                }
                Err(ureq::Error::Status(code, response)) => {
                    let status_text = response.status_text().to_string();
                    let body = read_response_error(response, MAX_ERROR_BODY);
                    let info = extract_error_info(&body);
                    let error =
                        sanitize_error(&describe_http_error(code, &status_text, &info), route);
                    ProbeOutcome {
                        route: route.name.clone(),
                        ok: false,
                        status: Some(code),
                        error: Some(error),
                    }
                }
                Err(ureq::Error::Transport(transport)) => ProbeOutcome {
                    route: route.name.clone(),
                    ok: false,
                    status: None,
                    error: Some(sanitize_error(
                        &format!("transport error: {transport}"),
                        route,
                    )),
                },
            };
            outcomes.push(outcome);
        }
        Ok(outcomes)
    }

    /// Run one chat completion, trying each eligible route once in priority
    /// order. Never sleeps; failures persist a cooldown and fail over at once.
    pub fn complete(
        &self,
        request: &ChatRequest,
        only: Option<&str>,
        stream: bool,
        run_id: &str,
        on_event: &mut dyn FnMut(ProviderEvent),
    ) -> Result<Completion, ProviderError> {
        let routes = self.config.selected_routes(only);
        if routes.is_empty() {
            return Err(self.no_selected_routes(only));
        }

        let prompt_estimate = estimate_message_tokens(&request.messages, &request.tools);
        let context_chars = context_char_count(request);

        // Base OpenAI-compatible body from the caller's request. `extra_body`
        // is flattened at the top level per route below.
        let mut base: Map<String, Value> = match serde_json::to_value(request) {
            Ok(Value::Object(map)) => map,
            Ok(_) => {
                return Err(ProviderError::Config(
                    "chat request did not serialise to an object".into(),
                ))
            }
            Err(e) => {
                return Err(ProviderError::Config(format!(
                    "cannot serialise chat request: {e}"
                )))
            }
        };
        base.remove("extra_body");

        let cooldowns: HashMap<String, kimi_core::store::RouteCooldown> =
            match self.store.route_cooldowns() {
                Ok(rows) => rows.into_iter().map(|c| (c.route.clone(), c)).collect(),
                Err(e) => {
                    return Err(ProviderError::Config(format!(
                        "cannot read route cooldowns: {e}"
                    )))
                }
            };

        let timeout_secs = self
            .config
            .harness
            .tool_timeout_secs
            .saturating_mul(3)
            .clamp(60, 600);
        let agent = ureq::AgentBuilder::new()
            .timeout(Duration::from_secs(timeout_secs))
            .build();

        let mut attempts: Vec<Attempt> = Vec::new();
        let mut skipped: Vec<String> = Vec::new();

        for route in routes {
            let now = now_unix();
            let harness = &self.config.harness;

            // ------------------------------------------------ eligibility
            if let Some(cd) = cooldowns.get(&route.name) {
                if cd.cooldown_until > now {
                    let mut reason = format!(
                        "{}: in cooldown for {:.1}s more (until unix {:.3})",
                        route.name,
                        cd.cooldown_until - now,
                        cd.cooldown_until
                    );
                    if let Some(last) = cd.last_error.as_deref().filter(|s| !s.trim().is_empty()) {
                        reason.push_str(&format!("; last error: {}", truncate_plain(last, 200)));
                    }
                    skipped.push(reason);
                    continue;
                }
            }

            // Desired output reservation: min(route cap, harness reserve,
            // harness hard cap), capped by a positive caller max_tokens.
            let default_cap = (route.max_output_tokens as u64)
                .min(harness.max_output_tokens as u64)
                .min(harness.reserve_output_tokens as u64);
            let caller_cap = request.max_tokens.filter(|v| *v > 0).map(|v| v as u64);
            let desired = default_cap.min(caller_cap.unwrap_or(u64::MAX)).max(1);
            let effective_ctx = route.context_window.min(harness.max_context_tokens);
            let required = (prompt_estimate as u64).saturating_add(desired);
            if required > effective_ctx as u64 {
                skipped.push(format!(
                    "{}: context fit failed: estimated prompt {} + requested max_tokens {} = {} > effective context limit {} (route.context_window={}, harness.max_context_tokens={})",
                    route.name,
                    prompt_estimate,
                    desired,
                    required,
                    effective_ctx,
                    route.context_window,
                    harness.max_context_tokens
                ));
                continue;
            }
            let headroom = (effective_ctx as u64).saturating_sub(prompt_estimate as u64);
            let max_tokens = desired
                .min(route.max_output_tokens as u64)
                .min(harness.max_output_tokens as u64)
                .min(headroom)
                .max(1)
                .min(u32::MAX as u64) as u32;

            if let Some(limit) = route.quota.requests_per_minute {
                let usage = match self.store.quota_usage(&route.name, now - 60.0) {
                    Ok(u) => u,
                    Err(e) => {
                        return Err(ProviderError::Config(format!(
                            "cannot read local quota ledger: {e}"
                        )))
                    }
                };
                if usage.requests >= limit as u64 {
                    skipped.push(format!(
                        "{}: local RPM budget exhausted ({}/{} requests recorded in the last 60s; configured local budget, not a provider-reported limit)",
                        route.name, usage.requests, limit
                    ));
                    continue;
                }
            }

            if let Some(limit) = route.quota.max_requests_per_run {
                let used = self.run_count(run_id, &route.name);
                if used >= limit {
                    skipped.push(format!(
                        "{}: per-run request cap reached ({}/{} requests already dispatched in this run)",
                        route.name, used, limit
                    ));
                    continue;
                }
            }

            if let Some(limit) = route.quota.tokens_per_minute {
                let usage = match self.store.quota_usage(&route.name, now - 60.0) {
                    Ok(u) => u,
                    Err(e) => {
                        return Err(ProviderError::Config(format!(
                            "cannot read local quota ledger: {e}"
                        )))
                    }
                };
                let projected = usage
                    .tokens
                    .saturating_add(prompt_estimate as u64)
                    .saturating_add(max_tokens as u64);
                if projected > limit {
                    skipped.push(format!(
                        "{}: local TPM budget would be exceeded ({} recent tokens + {} estimated input + {} reserved output = {} > {} tokens/min)",
                        route.name, usage.tokens, prompt_estimate, max_tokens, projected, limit
                    ));
                    continue;
                }
            }

            if let Some(limit) = route.quota.tokens_per_day {
                let usage = match self.store.quota_usage(&route.name, now - 86_400.0) {
                    Ok(u) => u,
                    Err(e) => {
                        return Err(ProviderError::Config(format!(
                            "cannot read local quota ledger: {e}"
                        )))
                    }
                };
                let projected = usage
                    .tokens
                    .saturating_add(prompt_estimate as u64)
                    .saturating_add(max_tokens as u64);
                if projected > limit {
                    skipped.push(format!(
                        "{}: local daily token budget would be exceeded ({} tokens in the last 24h + {} estimated input + {} reserved output = {} > {} tokens/day)",
                        route.name, usage.tokens, prompt_estimate, max_tokens, projected, limit
                    ));
                    continue;
                }
            }

            // ---------------------------------------------------- dispatch
            let body = build_request_body(&base, request, &route, stream, max_tokens);
            self.note_dispatch(run_id, &route.name);
            on_event(ProviderEvent {
                kind: "route.selected".to_string(),
                route: route.name.clone(),
                data: json!({
                    "model": route.model,
                    "priority": route.priority,
                    "stream": stream,
                    "max_tokens": max_tokens,
                }),
            });

            let started = Instant::now();
            let outcome = perform_attempt(&agent, &route, &body, stream, on_event);
            let duration_ms = started.elapsed().as_millis().min(u64::MAX as u128) as u64;

            match outcome {
                Ok(response) => {
                    let tokens = success_tokens(&response, prompt_estimate);
                    self.record_ledger(&route.name, tokens)?;
                    self.note_success(&route.name);
                    attempts.push(Attempt {
                        route: route.name.clone(),
                        model: route.model.clone(),
                        outcome: "success".to_string(),
                        http_status: Some(200),
                        error_type: None,
                        error: None,
                        duration_ms,
                    });
                    return Ok(Completion {
                        response,
                        route,
                        attempts,
                        prompt_estimate,
                        context_chars,
                    });
                }
                Err(failure) => {
                    let error = sanitize_error(&failure.error, &route);
                    self.record_ledger(&route.name, failure.tokens)?;
                    let consecutive = self.note_failure(&route.name);
                    if let Some(until) = compute_cooldown(&failure, consecutive, now_unix()) {
                        if let Err(e) =
                            self.store
                                .set_route_cooldown(&route.name, until, Some(&error))
                        {
                            return Err(ProviderError::Config(format!(
                                "failed to persist cooldown for route {}: {e}",
                                route.name
                            )));
                        }
                    }
                    let attempt = Attempt {
                        route: route.name.clone(),
                        model: route.model.clone(),
                        outcome: failure.outcome.to_string(),
                        http_status: failure.http_status,
                        error_type: Some(failure.error_type.clone()),
                        error: Some(error.clone()),
                        duration_ms,
                    };
                    attempts.push(attempt.clone());
                    on_event(ProviderEvent {
                        kind: "route.failed".to_string(),
                        route: route.name.clone(),
                        data: json!({
                            "model": route.model,
                            "outcome": attempt.outcome,
                            "http_status": attempt.http_status,
                            "error_type": attempt.error_type,
                            "error": attempt.error,
                            "duration_ms": attempt.duration_ms,
                        }),
                    });

                    if failure.context_length {
                        return Err(ProviderError::ContextLengthExceeded {
                            message: format!(
                                "route {} rejected the request as exceeding the model context length: {}",
                                route.name, error
                            ),
                            attempts,
                        });
                    }
                    if failure.partial_output {
                        return Err(ProviderError::StreamInterrupted {
                            message: format!(
                                "stream from route {} was interrupted after partial output; not retrying to avoid duplicated output: {}",
                                route.name, error
                            ),
                            attempts,
                        });
                    }
                    // Otherwise fail over immediately to the next eligible route.
                }
            }
        }

        if attempts.is_empty() {
            let detail = if skipped.is_empty() {
                "no route was eligible".to_string()
            } else {
                skipped.join("; ")
            };
            Err(ProviderError::NoRoutes(format!(
                "no eligible route for this request: {detail}"
            )))
        } else {
            let mut message = format!(
                "all {} attempted route(s) failed: {}",
                attempts.len(),
                attempts
                    .iter()
                    .map(|a| format!(
                        "{}: {}",
                        a.route,
                        a.error.clone().unwrap_or_else(|| a.outcome.clone())
                    ))
                    .collect::<Vec<_>>()
                    .join("; ")
            );
            if !skipped.is_empty() {
                message.push_str("; skipped: ");
                message.push_str(&skipped.join("; "));
            }
            let last = attempts.last().expect("attempts is non-empty");
            Err(ProviderError::AllFailed {
                message,
                attempts: attempts.clone(),
                http_status: last.http_status,
                error_type: last.error_type.clone(),
            })
        }
    }

    /// Explanatory error when `selected_routes(only)` is empty.
    fn no_selected_routes(&self, only: Option<&str>) -> ProviderError {
        let enabled: Vec<String> = self
            .config
            .selected_routes(None)
            .into_iter()
            .map(|r| r.name)
            .collect();
        let enabled_list = if enabled.is_empty() {
            "(none)".to_string()
        } else {
            enabled.join(", ")
        };
        let message = match only {
            Some(name) => {
                if self.config.routes.iter().any(|r| r.name == name) {
                    format!("route '{name}' is disabled (enabled routes: {enabled_list})")
                } else {
                    format!("route '{name}' is not configured (enabled routes: {enabled_list})")
                }
            }
            None => {
                if self.config.routes.is_empty() {
                    "no routes are configured".to_string()
                } else {
                    format!(
                        "no routes are enabled (configured: {})",
                        self.config
                            .routes
                            .iter()
                            .map(|r| r.name.clone())
                            .collect::<Vec<_>>()
                            .join(", ")
                    )
                }
            }
        };
        ProviderError::NoRoutes(message)
    }
}

// ---------------------------------------------------------------------------
// Request construction / headers
// ---------------------------------------------------------------------------

fn apply_route_headers(mut request: ureq::Request, route: &RouteConfig) -> ureq::Request {
    // Resolved custom headers first; the configured API key (when present)
    // supplies the Bearer Authorization header.
    for (name, value) in route.resolved_headers() {
        request = request.set(&name, &value);
    }
    if let Some(key) = route.api_key() {
        request = request.set("Authorization", &format!("Bearer {key}"));
    }
    request
}

fn build_request_body(
    base: &Map<String, Value>,
    request: &ChatRequest,
    route: &RouteConfig,
    stream: bool,
    max_tokens: u32,
) -> Value {
    let mut body = base.clone();
    // Server-specific top-level fields: route extras, then request extras.
    for (key, value) in &route.extra_body {
        body.insert(key.clone(), value.clone());
    }
    for (key, value) in &request.extra_body {
        body.insert(key.clone(), value.clone());
    }
    // Mandatory fields always win over extra_body.
    body.insert("model".to_string(), Value::String(route.model.clone()));
    body.insert("stream".to_string(), Value::Bool(stream));
    body.insert("max_tokens".to_string(), Value::from(max_tokens));
    if stream {
        body.insert(
            "stream_options".to_string(),
            json!({ "include_usage": true }),
        );
    } else {
        // stream_options is only valid alongside stream=true.
        body.remove("stream_options");
    }
    Value::Object(body)
}

fn context_char_count(request: &ChatRequest) -> usize {
    let mut total = 0usize;
    for message in &request.messages {
        if let Ok(raw) = serde_json::to_string(message) {
            total = total.saturating_add(raw.chars().count());
        }
    }
    for tool in &request.tools {
        if let Ok(raw) = serde_json::to_string(tool) {
            total = total.saturating_add(raw.chars().count());
        }
    }
    total
}

// ---------------------------------------------------------------------------
// Attempt failure model
// ---------------------------------------------------------------------------

#[derive(Debug)]
struct AttemptFailure {
    outcome: &'static str,
    http_status: Option<u16>,
    error_type: String,
    error: String,
    context_length: bool,
    /// True when a stream had already produced output before failing. Such a
    /// failure is surfaced as `StreamInterrupted` and never retried elsewhere.
    partial_output: bool,
    /// Absolute Unix timestamp parsed from `Retry-After` (429 only).
    retry_after: Option<f64>,
    /// Tokens to charge to the local ledger (reported usage if any, else 0).
    tokens: u64,
}

impl AttemptFailure {
    fn transport(message: String) -> Self {
        Self {
            outcome: "transport_error",
            http_status: None,
            error_type: "transport".to_string(),
            error: message,
            context_length: false,
            partial_output: false,
            retry_after: None,
            tokens: 0,
        }
    }

    /// Transport-layer failure after a 200 status was received (body read or
    /// stream read error).
    fn transport_after_headers(message: String) -> Self {
        let mut failure = Self::transport(message);
        failure.http_status = Some(200);
        failure
    }

    fn protocol(http_status: Option<u16>, message: String) -> Self {
        Self {
            outcome: "protocol_error",
            http_status,
            error_type: "protocol_error".to_string(),
            error: message,
            context_length: false,
            partial_output: false,
            retry_after: None,
            tokens: 0,
        }
    }

    fn stream_interrupted(message: String, tokens: u64) -> Self {
        Self {
            outcome: "stream_interrupted",
            http_status: Some(200),
            error_type: "stream_interrupted".to_string(),
            error: message,
            context_length: false,
            partial_output: true,
            retry_after: None,
            tokens,
        }
    }
}

/// Persisted cooldown policy. Returns an absolute `cooldown_until` timestamp.
fn compute_cooldown(failure: &AttemptFailure, consecutive: u32, now: f64) -> Option<f64> {
    if failure.context_length {
        return None;
    }
    // Delays grow with consecutive failures of the same route and are capped
    // so a route is never locked out for long because of transient errors.
    let server_delay = (5.0 * 2f64.powi((consecutive.saturating_sub(1).min(3)) as i32)).min(30.0);
    match failure.http_status {
        Some(429) => {
            if let Some(until) = failure.retry_after {
                // Honour Retry-After; if the date is already in the past still
                // avoid a tight retry loop with a 1s minimum.
                return Some(if until > now { until } else { now + 1.0 });
            }
            let delay = if failure.error_type == "quota_exhausted" {
                // Quota exhaustion is unlikely to clear in a second: start at
                // 60s and double up to 15 minutes.
                (60.0 * 2f64.powi(consecutive.saturating_sub(1).min(4) as i32)).min(900.0)
            } else {
                // Transient rate limit: 1s, 2s, 4s, ... capped at 60s.
                (2f64.powi(consecutive.saturating_sub(1).min(5) as i32)).min(60.0)
            };
            Some(now + delay)
        }
        Some(402) => {
            let delay = (60.0 * 2f64.powi(consecutive.saturating_sub(1).min(4) as i32)).min(900.0);
            Some(now + delay)
        }
        Some(408) | Some(500..=599) => Some(now + server_delay),
        Some(401 | 403) => Some(now + 30.0),
        // A 2xx whose body was unusable or whose stream broke: short cooldown.
        Some(200..=299) => Some(now + server_delay),
        // Transport errors have no status; protocol/stream failures here
        // already had 200. Everything else (plain 400/404/...) is request-level
        // and does not mark the route unhealthy.
        None => Some(now + server_delay),
        Some(_) => None,
    }
}

// ---------------------------------------------------------------------------
// HTTP execution
// ---------------------------------------------------------------------------

fn perform_attempt(
    agent: &Agent,
    route: &RouteConfig,
    body: &Value,
    stream: bool,
    on_event: &mut dyn FnMut(ProviderEvent),
) -> Result<ChatResponse, AttemptFailure> {
    let url = route.endpoint("chat/completions");
    let request = apply_route_headers(agent.post(&url).set("Accept", "application/json"), route);
    let now = now_unix();

    let response = match request.send_json(body) {
        Ok(response) => response,
        Err(ureq::Error::Status(code, response)) => {
            let retry_header = if code == 429 {
                response.header("Retry-After").map(|s| s.to_string())
            } else {
                None
            };
            let status_text = response.status_text().to_string();
            let text = read_response_error(response, MAX_ERROR_BODY);
            return Err(classify_http_failure(
                code,
                &status_text,
                &text,
                retry_header.as_deref(),
                now,
            ));
        }
        Err(ureq::Error::Transport(transport)) => {
            return Err(AttemptFailure::transport(format!(
                "transport error: {transport}"
            )));
        }
    };

    let status = response.status();
    if !(200..300).contains(&status) {
        // Rare: ureq only returns Err(Status) for >= 400, but be defensive.
        let retry_header = if status == 429 {
            response.header("Retry-After").map(|s| s.to_string())
        } else {
            None
        };
        let status_text = response.status_text().to_string();
        let text = read_response_error(response, MAX_ERROR_BODY);
        return Err(classify_http_failure(
            status,
            &status_text,
            &text,
            retry_header.as_deref(),
            now,
        ));
    }

    if stream {
        read_stream_response(route, response, on_event)
    } else {
        let mut reader = response.into_reader();
        match read_body_limited(&mut *reader, MAX_SUCCESS_BODY) {
            Ok((bytes, false)) => {
                let text = String::from_utf8_lossy(&bytes).into_owned();
                parse_non_stream_body(route, &text)
            }
            Ok((_bytes, true)) => Err(AttemptFailure::protocol(
                Some(200),
                format!("response body exceeded the {} byte limit", MAX_SUCCESS_BODY),
            )),
            Err(e) => Err(AttemptFailure::transport_after_headers(format!(
                "error reading response body: {e}"
            ))),
        }
    }
}

fn read_body_limited(reader: &mut dyn Read, limit: usize) -> std::io::Result<(Vec<u8>, bool)> {
    let mut out: Vec<u8> = Vec::new();
    let mut chunk = [0u8; 16 * 1024];
    loop {
        let n = reader.read(&mut chunk)?;
        if n == 0 {
            return Ok((out, false));
        }
        if out.len().saturating_add(n) > limit {
            let take = limit.saturating_sub(out.len());
            out.extend_from_slice(&chunk[..take.min(n)]);
            return Ok((out, true));
        }
        out.extend_from_slice(&chunk[..n]);
    }
}

/// Best-effort error-body read; returns whatever was readable (lossy UTF-8).
fn read_response_error(response: ureq::Response, limit: usize) -> String {
    let mut reader = response.into_reader();
    match read_body_limited(&mut *reader, limit) {
        Ok((bytes, _)) => String::from_utf8_lossy(&bytes).into_owned(),
        Err(_) => String::new(),
    }
}

// ---------------------------------------------------------------------------
// Error body inspection and classification
// ---------------------------------------------------------------------------

#[derive(Default, Debug)]
struct ErrorInfo {
    type_: Option<String>,
    code: Option<String>,
    message: Option<String>,
}

fn value_as_label(value: &Value) -> Option<String> {
    match value {
        Value::String(s) => {
            let trimmed = s.trim();
            if trimmed.is_empty() {
                None
            } else {
                Some(trimmed.chars().take(120).collect())
            }
        }
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    }
}

fn error_info_from_object(object: &Map<String, Value>) -> ErrorInfo {
    let mut info = ErrorInfo::default();
    info.type_ = object
        .get("type")
        .and_then(value_as_label)
        .or_else(|| object.get("error_type").and_then(value_as_label));
    info.code = object.get("code").and_then(value_as_label);
    info.message = object.get("message").and_then(|m| {
        if let Some(s) = m.as_str() {
            Some(s.to_string())
        } else {
            value_as_label(m)
        }
    });
    info
}

/// Extract `type`, `code` and `message` from the common provider error shapes:
/// `{"error": {"message", "type", "code"}}`, `{"error": "text"}`,
/// `{"error": [{"message": ...}]}`, or root-level fields. Non-JSON bodies yield
/// an empty `ErrorInfo` (the raw body is still used for detection and display).
fn extract_error_info(body: &str) -> ErrorInfo {
    let Ok(value) = serde_json::from_str::<Value>(body) else {
        return ErrorInfo::default();
    };
    let Some(root) = value.as_object() else {
        return ErrorInfo::default();
    };
    let mut info = match root.get("error") {
        Some(Value::Object(error)) => error_info_from_object(error),
        Some(Value::String(s)) => ErrorInfo {
            message: Some(s.clone()),
            ..Default::default()
        },
        Some(Value::Array(items)) => items
            .iter()
            .find_map(|item| {
                if let Some(obj) = item.as_object() {
                    let info = error_info_from_object(obj);
                    if info.type_.is_some() || info.code.is_some() || info.message.is_some() {
                        Some(info)
                    } else {
                        None
                    }
                } else {
                    item.as_str().map(|s| ErrorInfo {
                        message: Some(s.to_string()),
                        ..Default::default()
                    })
                }
            })
            .unwrap_or_default(),
        Some(Value::Null) | None => error_info_from_object(root),
        Some(other) => ErrorInfo {
            message: value_as_label(other),
            ..Default::default()
        },
    };
    if info.message.is_none() {
        if let Some(detail) = root.get("detail").and_then(|d| d.as_str()) {
            if !detail.trim().is_empty() {
                info.message = Some(detail.to_string());
            }
        }
    }
    info
}

impl ErrorInfo {
    fn labels(&self) -> Vec<String> {
        let mut labels: Vec<String> = Vec::new();
        if let Some(t) = &self.type_ {
            labels.push(t.clone());
        }
        if let Some(c) = &self.code {
            if !labels.iter().any(|l| l == c) {
                labels.push(c.clone());
            }
        }
        labels
    }

    fn detail(&self) -> Option<String> {
        let message = self.message.as_deref()?;
        let collapsed = collapse_ws(message);
        if collapsed.is_empty() {
            None
        } else {
            Some(truncate_plain(&collapsed, MAX_ERROR_TEXT_CHARS))
        }
    }
}

fn describe_http_error(status: u16, status_text: &str, info: &ErrorInfo) -> String {
    let mut out = format!("HTTP {status}");
    let labels = info.labels();
    if !labels.is_empty() {
        out.push_str(&format!(" [{}]", labels.join("/")));
    }
    if let Some(detail) = info.detail() {
        out.push_str(": ");
        out.push_str(&detail);
    } else {
        let text = collapse_ws(status_text);
        if !text.is_empty() {
            out.push_str(": ");
            out.push_str(&truncate_plain(&text, 200));
        }
    }
    out
}

fn describe_provider_error(info: &ErrorInfo, raw: &str) -> String {
    let mut out = String::from("provider error");
    let labels = info.labels();
    if !labels.is_empty() {
        out.push_str(&format!(" [{}]", labels.join("/")));
    }
    if let Some(detail) = info.detail() {
        out.push_str(": ");
        out.push_str(&detail);
    } else {
        let snip = snippet(raw, 200);
        if !snip.is_empty() {
            out.push_str(": ");
            out.push_str(&snip);
        }
    }
    out
}

fn lower_for_detection(info: &ErrorInfo, raw: &str) -> String {
    format!(
        "{} {} {} {}",
        info.type_.as_deref().unwrap_or(""),
        info.code.as_deref().unwrap_or(""),
        info.message.as_deref().unwrap_or(""),
        raw
    )
    .to_lowercase()
}

/// Clear textual signals that a provider rejected the prompt for exceeding its
/// context window. (Local context-fit skips never use this.)
fn is_context_length_text(lower: &str) -> bool {
    const MARKERS: &[&str] = &[
        "context_length_exceeded",
        "context_length",
        "context length",
        "context window",
        "context_window",
        "context limit",
        "maximum context",
        "max context",
        "max_context",
        "tokens in the messages",
        "too many tokens",
        "token limit",
        "tokens limit",
        "prompt is too long",
        "prompt too long",
        "input is too long",
        "input too long",
        "reduce the length of the messages",
        "reduce your prompt",
        "exceeds the context",
        "exceeded the context",
        "request too large",
        "payload too large",
        "entity too large",
        "maximum number of tokens",
        "exceeds the model's maximum",
        "exceeds the models maximum",
    ];
    MARKERS.iter().any(|marker| lower.contains(marker))
}

/// Signals that a 429/402 is quota/credit exhaustion rather than a transient
/// rate limit.
fn mentions_quota_exhaustion(lower: &str) -> bool {
    const MARKERS: &[&str] = &[
        "insufficient_quota",
        "quota_exhausted",
        "quota exhausted",
        "exceeded your current quota",
        "quota exceeded",
        "exceeded quota",
        "out of quota",
        "quota has been exceeded",
        "billing_hard_limit",
        "billing hard limit",
        "billing_not_active",
        "credit balance",
        "credits exhausted",
        "insufficient balance",
        "insufficient credit",
        "insufficient_quota",
        "account balance is too low",
        "usage limit reached",
        "spending limit",
    ];
    MARKERS.iter().any(|marker| lower.contains(marker))
}

fn classify_http_failure(
    status: u16,
    status_text: &str,
    body: &str,
    retry_after_header: Option<&str>,
    now: f64,
) -> AttemptFailure {
    let info = extract_error_info(body);
    let lower = lower_for_detection(&info, body);
    let context = is_context_length_text(&lower);
    let error_type = if context {
        "context_length_exceeded".to_string()
    } else {
        match status {
            429 => {
                if mentions_quota_exhaustion(&lower) {
                    "quota_exhausted"
                } else {
                    "rate_limit"
                }
            }
            402 => "quota_exhausted",
            401 | 403 => "auth",
            408 => "timeout",
            500..=599 => "server_error",
            400..=499 => "bad_request",
            _ => "http_error",
        }
        .to_string()
    };
    let error = describe_http_error(status, status_text, &info);
    let retry_after = if status == 429 {
        parse_retry_after(retry_after_header, now)
    } else {
        None
    };
    AttemptFailure {
        outcome: "http_error",
        http_status: Some(status),
        error_type,
        error,
        context_length: context,
        partial_output: false,
        retry_after,
        tokens: 0,
    }
}

/// Classification for an error object found inside a 2xx body (a provider
/// that reports errors with HTTP 200, or an SSE error chunk).
fn classify_provider_error(raw: &str, http_status: Option<u16>) -> AttemptFailure {
    let info = extract_error_info(raw);
    let lower = lower_for_detection(&info, raw);
    let context = is_context_length_text(&lower);
    let error_type = if context {
        "context_length_exceeded".to_string()
    } else if mentions_quota_exhaustion(&lower) {
        "quota_exhausted".to_string()
    } else {
        info.type_
            .clone()
            .or_else(|| info.code.clone())
            .unwrap_or_else(|| "provider_error".to_string())
    };
    let error = describe_provider_error(&info, raw);
    AttemptFailure {
        outcome: "provider_error",
        http_status,
        error_type,
        error,
        context_length: context,
        partial_output: false,
        retry_after: None,
        tokens: 0,
    }
}

// ---------------------------------------------------------------------------
// Text helpers / sanitisation
// ---------------------------------------------------------------------------

fn collapse_ws(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn truncate_plain(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        text.to_string()
    } else {
        let mut out: String = text.chars().take(max_chars.saturating_sub(1)).collect();
        out.push('…');
        out
    }
}

fn snippet(text: &str, max_chars: usize) -> String {
    truncate_plain(&collapse_ws(text), max_chars)
}

/// Replace any literal bearer token in `text` with `[redacted]`.
fn redact_bearer_tokens(text: &str) -> String {
    let lower = text.to_ascii_lowercase();
    let bytes = text.as_bytes();
    let mut out = String::with_capacity(text.len());
    let mut last = 0usize;
    let mut search = 0usize;
    while let Some(pos) = lower[search..].find("bearer ") {
        let token_start = search + pos + "bearer ".len();
        let mut end = token_start;
        while end < bytes.len()
            && !bytes[end].is_ascii_whitespace()
            && !matches!(bytes[end], b'"' | b'\'' | b',' | b';' | b']' | b'}' | b')')
        {
            end += 1;
        }
        out.push_str(&text[last..token_start]);
        out.push_str("[redacted]");
        last = end;
        search = end.max(token_start);
    }
    out.push_str(&text[last..]);
    out
}

/// Replace whole-token occurrences of `credential` with `[redacted]`.
///
/// Boundary-aware so that a short dummy key such as `test` does not mangle
/// ordinary words like `latest`, while an occurrence that is the credential
/// itself (surrounded by whitespace/punctuation) is always removed.
fn replace_credential(text: &str, credential: &str) -> String {
    if credential.is_empty() {
        return text.to_string();
    }
    let bytes = text.as_bytes();
    let mut out = String::with_capacity(text.len());
    let mut last = 0usize;
    let mut search = 0usize;
    while search < text.len() {
        let Some(relative) = text[search..].find(credential) else {
            break;
        };
        let start = search + relative;
        let end = start + credential.len();
        let boundary_before = start == 0 || !(bytes[start - 1] as char).is_ascii_alphanumeric();
        let boundary_after = end >= bytes.len() || !(bytes[end] as char).is_ascii_alphanumeric();
        if boundary_before && boundary_after {
            out.push_str(&text[last..start]);
            out.push_str("[redacted]");
            last = end;
            search = end;
        } else {
            // Advance past the start of this occurrence (on a char boundary).
            let step = text[start..]
                .chars()
                .next()
                .map(|c| c.len_utf8())
                .unwrap_or(1);
            search = start + step;
        }
    }
    out.push_str(&text[last..]);
    out
}

/// Remove credentials (API key, sensitive header values, bearer tokens) from
/// any text that is stored or emitted, and cap its length.
fn sanitize_error(text: &str, route: &RouteConfig) -> String {
    let mut out = text.to_string();
    if let Some(key) = route.api_key() {
        out = replace_credential(&out, &key);
    }
    for (name, value) in route.resolved_headers() {
        let lower = name.to_ascii_lowercase();
        let sensitive = lower.contains("auth")
            || lower.contains("key")
            || lower.contains("token")
            || lower.contains("secret")
            || lower.contains("cookie");
        if sensitive && !value.is_empty() {
            out = replace_credential(&out, &value);
        }
    }
    out = redact_bearer_tokens(&out);
    truncate_plain(&collapse_ws(&out), MAX_ERROR_TEXT_CHARS)
}

// ---------------------------------------------------------------------------
// Response parsing (non-streaming)
// ---------------------------------------------------------------------------

fn parse_non_stream_body(route: &RouteConfig, text: &str) -> Result<ChatResponse, AttemptFailure> {
    let value: Value = match serde_json::from_str(text) {
        Ok(v) => v,
        Err(e) => {
            return Err(AttemptFailure::protocol(
                Some(200),
                format!(
                    "invalid JSON in completion response: {e}; body starts: {}",
                    snippet(text, 160)
                ),
            ));
        }
    };
    parse_non_stream_value(route, &value, text)
}

fn content_from_parts(parts: &[Value]) -> Option<String> {
    let mut out = String::new();
    for part in parts {
        match part {
            Value::String(s) => out.push_str(s),
            Value::Object(_) => {
                if let Some(text) = part.get("text").and_then(|v| v.as_str()) {
                    out.push_str(text);
                } else if let Some(text) = part.get("content").and_then(|v| v.as_str()) {
                    out.push_str(text);
                }
            }
            _ => {}
        }
    }
    Some(out)
}

fn parse_tool_calls(value: Option<&Value>) -> Vec<ToolCall> {
    let Some(Value::Array(items)) = value else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in items {
        if !item.is_object() {
            continue;
        }
        let id = item
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let kind = item
            .get("type")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("function")
            .to_string();
        let function = item.get("function");
        let name = function
            .and_then(|f| f.get("name"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let arguments = match function.and_then(|f| f.get("arguments")) {
            Some(Value::String(s)) => s.clone(),
            Some(Value::Null) | None => String::new(),
            Some(other) => other.to_string(),
        };
        out.push(ToolCall {
            id,
            kind,
            function: FunctionCall { name, arguments },
        });
    }
    out
}

/// Parse a complete (non-streamed) Chat Completions JSON body. Also used when
/// a "streaming" request is answered with a plain JSON body.
fn parse_non_stream_value(
    route: &RouteConfig,
    value: &Value,
    raw_text: &str,
) -> Result<ChatResponse, AttemptFailure> {
    let Some(object) = value.as_object() else {
        return Err(AttemptFailure::protocol(
            Some(200),
            format!(
                "completion response was not a JSON object: {}",
                snippet(raw_text, 160)
            ),
        ));
    };
    if object.get("error").map(|e| !e.is_null()).unwrap_or(false) {
        return Err(classify_provider_error(raw_text, Some(200)));
    }
    let Some(choices) = object.get("choices").and_then(|c| c.as_array()) else {
        return Err(AttemptFailure::protocol(
            Some(200),
            format!(
                "completion response has no choices array: {}",
                snippet(raw_text, 160)
            ),
        ));
    };
    let Some(choice) = choices.first() else {
        return Err(AttemptFailure::protocol(
            Some(200),
            format!(
                "completion response has an empty choices array: {}",
                snippet(raw_text, 160)
            ),
        ));
    };
    let Some(message) = choice.get("message").filter(|m| m.is_object()) else {
        return Err(AttemptFailure::protocol(
            Some(200),
            format!(
                "completion response choice has no message object: {}",
                snippet(raw_text, 160)
            ),
        ));
    };

    // content: may be null/absent, a string, or an array of text parts.
    let content = match message.get("content") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.clone()),
        Some(Value::Array(parts)) => content_from_parts(parts),
        Some(other) => Some(other.to_string()),
    };
    // Always preserve reasoning; accept the common `reasoning` alias too.
    let reasoning_content = message
        .get("reasoning_content")
        .and_then(|v| v.as_str())
        .map(str::to_string)
        .or_else(|| {
            message
                .get("reasoning")
                .and_then(|v| v.as_str())
                .map(str::to_string)
        });
    let tool_calls = parse_tool_calls(message.get("tool_calls"));
    let finish_reason = choice
        .get("finish_reason")
        .and_then(|v| v.as_str())
        .map(str::to_string);
    let usage_value = object.get("usage").filter(|v| v.is_object());
    let usage: Usage = normalize_usage(usage_value);
    let raw_usage = usage_value.cloned();
    let model = object
        .get("model")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .or_else(|| Some(route.model.clone()));

    Ok(ChatResponse {
        content,
        reasoning_content,
        tool_calls,
        finish_reason,
        usage,
        raw_usage,
        model,
    })
}

// ---------------------------------------------------------------------------
// Response parsing (SSE streaming)
// ---------------------------------------------------------------------------

#[derive(Default)]
struct ToolCallBuilder {
    id: String,
    kind: Option<String>,
    name: String,
    arguments: String,
}

#[derive(Default)]
struct StreamState {
    content: String,
    reasoning: String,
    tool_calls: BTreeMap<usize, ToolCallBuilder>,
    finish_reason: Option<String>,
    usage_value: Option<Value>,
    model: Option<String>,
    saw_done: bool,
    /// True once any content/reasoning text or tool-call fragment arrived.
    produced_output: bool,
}

impl StreamState {
    fn observed_tokens(&self) -> u64 {
        let usage = normalize_usage(self.usage_value.as_ref());
        reported_tokens(&usage)
    }

    fn apply_delta(
        &mut self,
        delta: &Value,
        route: &RouteConfig,
        on_event: &mut dyn FnMut(ProviderEvent),
    ) {
        let reasoning = delta
            .get("reasoning_content")
            .and_then(|v| v.as_str())
            .or_else(|| delta.get("reasoning").and_then(|v| v.as_str()));
        if let Some(text) = reasoning {
            if !text.is_empty() {
                self.reasoning.push_str(text);
                self.produced_output = true;
                on_event(ProviderEvent {
                    kind: "reasoning.delta".to_string(),
                    route: route.name.clone(),
                    data: json!({ "delta": text, "text": text }),
                });
            }
        }
        if let Some(text) = delta.get("content").and_then(|v| v.as_str()) {
            if !text.is_empty() {
                self.content.push_str(text);
                self.produced_output = true;
                on_event(ProviderEvent {
                    kind: "text.delta".to_string(),
                    route: route.name.clone(),
                    data: json!({ "delta": text, "text": text }),
                });
            }
        }
        if let Some(fragments) = delta.get("tool_calls").and_then(|v| v.as_array()) {
            for (position, fragment) in fragments.iter().enumerate() {
                // Key by the provider's `index`; fall back to array position
                // for providers that omit it.
                let index = fragment
                    .get("index")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(position as u64) as usize;
                let entry = self.tool_calls.entry(index).or_default();
                let mut touched = false;
                if let Some(id) = fragment.get("id").and_then(|v| v.as_str()) {
                    if !id.is_empty() {
                        entry.id.push_str(id);
                        touched = true;
                    }
                }
                if let Some(kind) = fragment.get("type").and_then(|v| v.as_str()) {
                    if !kind.is_empty() {
                        entry.kind = Some(kind.to_string());
                    }
                }
                if let Some(function) = fragment.get("function") {
                    if let Some(name) = function.get("name").and_then(|v| v.as_str()) {
                        if !name.is_empty() {
                            entry.name.push_str(name);
                            touched = true;
                        }
                    }
                    match function.get("arguments") {
                        Some(Value::String(s)) => {
                            if !s.is_empty() {
                                entry.arguments.push_str(s);
                                touched = true;
                            }
                        }
                        Some(Value::Null) | None => {}
                        Some(other) => {
                            entry.arguments.push_str(&other.to_string());
                            touched = true;
                        }
                    }
                }
                if touched {
                    self.produced_output = true;
                }
            }
        }
    }

    fn into_response(self, route: &RouteConfig) -> ChatResponse {
        let raw_usage = self.usage_value.clone();
        let usage = normalize_usage(raw_usage.as_ref());
        let tool_calls = self
            .tool_calls
            .into_iter()
            .map(|(_index, builder)| ToolCall {
                id: builder.id,
                kind: builder.kind.unwrap_or_else(|| "function".to_string()),
                function: FunctionCall {
                    name: builder.name,
                    arguments: builder.arguments,
                },
            })
            .collect();
        ChatResponse {
            content: if self.content.is_empty() {
                None
            } else {
                Some(self.content)
            },
            reasoning_content: if self.reasoning.is_empty() {
                None
            } else {
                Some(self.reasoning)
            },
            tool_calls,
            finish_reason: self.finish_reason,
            usage,
            raw_usage,
            model: self.model.or_else(|| Some(route.model.clone())),
        }
    }
}

fn stream_read_failure(state: &StreamState, message: String) -> AttemptFailure {
    if state.produced_output {
        AttemptFailure::stream_interrupted(message, state.observed_tokens())
    } else {
        AttemptFailure::transport_after_headers(message)
    }
}

fn stream_protocol_failure(state: &StreamState, message: String) -> AttemptFailure {
    if state.produced_output {
        AttemptFailure::stream_interrupted(
            format!("malformed stream after partial output: {message}"),
            state.observed_tokens(),
        )
    } else {
        AttemptFailure::protocol(Some(200), message)
    }
}

fn stream_error_chunk_failure(state: &StreamState, payload: &str) -> AttemptFailure {
    let mut failure = classify_provider_error(payload, Some(200));
    failure.tokens = state.observed_tokens();
    if state.produced_output {
        // Partial output was already produced: never fail over. Preserve that
        // classification over the provider's error type.
        failure.outcome = "stream_interrupted";
        failure.error_type = "stream_interrupted".to_string();
        failure.partial_output = true;
        failure.context_length = false;
        failure.error = format!("stream error after partial output: {}", failure.error);
    }
    failure
}

fn read_stream_response(
    route: &RouteConfig,
    response: ureq::Response,
    on_event: &mut dyn FnMut(ProviderEvent),
) -> Result<ChatResponse, AttemptFailure> {
    let reader = response.into_reader();
    let mut buffer = BufReader::new(reader);
    let mut state = StreamState::default();
    let mut raw_prelude = String::new();
    let mut saw_sse_syntax = false;

    loop {
        let mut line = String::new();
        let n = match buffer.read_line(&mut line) {
            Ok(n) => n,
            Err(e) => {
                // If the provider already told us the finish reason, a missing
                // trailing [DONE] or closed socket is harmless.
                if state.finish_reason.is_some() {
                    break;
                }
                return Err(stream_read_failure(
                    &state,
                    format!("error reading SSE stream: {e}"),
                ));
            }
        };
        if n == 0 {
            break;
        }
        let line = line.trim_end_matches(|c| c == '\r' || c == '\n');
        if line.is_empty() {
            continue;
        }
        if line.starts_with(':') {
            // SSE comment / keep-alive.
            saw_sse_syntax = true;
            continue;
        }
        if let Some(rest) = line.strip_prefix("data:") {
            saw_sse_syntax = true;
            let payload = rest.strip_prefix(' ').unwrap_or(rest).trim();
            if payload.is_empty() {
                continue;
            }
            if payload == "[DONE]" {
                state.saw_done = true;
                break;
            }
            let value: Value = match serde_json::from_str(payload) {
                Ok(v) => v,
                Err(e) => {
                    return Err(stream_protocol_failure(
                        &state,
                        format!(
                            "invalid JSON in SSE data: {e}; data starts: {}",
                            snippet(payload, 120)
                        ),
                    ));
                }
            };
            if !value.is_object() {
                return Err(stream_protocol_failure(
                    &state,
                    format!(
                        "unexpected SSE data (not a JSON object): {}",
                        snippet(payload, 120)
                    ),
                ));
            }
            if value.get("error").map(|e| !e.is_null()).unwrap_or(false) {
                return Err(stream_error_chunk_failure(&state, payload));
            }
            // Usage may arrive on any chunk (usually the final one whose
            // choices array is empty). The last reported object wins.
            if let Some(usage) = value.get("usage") {
                if usage.is_object() {
                    state.usage_value = Some(usage.clone());
                }
            }
            if let Some(model) = value.get("model").and_then(|v| v.as_str()) {
                if !model.is_empty() {
                    state.model = Some(model.to_string());
                }
            }
            if let Some(choices) = value.get("choices").and_then(|v| v.as_array()) {
                if let Some(choice) = choices.first() {
                    if let Some(reason) = choice.get("finish_reason").and_then(|v| v.as_str()) {
                        state.finish_reason = Some(reason.to_string());
                    }
                    if let Some(delta) = choice.get("delta") {
                        state.apply_delta(delta, route, on_event);
                    }
                }
            }
            continue;
        }
        if line.starts_with("event:") || line.starts_with("id:") || line.starts_with("retry:") {
            saw_sse_syntax = true;
            continue;
        }
        if !saw_sse_syntax && raw_prelude.is_empty() {
            // The endpoint ignored `stream: true` (or a proxy replaced the
            // response): treat the whole body as a single JSON payload.
            raw_prelude.push_str(&line);
            raw_prelude.push('\n');
            let mut rest = String::new();
            match buffer.read_to_string(&mut rest) {
                Ok(_) => raw_prelude.push_str(&rest),
                Err(e) => {
                    return Err(AttemptFailure::transport_after_headers(format!(
                        "error reading response body: {e}"
                    )));
                }
            }
            break;
        }
        // Unknown SSE field lines are ignored, as the SSE spec requires.
    }

    if !raw_prelude.is_empty() {
        let value: Value = match serde_json::from_str(&raw_prelude) {
            Ok(v) => v,
            Err(e) => {
                return Err(AttemptFailure::protocol(
                    Some(200),
                    format!(
                        "response was neither an SSE stream nor valid JSON: {e}; body starts: {}",
                        snippet(&raw_prelude, 160)
                    ),
                ));
            }
        };
        let parsed = parse_non_stream_value(route, &value, &raw_prelude)?;
        // A provider that ignored streaming still gets delta events so a live
        // UI can render the text.
        if let Some(reasoning) = parsed
            .reasoning_content
            .as_deref()
            .filter(|s| !s.is_empty())
        {
            on_event(ProviderEvent {
                kind: "reasoning.delta".to_string(),
                route: route.name.clone(),
                data: json!({ "delta": reasoning, "text": reasoning }),
            });
        }
        if let Some(content) = parsed.content.as_deref().filter(|s| !s.is_empty()) {
            on_event(ProviderEvent {
                kind: "text.delta".to_string(),
                route: route.name.clone(),
                data: json!({ "delta": content, "text": content }),
            });
        }
        return Ok(parsed);
    }

    if !state.saw_done && state.finish_reason.is_none() {
        if state.produced_output {
            return Err(AttemptFailure::stream_interrupted(
                "stream ended before [DONE] or finish_reason after partial output".to_string(),
                state.observed_tokens(),
            ));
        }
        return Err(AttemptFailure::protocol(
            Some(200),
            "stream ended without output, [DONE] or finish_reason".to_string(),
        ));
    }

    Ok(state.into_response(route))
}

// ---------------------------------------------------------------------------
// Ledger token accounting
// ---------------------------------------------------------------------------

/// Tokens actually reported in `usage` (no estimates). Zero when nothing was
/// reported.
fn reported_tokens(usage: &Usage) -> u64 {
    let from_parts = usage
        .prompt_tokens
        .unwrap_or(0)
        .saturating_add(usage.completion_tokens.unwrap_or(0));
    if from_parts > 0 {
        from_parts
    } else {
        usage.total_tokens.unwrap_or(0)
    }
}

/// Local heuristic completion-token estimate (used only for the local quota
/// ledger, never exposed as provider-reported usage).
fn estimate_response_tokens(response: &ChatResponse) -> u64 {
    let mut total = 0usize;
    if let Some(content) = &response.content {
        total = total.saturating_add(estimate_tokens(content));
    }
    if let Some(reasoning) = &response.reasoning_content {
        total = total.saturating_add(estimate_tokens(reasoning));
    }
    for call in &response.tool_calls {
        total = total.saturating_add(4);
        total = total.saturating_add(estimate_tokens(&call.function.name));
        total = total.saturating_add(estimate_tokens(&call.function.arguments));
    }
    total.min(u64::MAX as usize) as u64
}

/// Tokens charged to the local ledger for a successful attempt: reported
/// prompt+completion (or total) when available, otherwise the local estimate.
fn success_tokens(response: &ChatResponse, prompt_estimate: usize) -> u64 {
    let usage = &response.usage;
    let completion_est = estimate_response_tokens(response);
    match (usage.prompt_tokens, usage.completion_tokens) {
        (Some(prompt), Some(completion)) => prompt.saturating_add(completion),
        _ => {
            if let Some(total) = usage.total_tokens {
                total
            } else if let Some(prompt) = usage.prompt_tokens {
                prompt.saturating_add(completion_est)
            } else if let Some(completion) = usage.completion_tokens {
                (prompt_estimate as u64).saturating_add(completion)
            } else {
                (prompt_estimate as u64).saturating_add(completion_est)
            }
        }
    }
}
