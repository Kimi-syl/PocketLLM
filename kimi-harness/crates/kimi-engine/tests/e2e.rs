//! End-to-end engine tests against a scripted, local OpenAI-compatible HTTP
//! server. No external network or real API key is used.

use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use kimi_core::{
    build_context_frame, estimate_message_tokens, system_prompt, Capsule, ChatMessage, Config,
    Event, FunctionCall, HarnessConfig, QuotaConfig, RouteConfig, SessionStatus, ToolCall,
    VerificationConfig, PENDING_AWAITING_MODEL, PENDING_AWAITING_TOOLS,
};
use kimi_engine::{Harness, HarnessError, RunOptions};
use serde_json::{json, Value};

struct FakeServer {
    base_url: String,
    requests: Arc<Mutex<Vec<Value>>>,
}

fn spawn_fake(responses: Vec<Value>) -> FakeServer {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind fake server");
    let addr = listener.local_addr().unwrap();
    let requests: Arc<Mutex<Vec<Value>>> = Arc::new(Mutex::new(Vec::new()));
    let captured = requests.clone();
    thread::spawn(move || {
        for incoming in listener.incoming() {
            let Ok(mut stream) = incoming else { break };
            let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
            let mut buf: Vec<u8> = Vec::new();
            let mut tmp = [0u8; 8192];
            let mut header_end: Option<usize> = None;
            let mut content_len = 0usize;
            loop {
                let n = match stream.read(&mut tmp) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => n,
                };
                buf.extend_from_slice(&tmp[..n]);
                if header_end.is_none() {
                    if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                        let he = pos + 4;
                        header_end = Some(he);
                        let hs = String::from_utf8_lossy(&buf[..he]).to_ascii_lowercase();
                        for line in hs.lines() {
                            if let Some(v) = line.strip_prefix("content-length:") {
                                content_len = v.trim().parse().unwrap_or(0);
                            }
                        }
                    }
                }
                if let Some(he) = header_end {
                    if buf.len() >= he + content_len {
                        break;
                    }
                }
            }
            let Some(he) = header_end else { continue };
            if buf.len() < he + content_len {
                continue;
            }
            let body = &buf[he..he + content_len];
            let value: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
            let idx = {
                let mut guard = captured.lock().unwrap();
                guard.push(value);
                guard.len() - 1
            };
            let (status, answer) = match responses.get(idx) {
                Some(v) => ("200 OK", v.clone()),
                None => (
                    "500 Internal Server Error",
                    json!({"error":{"message":"fake script exhausted","type":"script_exhausted"}}),
                ),
            };
            let bytes = serde_json::to_vec(&answer).unwrap();
            let head = format!(
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                bytes.len()
            );
            let _ = stream.write_all(head.as_bytes());
            let _ = stream.write_all(&bytes);
            let _ = stream.flush();
        }
    });
    FakeServer {
        base_url: format!("http://{addr}/v1"),
        requests,
    }
}

fn usage(prompt: u64, completion: u64, cached: Option<u64>, cache_write: Option<u64>) -> Value {
    let mut u = json!({
        "prompt_tokens": prompt,
        "completion_tokens": completion,
        "total_tokens": prompt + completion,
    });
    if let Some(c) = cached {
        u["cached_tokens"] = json!(c);
    }
    if let Some(w) = cache_write {
        u["prompt_tokens_details"] = json!({"cache_write_tokens": w});
    }
    u
}

fn tool_response(
    calls: &[(&str, &str)],
    reasoning: Option<&str>,
    usage_obj: Option<Value>,
) -> Value {
    let arr: Vec<Value> = calls
        .iter()
        .enumerate()
        .map(|(i, (name, args))| {
            json!({
                "id": format!("upstream_{i}"),
                "type": "function",
                "function": {"name": name, "arguments": args},
            })
        })
        .collect();
    let mut msg = json!({"role": "assistant", "content": null, "tool_calls": arr});
    if let Some(r) = reasoning {
        msg["reasoning_content"] = json!(r);
    }
    let mut resp = json!({
        "id": "chatcmpl-fake",
        "object": "chat.completion",
        "model": "fake-1",
        "choices": [{"index": 0, "message": msg, "finish_reason": "tool_calls"}],
    });
    if let Some(u) = usage_obj {
        resp["usage"] = u;
    }
    resp
}

fn final_response(text: &str, usage_obj: Option<Value>) -> Value {
    let mut resp = json!({
        "id": "chatcmpl-fake",
        "object": "chat.completion",
        "model": "fake-1",
        "choices": [{
            "index": 0,
            "message": {"role": "assistant", "content": text},
            "finish_reason": "stop"
        }],
    });
    if let Some(u) = usage_obj {
        resp["usage"] = u;
    }
    resp
}

fn test_config(base_url: &str, max_turns: u32) -> Config {
    Config {
        harness: HarnessConfig {
            workspace: ".".into(),
            data_dir: ".kimi".into(),
            max_turns,
            max_context_tokens: 32_000,
            reserve_output_tokens: 512,
            max_output_tokens: 512,
            max_tool_result_chars: 1_200,
            max_history_excerpt_chars: 300,
            recent_turns: 2,
            allow_shell: false,
            stream: false,
            poison_loop_threshold: 3,
            ..Default::default()
        },
        verification: VerificationConfig {
            long_run_threshold: 8,
            commands: vec![],
            probe_provider: false,
            command_timeout_secs: 20,
            initial_context_threshold: 8_000,
        },
        routes: vec![RouteConfig {
            name: "fake".into(),
            base_url: base_url.into(),
            model: "fake-model".into(),
            api_key_env: None,
            api_key: Some("test-key".into()),
            enabled: true,
            priority: 1,
            context_window: 128_000,
            max_output_tokens: 512,
            headers: Default::default(),
            quota: QuotaConfig::default(),
            extra_body: Default::default(),
        }],
        mcp_servers: Default::default(),
    }
}

fn make_harness(config: Config, dir: &Path) -> (Harness, Arc<Mutex<Vec<Event>>>) {
    let mut h = Harness::from_config(config, dir, None).expect("open harness");
    let events: Arc<Mutex<Vec<Event>>> = Arc::new(Mutex::new(Vec::new()));
    let sink_events = events.clone();
    h.set_event_sink(Box::new(move |ev| sink_events.lock().unwrap().push(ev)));
    (h, events)
}

fn event_kinds(events: &Arc<Mutex<Vec<Event>>>) -> Vec<String> {
    events
        .lock()
        .unwrap()
        .iter()
        .map(|e| e.kind.clone())
        .collect()
}

#[test]
fn stateful_tool_loop_roundtrips_reasoning_and_reports_measured_cache() {
    let server = spawn_fake(vec![
        tool_response(
            &[
                (
                    "write_file",
                    r#"{"path":"hello.txt","content":"first line\nsecond line\n"}"#,
                ),
                (
                    "update_state",
                    r#"{"progress":"1/3","current_step":"test finalization","add_decisions":["Use a temp file for the smoke test"],"next_step":"verify the written file"}"#,
                ),
            ],
            Some("thinking about writing"),
            Some(usage(100, 20, Some(64), Some(10))),
        ),
        tool_response(
            &[("read_file", r#"{"path":"hello.txt"}"#)],
            None,
            Some(usage(160, 10, Some(120), None)),
        ),
        final_response(
            "Done. Wrote hello.txt and read it back.",
            Some(usage(200, 15, Some(150), None)),
        ),
    ]);
    let tmp = tempfile::tempdir().unwrap();
    let cfg = test_config(&server.base_url, 6);
    let (mut h, events) = make_harness(cfg, tmp.path());
    let outcome = h
        .run(
            None,
            Some("Create hello.txt and report back."),
            &RunOptions::default(),
        )
        .expect("run succeeds");
    assert_eq!(outcome.status, "completed");
    assert_eq!(
        outcome.final_text.as_deref(),
        Some("Done. Wrote hello.txt and read it back.")
    );
    assert_eq!(outcome.model_calls, 3);
    assert_eq!(outcome.tool_calls, 3);
    assert_eq!(
        h.store.get_session(&outcome.session_id).unwrap().status,
        SessionStatus::Idle
    );

    let requests = server.requests.lock().unwrap().clone();
    assert_eq!(
        requests.len(),
        3,
        "script exhaustion would indicate extra calls"
    );
    let system: Vec<&str> = requests
        .iter()
        .map(|r| r["messages"][0]["content"].as_str().unwrap_or(""))
        .collect();
    assert_eq!(system[0], system_prompt());
    assert!(
        system.iter().all(|s| *s == system_prompt()),
        "stable system prefix"
    );
    assert_eq!(
        requests[0]["tools"], requests[1]["tools"],
        "tool schema order is stable"
    );
    let second = requests[1]["messages"].as_array().unwrap();
    assert!(
        second.iter().any(|m| m["role"] == "assistant"
            && m["reasoning_content"] == "thinking about writing"
            && m.get("tool_calls").is_some()),
        "assistant reasoning_content and tool_calls round-trip"
    );
    assert!(
        second.iter().any(|m| m["role"] == "tool"
            && m["content"].as_str().unwrap_or("").contains("+first line")
            && m["content"].as_str().unwrap_or("").contains("+second line")),
        "write_file returns a unified diff"
    );
    assert!(
        second.iter().any(|m| m["role"] == "user"
            && m["content"]
                .as_str()
                .unwrap_or("")
                .contains("<kimi_state_update revision=\"2\">")
            && m["content"]
                .as_str()
                .unwrap_or("")
                .contains("+ decision: Use a temp file for the smoke test")),
        "update_state is appended as a compact state delta"
    );
    let third = requests[2]["messages"].as_array().unwrap();
    assert!(third.iter().filter(|m| m["role"] == "tool").count() == 3);
    // The live epoch is append-only: the earlier prefix is unchanged in request 3.
    for (i, msg) in second.iter().enumerate() {
        assert_eq!(
            msg, &third[i],
            "message {i} was rewritten instead of appended"
        );
    }

    let session = h.store.get_session(&outcome.session_id).unwrap();
    assert_eq!(session.capsule.progress, "1/3");
    assert!(session
        .capsule
        .decisions
        .iter()
        .any(|d| d.contains("smoke test")));
    assert_eq!(session.capsule.current_step, "delivered final response");
    assert!(session.working_set.iter().any(|w| w.path == "hello.txt"));
    assert!(h
        .store
        .search_history(&session.id, "temp file", 5, 200)
        .unwrap()
        .iter()
        .any(|hit| hit.excerpt.contains("smoke test")));

    let report = h.report(&session.id).unwrap();
    assert_eq!(report.usage.responses, 3);
    assert_eq!(report.usage.responses_with_reported_usage, 3);
    assert_eq!(report.usage.responses_with_cache_hit_field, 3);
    assert_eq!(report.usage.prompt_tokens_reported, 460);
    assert_eq!(report.usage.completion_tokens_reported, 45);
    assert_eq!(report.usage.cached_tokens_reported, 334);
    assert_eq!(report.usage.cache_creation_tokens_reported, 10);
    assert!((report.usage.cache_hit_rate.unwrap() - 334.0 / 460.0).abs() < 1e-9);
    assert_eq!(report.tool_calls, 3);
    assert_eq!(report.tool_successes, 3);
    assert_eq!(report.compactions, 0);
    assert_eq!(report.tool_results_pruned, 0);
    let kinds = event_kinds(&events);
    for expected in [
        "verification.passed",
        "response.completed",
        "tool.started",
        "tool.completed",
        "state.updated",
        "run.completed",
    ] {
        assert!(
            kinds.iter().any(|k| k == expected),
            "missing event {expected}"
        );
    }
}

#[test]
fn large_tool_result_is_pruned_and_epoch_rolls_over_before_overflow() {
    let task = "Read big.txt and summarize the key finding.";
    // Measure the exact initial prompt with the real tool registry, then pick
    // a context budget that fits initially but cannot fit the first tool result.
    let probe_tmp = tempfile::tempdir().unwrap();
    let probe_cfg = test_config("http://127.0.0.1:1/v1", 3);
    let probe = Harness::from_config(probe_cfg, probe_tmp.path(), None).unwrap();
    let schemas = probe.tools.schemas();
    let estimates = estimate_message_tokens(
        &[
            ChatMessage::system(system_prompt()),
            ChatMessage::user(build_context_frame(&Capsule::new(task), 1, 1, &[], &[])),
            ChatMessage::user(task),
        ],
        &schemas,
    );
    drop(probe);
    let server = spawn_fake(vec![
        tool_response(
            &[("read_file", r#"{"path":"big.txt","max_chars":10000}"#)],
            None,
            None,
        ),
        final_response("The key finding is 42.", Some(usage(120, 10, None, None))),
    ]);
    let mut cfg = test_config(&server.base_url, 3);
    let reserve = 256usize;
    let input_limit = estimates + 80;
    cfg.harness.max_context_tokens = input_limit + reserve;
    cfg.harness.reserve_output_tokens = reserve;
    cfg.harness.max_output_tokens = 256;
    cfg.harness.max_tool_result_chars = 600;
    let tmp = tempfile::tempdir().unwrap();
    let big: String = (0..400)
        .map(|i| format!("finding line {i:03}: {}", "abcdefghij"))
        .collect::<Vec<_>>()
        .join("\n");
    std::fs::write(tmp.path().join("big.txt"), &big).unwrap();
    let (mut h, events) = make_harness(cfg, tmp.path());
    let outcome = h
        .run(None, Some(task), &RunOptions::default())
        .expect("run");
    assert_eq!(outcome.status, "completed", "{:?}", outcome.error);
    let requests = server.requests.lock().unwrap().clone();
    assert_eq!(requests.len(), 2);
    assert_eq!(requests[0]["messages"].as_array().unwrap().len(), 3);
    let second_messages = requests[1]["messages"].as_array().unwrap();
    assert_eq!(
        second_messages.len(),
        2,
        "rollover replaces the live epoch with a single checkpoint"
    );
    let frame = second_messages[1]["content"].as_str().unwrap();
    assert!(frame.contains("epoch=\"2\""));
    assert!(frame.contains("big.txt"));
    assert!(frame.contains("Read big.txt and summarize the key finding."));
    assert!(
        !frame.contains("finding line 200:"),
        "full history is not resent after rollover"
    );
    let report = h.report(&outcome.session_id).unwrap();
    assert_eq!(report.usage.responses, 2);
    assert_eq!(report.usage.responses_missing_prompt_tokens, 1);
    assert_eq!(report.usage.prompt_tokens_reported, 120);
    assert_eq!(report.usage.responses_with_cache_hit_field, 0);
    assert_eq!(
        report.usage.cache_hit_rate, None,
        "absent cache field must not become 0%"
    );
    assert!(report.usage.estimated_prompt_tokens_for_unreported > 0);
    assert_eq!(report.tool_results_pruned, 1);
    assert_eq!(report.checkpoints, 2);
    assert_eq!(report.compactions, 1);
    assert!(event_kinds(&events)
        .iter()
        .any(|k| k == "context.compacted"));
    let old_result = h
        .store
        .search_history(&outcome.session_id, "finding line 020", 5, 160)
        .unwrap();
    assert!(
        !old_result.is_empty(),
        "pruned output is still searchable in full local history"
    );
}

#[test]
fn resume_finishes_an_interrupted_side_effecting_call_without_reexecuting_it() {
    let server = spawn_fake(vec![final_response(
        "I found an interrupted write notice and did not retry it.",
        Some(usage(90, 12, None, None)),
    )]);
    let tmp = tempfile::tempdir().unwrap();
    let cfg = test_config(&server.base_url, 4);
    let (mut h, _events) = make_harness(cfg, tmp.path());
    let task = "Write danger.txt";
    let mut s = h
        .store
        .create_session(
            h.workspace.to_str().unwrap(),
            "interrupted-write",
            &Capsule::new(task),
            None,
        )
        .unwrap();
    s.epoch = 1;
    let frame = build_context_frame(&s.capsule, 1, 1, &[], &[]);
    h.store
        .append_context_message(
            &mut s,
            1,
            "checkpoint",
            &ChatMessage::user(frame),
            None,
            &json!({"initial": true}),
        )
        .unwrap();
    h.store
        .append_context_message(
            &mut s,
            1,
            "user",
            &ChatMessage::user(task),
            None,
            &json!({}),
        )
        .unwrap();
    let args = json!({"path":"danger.txt","content":"MUST NOT BE WRITTEN"}).to_string();
    let call = ToolCall {
        id: "call_3_0".into(),
        kind: "function".into(),
        function: FunctionCall {
            name: "write_file".into(),
            arguments: args.clone(),
        },
    };
    h.store
        .append_context_message(
            &mut s,
            1,
            "assistant_tool_call",
            &ChatMessage::assistant_tool_calls(None, vec![call], Some("planning the write".into())),
            None,
            &json!({}),
        )
        .unwrap();
    s.pending_state = PENDING_AWAITING_TOOLS.into();
    s.status = SessionStatus::Paused;
    h.store.save_session(&s).unwrap();
    // Simulate a crash after the journal marked the side-effecting call running
    // but before its result was durably recorded or appended to context.
    h.store
        .begin_tool_execution(&s.id, "call_3_0", "write_file", &args, true)
        .unwrap();
    assert_eq!(h.store.mark_tool_running(&s.id, "call_3_0").unwrap(), 1);
    assert!(h.doctor(&s.id).unwrap().healthy);

    let outcome = h
        .run(Some(&s.id), None, &RunOptions::default())
        .expect("resume");
    assert_eq!(outcome.status, "completed", "{:?}", outcome.error);
    assert_eq!(outcome.tool_calls, 1);
    assert!(
        !tmp.path().join("danger.txt").exists(),
        "uncertain write must not be re-executed"
    );
    let requests = server.requests.lock().unwrap().clone();
    assert_eq!(requests.len(), 1);
    let msgs = requests[0]["messages"].as_array().unwrap();
    let tool_notice = msgs
        .iter()
        .find(|m| m["role"] == "tool")
        .expect("interrupted tool result");
    assert!(tool_notice["content"].as_str().unwrap().contains("UNKNOWN"));
    assert!(
        msgs.iter().any(|m| m["role"] == "user"
            && m["content"]
                .as_str()
                .unwrap_or("")
                .contains("full=\"true\"")),
        "resume injects a full authoritative capsule snapshot"
    );
    let report = h.report(&s.id).unwrap();
    assert_eq!(report.tool_calls, 1);
    assert_eq!(report.tool_interrupted, 1);
    assert_eq!(report.tool_successes, 0);
}

#[test]
fn repetition_loop_is_detected_then_salvage_forks_searchable_healthy_child() {
    let server = spawn_fake(vec![
        tool_response(
            &[("read_file", r#"{"path":"data.txt"}"#)],
            None,
            Some(usage(50, 5, None, None)),
        ),
        tool_response(
            &[("read_file", r#"{"path":"data.txt"}"#)],
            None,
            Some(usage(60, 5, None, None)),
        ),
        tool_response(
            &[("read_file", r#"{"path":"data.txt"}"#)],
            None,
            Some(usage(70, 5, None, None)),
        ),
        final_response(
            "Recovered after salvage and checked data.txt.",
            Some(usage(80, 10, None, None)),
        ),
    ]);
    let tmp = tempfile::tempdir().unwrap();
    std::fs::write(tmp.path().join("data.txt"), "key data line for recovery\n").unwrap();
    let cfg = test_config(&server.base_url, 8);
    let (mut h, _) = make_harness(cfg, tmp.path());
    let poisoned = h
        .run(
            None,
            Some("Read data.txt and continue."),
            &RunOptions::default(),
        )
        .expect("run returns poisoned outcome, not an application error");
    assert_eq!(poisoned.status, "poisoned");
    assert_eq!(poisoned.stop_reason.as_deref(), Some("poison_detected"));
    assert!(poisoned
        .error
        .as_deref()
        .unwrap_or("")
        .contains("repetition_loop"));
    assert_eq!(
        server.requests.lock().unwrap().len(),
        3,
        "must stop before a fourth identical call"
    );
    let old_id = poisoned.session_id.clone();
    assert_eq!(
        h.store.get_session(&old_id).unwrap().status,
        SessionStatus::Poisoned
    );
    let doc = h.doctor(&old_id).unwrap();
    assert!(doc.poisoned);
    assert!(doc
        .critical_codes()
        .contains(&"repetition_loop".to_string()));
    assert_eq!(doc.last_valid_capsule_revision, Some(1));

    let salvaged = h.salvage(&old_id).expect("salvage");
    assert_eq!(salvaged.from_session, old_id);
    assert_ne!(salvaged.session_id, old_id);
    assert!(salvaged.history_copied >= 6);
    let old = h.store.get_session(&old_id).unwrap();
    assert!(old.quarantined);
    assert_eq!(old.status, SessionStatus::Salvaged);
    assert_eq!(
        old.salvaged_to.as_deref(),
        Some(salvaged.session_id.as_str())
    );
    let child = h.store.get_session(&salvaged.session_id).unwrap();
    assert_eq!(child.parent_id.as_deref(), Some(old_id.as_str()));
    assert_eq!(child.pending_state, PENDING_AWAITING_MODEL);
    assert!(child.epoch == 1);
    assert!(child
        .capsule
        .decisions
        .iter()
        .any(|d| d.contains("Salvaged from session")));
    assert!(child
        .capsule
        .current_step
        .contains("verify workspace state"));
    let child_context = h.store.load_context(&child.id, child.epoch).unwrap();
    assert_eq!(
        child_context.len(),
        1,
        "poisoned transcript is dropped from live context"
    );
    assert!(h.doctor(&child.id).unwrap().healthy);
    let history_hits = h
        .store
        .search_history(&child.id, "key data line", 5, 160)
        .unwrap();
    assert!(
        !history_hits.is_empty(),
        "old history remains locally searchable in the child"
    );

    // The healthy child resumes from its capsule + saved working set, not the loop.
    let resumed = h
        .run(Some(&child.id), None, &RunOptions::default())
        .expect("resume child");
    assert_eq!(resumed.status, "completed", "{:?}", resumed.error);
    assert_eq!(resumed.session_id, child.id);
    assert_eq!(
        resumed.final_text.as_deref(),
        Some("Recovered after salvage and checked data.txt.")
    );
    let requests = server.requests.lock().unwrap().clone();
    assert_eq!(requests.len(), 4);
    let anchor = requests[3]["messages"].as_array().unwrap();
    assert_eq!(
        anchor.len(),
        3,
        "system + compact checkpoint + full state snapshot"
    );
    assert!(anchor[1]["content"].as_str().unwrap().contains("data.txt"));
    assert!(
        !anchor[1]["content"]
            .as_str()
            .unwrap()
            .contains("key data line for recovery\n"),
        "old outputs are not resent in full"
    );
    let child_report = h.report(&child.id).unwrap();
    assert_eq!(
        child_report.tool_calls, 0,
        "child did not inherit old tool executions in its live loop"
    );
    assert!(child_report.parent_id.as_deref() == Some(old_id.as_str()));
    assert!(
        h.store
            .search_history(&old_id, "key data line", 5, 160)
            .unwrap()
            .len()
            > 0
    );
}

#[test]
fn long_run_verification_failure_blocks_every_model_call() {
    let server = spawn_fake(vec![final_response(
        "SHOULD NOT BE CALLED",
        Some(usage(10, 1, None, None)),
    )]);
    let tmp = tempfile::tempdir().unwrap();
    let mut cfg = test_config(&server.base_url, 5);
    cfg.verification.long_run_threshold = 3;
    cfg.verification.commands = vec!["exit 7".into()];
    let (mut h, events) = make_harness(cfg, tmp.path());
    let err = h
        .run(
            None,
            Some("This run should be stopped by verification."),
            &RunOptions::default(),
        )
        .expect_err("verification must fail closed");
    match err {
        HarnessError::Verification(report) => {
            assert!(!report.passed);
            assert!(report.long_run);
            assert!(report
                .checks
                .iter()
                .any(|c| c.name == "verification_commands" && !c.passed));
        }
        other => panic!("unexpected error: {other:?}"),
    }
    assert!(
        server.requests.lock().unwrap().is_empty(),
        "no HTTP request may be sent before verification passes"
    );
    let kinds = event_kinds(&events);
    assert!(kinds.iter().any(|k| k == "verification.failed"));
    assert!(kinds.iter().any(|k| k == "run.failed"));
    assert!(!kinds.iter().any(|k| k == "response.completed"));
    let session = h
        .store
        .latest_session()
        .unwrap()
        .expect("session remains inspectable");
    assert_eq!(session.status, SessionStatus::Paused);
    assert_eq!(session.pending_state, PENDING_AWAITING_MODEL);
    assert!(h
        .store
        .record_verification(
            &session.id,
            "manual-check",
            "test",
            true,
            &json!({"ok": true})
        )
        .is_ok());
}

#[test]
fn provider_failure_is_resumable_and_reports_missing_usage_honestly() {
    let server = spawn_fake(vec![]); // first request gets HTTP 500, no response body usage
    let tmp = tempfile::tempdir().unwrap();
    let mut cfg = test_config(&server.base_url, 3);
    cfg.routes[0].quota.requests_per_minute = Some(100);
    let (mut h, events) = make_harness(cfg, tmp.path());
    let outcome = h
        .run(None, Some("Hello"), &RunOptions::default())
        .expect("runtime failure is a domain outcome");
    assert_eq!(outcome.status, "failed");
    assert_eq!(outcome.stop_reason.as_deref(), Some("provider_error"));
    assert_eq!(server.requests.lock().unwrap().len(), 1);
    let session = h.store.get_session(&outcome.session_id).unwrap();
    assert_eq!(session.status, SessionStatus::Failed);
    assert_eq!(session.pending_state, PENDING_AWAITING_MODEL);
    assert!(session.last_error.is_some());
    let report = h.report(&session.id).unwrap();
    assert_eq!(report.usage.responses, 0);
    assert_eq!(report.usage.cache_hit_rate, None);
    let kinds = event_kinds(&events);
    assert!(kinds.iter().any(|k| k == "provider.error"));
    assert!(kinds.iter().any(|k| k == "run.failed"));
    assert!(!kinds.iter().any(|k| k == "run.completed"));
}
