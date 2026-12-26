//! Poisoned-session diagnosis. The detector is deliberately conservative: it
//! reports structural corruption and clearly demonstrated no-progress loops,
//! not ordinary task difficulty or transient provider outages.

use std::collections::HashSet;

use kimi_core::{collapse_ws, Config, CoreError, Result as CoreResult, SessionStatus, Store};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::report::build_report;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct PoisonFinding {
    /// Stable machine-readable code, e.g. `repetition_loop`.
    pub code: String,
    /// `critical` findings block normal resume and can be salvaged.
    pub severity: String,
    pub message: String,
    pub evidence: Vec<String>,
}

impl PoisonFinding {
    pub fn critical(code: &str, message: impl Into<String>, evidence: Vec<String>) -> Self {
        Self {
            code: code.into(),
            severity: "critical".into(),
            message: message.into(),
            evidence,
        }
    }
    pub fn is_critical(&self) -> bool {
        self.severity == "critical"
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct DoctorReport {
    pub session_id: String,
    pub healthy: bool,
    pub poisoned: bool,
    pub findings: Vec<PoisonFinding>,
    pub last_valid_capsule_revision: Option<u32>,
    pub pending_state: Option<String>,
    pub status: Option<String>,
}

impl DoctorReport {
    pub fn critical_codes(&self) -> Vec<String> {
        self.findings
            .iter()
            .filter(|f| f.is_critical())
            .map(|f| f.code.clone())
            .collect()
    }

    pub fn critical_findings(&self) -> Vec<&PoisonFinding> {
        self.findings.iter().filter(|f| f.is_critical()).collect()
    }

    pub fn summary(&self) -> String {
        if self.healthy {
            return "session is healthy: no poison signals detected".into();
        }
        let mut out = format!(
            "{} critical finding(s):\n",
            self.findings.iter().filter(|f| f.is_critical()).count()
        );
        for f in &self.findings {
            out.push_str(&format!("- [{}] {}: {}\n", f.severity, f.code, f.message));
            for e in f.evidence.iter().take(4) {
                out.push_str(&format!("    evidence: {e}\n"));
            }
        }
        out
    }
}

/// Diagnose durable session state. Returns `NotFound` only when the session id
/// does not exist; corrupted capsule/context rows become findings instead.
pub fn diagnose(store: &Store, session_id: &str, config: &Config) -> CoreResult<DoctorReport> {
    if !store.session_exists(session_id)? {
        return Err(CoreError::NotFound(format!("session {session_id}")));
    }
    let mut findings: Vec<PoisonFinding> = Vec::new();
    let revisions = store.capsule_revisions(session_id)?;
    let last_valid_capsule_revision = revisions.last().map(|r| r.revision);

    let session = match store.get_session(session_id) {
        Ok(s) => Some(s),
        Err(CoreError::Invalid(message)) => {
            findings.push(PoisonFinding::critical(
                "corrupt_session_state",
                format!("live session state cannot be decoded: {message}"),
                vec![format!(
                    "last valid capsule revision: {}",
                    last_valid_capsule_revision
                        .map(|r| r.to_string())
                        .unwrap_or_else(|| "none".into())
                )],
            ));
            None
        }
        Err(CoreError::Json(e)) => {
            findings.push(PoisonFinding::critical(
                "corrupt_session_state",
                format!("live session JSON cannot be decoded: {e}"),
                vec![format!(
                    "last valid capsule revision: {}",
                    last_valid_capsule_revision
                        .map(|r| r.to_string())
                        .unwrap_or_else(|| "none".into())
                )],
            ));
            None
        }
        Err(e) => return Err(e),
    };

    if let Some(session) = &session {
        if !["idle", "awaiting_model", "awaiting_tools"].contains(&session.pending_state.as_str()) {
            findings.push(PoisonFinding::critical(
                "corrupt_session_state",
                format!("unknown pending_state '{}'", session.pending_state),
                vec![format!("session {}", session.id)],
            ));
        }
        match store.load_context(&session.id, session.epoch) {
            Ok(items) => {
                if items.is_empty() {
                    findings.push(PoisonFinding::critical(
                        "corrupt_context",
                        format!("epoch {} has no context messages", session.epoch),
                        vec![format!("pending_state={}", session.pending_state)],
                    ));
                } else {
                    let issues = protocol_issues(&items, &session.pending_state);
                    if !issues.is_empty() {
                        findings.push(PoisonFinding::critical(
                            "corrupt_context",
                            format!(
                                "tool/message protocol is inconsistent ({} issue(s))",
                                issues.len()
                            ),
                            issues.into_iter().take(8).collect(),
                        ));
                    }
                }
            }
            Err(CoreError::Invalid(message)) => findings.push(PoisonFinding::critical(
                "corrupt_context",
                format!("live context cannot be decoded: {message}"),
                vec![format!("epoch {}", session.epoch)],
            )),
            Err(CoreError::Json(e)) => findings.push(PoisonFinding::critical(
                "corrupt_context",
                format!("live context JSON cannot be decoded: {e}"),
                vec![format!("epoch {}", session.epoch)],
            )),
            Err(e) => return Err(e),
        }
    }

    detect_repetition_loop(store, session_id, config, &mut findings)?;
    detect_repeated_fatal_errors(store, session_id, &mut findings)?;

    let healthy = findings.iter().all(|f| !f.is_critical());
    Ok(DoctorReport {
        session_id: session_id.to_string(),
        healthy,
        poisoned: !healthy,
        findings,
        last_valid_capsule_revision,
        pending_state: session.as_ref().map(|s| s.pending_state.clone()),
        status: session.as_ref().map(|s| s.status.to_string()),
    })
}

/// Validate the live message sequence. A trailing set of unanswered tool calls
/// is permitted only while the session is durably `awaiting_tools`; the runtime
/// uses that state to finish or safely interrupt calls after a crash.
fn protocol_issues(items: &[kimi_core::store::ContextItem], pending_state: &str) -> Vec<String> {
    let mut issues = Vec::new();
    let mut pending: Vec<String> = Vec::new();
    let mut seen_in_turn: HashSet<String> = HashSet::new();
    for (idx, item) in items.iter().enumerate() {
        let m = &item.message;
        match m.role.as_str() {
            "assistant" => {
                if !pending.is_empty() {
                    issues.push(format!(
                        "history #{}: assistant message arrived before tool results for [{}]",
                        item.seq,
                        pending.join(", ")
                    ));
                    pending.clear();
                }
                seen_in_turn.clear();
                if let Some(calls) = &m.tool_calls {
                    for c in calls {
                        if c.id.trim().is_empty() {
                            issues.push(format!(
                                "history #{}: assistant tool call has empty id",
                                item.seq
                            ));
                        } else if !seen_in_turn.insert(c.id.clone()) {
                            issues.push(format!(
                                "history #{}: duplicate tool call id '{}'",
                                item.seq, c.id
                            ));
                        } else {
                            pending.push(c.id.clone());
                        }
                    }
                }
            }
            "tool" => {
                let id = m.tool_call_id.clone().unwrap_or_default();
                if pending.is_empty() {
                    issues.push(format!(
                        "history #{}: orphan tool result '{}' with no pending assistant call",
                        item.seq,
                        if id.is_empty() { "(missing id)" } else { &id }
                    ));
                } else if let Some(pos) = pending.iter().position(|p| *p == id) {
                    pending.remove(pos);
                } else {
                    issues.push(format!(
                        "history #{}: tool result id '{}' does not match pending calls [{}]",
                        item.seq,
                        id,
                        pending.join(", ")
                    ));
                }
            }
            "user" => {
                if !pending.is_empty() {
                    issues.push(format!(
                        "history #{}: user message arrived before tool results for [{}]",
                        item.seq,
                        pending.join(", ")
                    ));
                    pending.clear();
                }
            }
            other => issues.push(format!(
                "history #{}: unexpected role '{other}' in live context",
                item.seq
            )),
        }
        let _ = idx;
    }
    if !pending.is_empty() && pending_state != "awaiting_tools" {
        issues.push(format!(
            "unanswered tool calls [{}] while pending_state={pending_state}",
            pending.join(", ")
        ));
    }
    issues
}

fn detect_repetition_loop(
    store: &Store,
    session_id: &str,
    config: &Config,
    findings: &mut Vec<PoisonFinding>,
) -> CoreResult<()> {
    let threshold = config.harness.poison_loop_threshold.max(2) as usize;
    let executions = store.tool_executions(session_id, None)?;
    let Some(last) = executions.last() else {
        return Ok(());
    };
    if !matches!(last.status.as_str(), "completed" | "error") {
        return Ok(());
    }
    let Some(last_result_hash) = last.result_hash.as_ref() else {
        return Ok(());
    };
    let mut count = 0usize;
    let mut evidence = Vec::new();
    for ex in executions.iter().rev() {
        let same = matches!(ex.status.as_str(), "completed" | "error")
            && ex.tool_name == last.tool_name
            && ex.args_hash == last.args_hash
            && ex.result_hash.as_deref() == Some(last_result_hash.as_str());
        if !same {
            break;
        }
        count += 1;
        if evidence.len() < 6 {
            evidence.push(format!(
                "call {}: {} args_sha256={} result_sha256={} status={}",
                ex.call_id,
                ex.tool_name,
                &ex.args_hash[..12.min(ex.args_hash.len())],
                &last_result_hash[..12.min(last_result_hash.len())],
                ex.status
            ));
        }
    }
    if count >= threshold {
        findings.push(PoisonFinding::critical(
            "repetition_loop",
            format!(
                "tool '{}' was called {} times consecutively with identical arguments and identical outcome; no progress is observable",
                last.tool_name, count
            ),
            evidence,
        ));
    }
    Ok(())
}

fn detect_repeated_fatal_errors(
    store: &Store,
    session_id: &str,
    findings: &mut Vec<PoisonFinding>,
) -> CoreResult<()> {
    let events = store.events(session_id, 0, 10_000)?;
    let mut poisonous: Vec<(i64, String, String)> = Vec::new();
    for ev in events.into_iter().rev() {
        // A successful response proves the poisoned context was usable, so
        // only count session-specific provider errors since the last response.
        if ev.kind == "response.completed" {
            break;
        }
        if ev.kind != "provider.error" {
            continue;
        }
        let Value::Object(map) = &ev.data else {
            continue;
        };
        if map.get("poisonous").and_then(|v| v.as_bool()) != Some(true) {
            continue;
        }
        let error_type = map
            .get("error_type")
            .and_then(|v| v.as_str())
            .unwrap_or("error")
            .to_string();
        let message = map.get("message").and_then(|v| v.as_str()).unwrap_or("");
        let signature = format!(
            "{error_type}:{}",
            collapse_ws(message).chars().take(160).collect::<String>()
        );
        poisonous.push((ev.seq, signature, message.to_string()));
        if poisonous.len() >= 3 {
            break;
        }
    }
    if poisonous.len() < 2 {
        return Ok(());
    }
    let last_sig = &poisonous[0].1;
    let mut count = 0usize;
    let mut evidence = Vec::new();
    for (seq, sig, msg) in &poisonous {
        if sig != last_sig {
            break;
        }
        count += 1;
        evidence.push(format!(
            "event #{}: {}",
            seq,
            msg.chars().take(220).collect::<String>()
        ));
    }
    if count >= 2 {
        findings.push(PoisonFinding::critical(
            "repeated_fatal_error",
            format!(
                "the same session-specific provider error recurred {count} times: {}",
                poisonous[0].2.chars().take(220).collect::<String>()
            ),
            evidence,
        ));
    }
    Ok(())
}

/// Convenience for the CLI/UI: diagnostic plus a fresh measured report when the
/// live row is still decodable.
pub fn diagnose_with_summary(
    store: &Store,
    config: &Config,
    session_id: &str,
) -> CoreResult<(DoctorReport, Option<crate::report::SessionReport>)> {
    let doctor = diagnose(store, session_id, config)?;
    let report = match build_report(store, config, session_id) {
        Ok(r) => Some(r),
        Err(CoreError::Invalid(_)) | Err(CoreError::Json(_)) => None,
        Err(e) => return Err(e),
    };
    Ok((doctor, report))
}

// Marker import kept close to schema docs; SessionStatus is stringified by Store.
#[allow(dead_code)]
fn _status_is_known(s: &SessionStatus) -> bool {
    matches!(
        s,
        SessionStatus::Running
            | SessionStatus::Idle
            | SessionStatus::Paused
            | SessionStatus::Failed
            | SessionStatus::Poisoned
            | SessionStatus::Salvaged
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use kimi_core::{Capsule, ChatMessage, FunctionCall, ToolCall};
    use serde_json::json;

    fn cfg() -> Config {
        let mut c = Config::default();
        c.harness.poison_loop_threshold = 3;
        c
    }

    fn call(id: &str) -> ToolCall {
        ToolCall {
            id: id.into(),
            kind: "function".into(),
            function: FunctionCall {
                name: "read_file".into(),
                arguments: r#"{"path":"a"}"#.into(),
            },
        }
    }

    #[test]
    fn repetition_loop_detected_after_threshold() {
        let s = Store::open_in_memory().unwrap();
        let mut sess = s
            .create_session("C:/w", "t", &Capsule::new("g"), None)
            .unwrap();
        s.append_context_message(
            &mut sess,
            0,
            "checkpoint",
            &ChatMessage::user("frame"),
            None,
            &json!({}),
        )
        .unwrap();
        s.save_session(&sess).unwrap();
        for i in 0..2 {
            let id = format!("c{i}");
            s.begin_tool_execution(&sess.id, &id, "read_file", r#"{"path":"a"}"#, false)
                .unwrap();
            s.finish_tool_execution(&sess.id, &id, "same output", "completed")
                .unwrap();
        }
        assert!(diagnose(&s, &sess.id, &cfg()).unwrap().healthy);
        s.begin_tool_execution(&sess.id, "c2", "read_file", r#"{"path":"a"}"#, false)
            .unwrap();
        s.finish_tool_execution(&sess.id, "c2", "same output", "completed")
            .unwrap();
        let d = diagnose(&s, &sess.id, &cfg()).unwrap();
        assert!(d.poisoned);
        assert_eq!(d.critical_codes(), vec!["repetition_loop"]);
    }

    #[test]
    fn protocol_allows_only_trailing_pending_while_awaiting_tools() {
        let s = Store::open_in_memory().unwrap();
        let mut sess = s
            .create_session("C:/w", "t", &Capsule::new("g"), None)
            .unwrap();
        s.append_context_message(
            &mut sess,
            0,
            "checkpoint",
            &ChatMessage::user("frame"),
            None,
            &json!({}),
        )
        .unwrap();
        s.append_context_message(
            &mut sess,
            0,
            "assistant_tool_call",
            &ChatMessage::assistant_tool_calls(None, vec![call("c1")], None),
            None,
            &json!({}),
        )
        .unwrap();
        sess.pending_state = "awaiting_tools".into();
        s.save_session(&sess).unwrap();
        assert!(diagnose(&s, &sess.id, &cfg()).unwrap().healthy);
        sess.pending_state = "awaiting_model".into();
        s.save_session(&sess).unwrap();
        let d = diagnose(&s, &sess.id, &cfg()).unwrap();
        assert!(d.critical_codes().contains(&"corrupt_context".to_string()));
    }

    #[test]
    fn orphan_tool_result_is_corruption() {
        let s = Store::open_in_memory().unwrap();
        let mut sess = s
            .create_session("C:/w", "t", &Capsule::new("g"), None)
            .unwrap();
        s.append_context_message(
            &mut sess,
            0,
            "checkpoint",
            &ChatMessage::user("frame"),
            None,
            &json!({}),
        )
        .unwrap();
        s.append_context_message(
            &mut sess,
            0,
            "tool_result",
            &ChatMessage::tool("ghost", "x", "out"),
            None,
            &json!({}),
        )
        .unwrap();
        s.save_session(&sess).unwrap();
        let d = diagnose(&s, &sess.id, &cfg()).unwrap();
        assert!(d.critical_codes().contains(&"corrupt_context".to_string()));
    }

    #[test]
    fn repeated_poisonous_provider_error_is_detected() {
        let s = Store::open_in_memory().unwrap();
        let sess = s
            .create_session("C:/w", "t", &Capsule::new("g"), None)
            .unwrap();
        s.append_event(&sess.id, "provider.error", &json!({"poisonous": true, "error_type": "context_length_exceeded", "message": "too long"})).unwrap();
        s.append_event(&sess.id, "provider.error", &json!({"poisonous": true, "error_type": "context_length_exceeded", "message": "too long"})).unwrap();
        let d = diagnose(&s, &sess.id, &cfg()).unwrap();
        assert!(d
            .critical_codes()
            .contains(&"repeated_fatal_error".to_string()));
    }
}
