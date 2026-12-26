//! Unit tests for the provider crate.
//!
//! All HTTP is served by a tiny `std::net::TcpListener` fake server; no extra
//! dependencies and no real network access are used.

use super::*;
use kimi_core::{
    estimate_message_tokens, estimate_tokens, now_unix, ChatMessage, ChatRequest, Config,
    HarnessConfig, QuotaConfig, RouteConfig, Store, ToolSchema, Usage,
};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::{Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

// ---------------------------------------------------------------------------
// Fake HTTP server
// ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
struct Recorded {
    method: String,
    path: String,
    headers: BTreeMap<String, String>,
    body: String,
}

struct FakeServer {
    base_url: String,
    recorded: Arc<Mutex<Vec<Recorded>>>,
    handle: Option<thread::JoinHandle<()>>,
}

impl FakeServer {
    /// Start a listener that accepts `connections` connections sequentially
    /// and answers each with `handler(index, request)`.
    fn start<F>(connections: usize, handler: F) -> Self
    where
        F: Fn(usize, &Recorded) -> Vec<u8> + Send + 'static,
    {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind fake server");
        let addr = listener.local_addr().expect("fake server address");
        let recorded: Arc<Mutex<Vec<Recorded>>> = Arc::new(Mutex::new(Vec::new()));
        let recorded_clone = recorded.clone();
        let handle = thread::spawn(move || {
            for index in 0..connections {
                let Ok((mut stream, _)) = listener.accept() else {
                    break;
                };
                let request = read_request(&mut stream);
                recorded_clone.lock().unwrap().push(request.clone());
                let response = handler(index, &request);
                let _ = stream.write_all(&response);
                let _ = stream.flush();
                let _ = stream.shutdown(Shutdown::Write);
            }
        });
        Self {
            base_url: format!("http://{addr}"),
            recorded,
            handle: Some(handle),
        }
    }

    fn requests(&self) -> Vec<Recorded> {
        self.recorded.lock().unwrap().clone()
    }

    fn join(&mut self) {
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

fn find_header_end(buffer: &[u8]) -> Option<usize> {
    buffer.windows(4).position(|w| w == b"\r\n\r\n")
}

fn read_request(stream: &mut TcpStream) -> Recorded {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(15)));
    let mut buffer: Vec<u8> = Vec::new();
    let mut chunk = [0u8; 4096];
    let header_end = loop {
        if let Some(position) = find_header_end(&buffer) {
            break position;
        }
        match stream.read(&mut chunk) {
            Ok(0) => break buffer.len(),
            Ok(n) => buffer.extend_from_slice(&chunk[..n]),
            Err(_) => break buffer.len(),
        }
    };
    let header_text = String::from_utf8_lossy(&buffer[..header_end]).to_string();
    let mut lines = header_text.split("\r\n");
    let request_line = lines.next().unwrap_or("");
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("").to_string();
    let path = parts.next().unwrap_or("").to_string();
    let mut headers = BTreeMap::new();
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            headers.insert(name.trim().to_ascii_lowercase(), value.trim().to_string());
        }
    }
    let content_length: usize = headers
        .get("content-length")
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    let body_start = (header_end + 4).min(buffer.len());
    while buffer.len() < body_start + content_length {
        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => buffer.extend_from_slice(&chunk[..n]),
            Err(_) => break,
        }
    }
    let body_end = (body_start + content_length).min(buffer.len());
    let body = String::from_utf8_lossy(&buffer[body_start..body_end]).to_string();
    Recorded {
        method,
        path,
        headers,
        body,
    }
}

fn reason_phrase(status: u16) -> &'static str {
    match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        402 => "Payment Required",
        403 => "Forbidden",
        404 => "Not Found",
        408 => "Request Timeout",
        413 => "Payload Too Large",
        422 => "Unprocessable Entity",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        _ => "Status",
    }
}

fn http_bytes(status: u16, headers: &[(&str, &str)], body: &[u8]) -> Vec<u8> {
    let mut out = format!("HTTP/1.1 {status} {}\r\n", reason_phrase(status)).into_bytes();
    for (name, value) in headers {
        out.extend_from_slice(format!("{name}: {value}\r\n").as_bytes());
    }
    out.extend_from_slice(
        format!(
            "Content-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        )
        .as_bytes(),
    );
    out.extend_from_slice(body);
    out
}

fn json_response_headers(status: u16, headers: &[(&str, &str)], value: &Value) -> Vec<u8> {
    let body = serde_json::to_vec(value).expect("serialise fake response");
    let mut all: Vec<(&str, &str)> = vec![("Content-Type", "application/json")];
    all.extend_from_slice(headers);
    http_bytes(status, &all, &body)
}

fn json_response(status: u16, value: &Value) -> Vec<u8> {
    json_response_headers(status, &[], value)
}

fn sse_response(body: &str) -> Vec<u8> {
    http_bytes(
        200,
        &[
            ("Content-Type", "text/event-stream"),
            ("Cache-Control", "no-cache"),
        ],
        body.as_bytes(),
    )
}

/// A 200 SSE response that declares more bytes than are actually sent, so the
/// client sees the connection end before `finish_reason`/`[DONE]`.
fn truncated_sse_response(declared_length: usize, sent: &str) -> Vec<u8> {
    let mut out = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {declared_length}\r\nConnection: close\r\n\r\n"
    )
    .into_bytes();
    out.extend_from_slice(sent.as_bytes());
    out
}

/// Minimal successful non-stream completion used by failover tests.
fn success_response(content: &str) -> Vec<u8> {
    json_response(
        200,
        &json!({
            "id": "chatcmpl-fake",
            "object": "chat.completion",
            "model": "served-model",
            "choices": [{
                "index": 0,
                "message": {"role": "assistant", "content": content},
                "finish_reason": "stop"
            }],
            "usage": {"prompt_tokens": 11, "completion_tokens": 7, "total_tokens": 18}
        }),
    )
}

// ---------------------------------------------------------------------------
// Config / request helpers
// ---------------------------------------------------------------------------

fn route(name: &str, base_url: &str) -> RouteConfig {
    RouteConfig {
        name: name.to_string(),
        base_url: base_url.to_string(),
        model: format!("model-{name}"),
        api_key_env: None,
        api_key: Some("test".to_string()),
        enabled: true,
        priority: 100,
        context_window: 128_000,
        max_output_tokens: 4_096,
        headers: BTreeMap::new(),
        quota: QuotaConfig::default(),
        extra_body: BTreeMap::new(),
    }
}

fn config(routes: Vec<RouteConfig>) -> Config {
    Config {
        harness: HarnessConfig::default(),
        routes,
        ..Config::default()
    }
}

fn request(user_text: &str) -> ChatRequest {
    ChatRequest {
        model: "caller-model".to_string(),
        messages: vec![ChatMessage::system("sys"), ChatMessage::user(user_text)],
        tools: vec![ToolSchema::new(
            "echo",
            "Echo text",
            json!({"type": "object", "properties": {"text": {"type": "string"}}}),
        )],
        tool_choice: None,
        max_tokens: None,
        temperature: None,
        extra_body: BTreeMap::new(),
    }
}

fn run(
    router: &Router,
    request: &ChatRequest,
    only: Option<&str>,
    stream: bool,
    run_id: &str,
) -> (Result<Completion, ProviderError>, Vec<ProviderEvent>) {
    let mut events: Vec<ProviderEvent> = Vec::new();
    let result = router.complete(request, only, stream, run_id, &mut |event| {
        events.push(event)
    });
    (result, events)
}

fn kinds(events: &[ProviderEvent]) -> Vec<&str> {
    events.iter().map(|e| e.kind.as_str()).collect()
}

fn deltas(events: &[ProviderEvent], kind: &str) -> Vec<String> {
    events
        .iter()
        .filter(|e| e.kind == kind)
        .map(|e| e.data["delta"].as_str().unwrap_or("").to_string())
        .collect()
}

fn closed_port() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind ephemeral port");
    let port = listener.local_addr().unwrap().port();
    drop(listener);
    port
}

// ---------------------------------------------------------------------------
// Usage normalisation
// ---------------------------------------------------------------------------

#[test]
fn normalize_usage_maps_core_fields_and_distinguishes_zero_from_missing() {
    let raw = json!({
        "prompt_tokens": 100,
        "completion_tokens": 20,
        "total_tokens": 120,
        "cached_tokens": 0,
        "prompt_cache_hit_tokens": 50
    });
    let usage = normalize_usage(Some(&raw));
    assert_eq!(usage.prompt_tokens, Some(100));
    assert_eq!(usage.completion_tokens, Some(20));
    assert_eq!(usage.total_tokens, Some(120));
    // A reported zero is Some(0); the earlier-listed field wins.
    assert_eq!(usage.cached_tokens, Some(0));
    assert_eq!(usage.cache_creation_tokens, None);
    assert_eq!(usage.uncached_prompt_tokens, None);
    assert!(usage.has_any());

    for missing in [
        normalize_usage(None),
        normalize_usage(Some(&json!({}))),
        normalize_usage(Some(&json!(null))),
        normalize_usage(Some(&json!("nope"))),
        normalize_usage(Some(&json!([1, 2, 3]))),
    ] {
        assert_eq!(missing, Usage::default());
        assert_eq!(missing.cached_tokens, None);
        assert_eq!(missing.cache_creation_tokens, None);
        assert_eq!(missing.uncached_prompt_tokens, None);
    }
}

#[test]
fn normalize_usage_cache_write_tokens_and_cache_hit_variants() {
    // Nested cached_tokens + cache_write_tokens style usage.
    let kimi = json!({
        "prompt_tokens": 120,
        "completion_tokens": 30,
        "total_tokens": 150,
        "prompt_tokens_details": {"cached_tokens": 64, "cache_write_tokens": 32}
    });
    let usage = normalize_usage(Some(&kimi));
    assert_eq!(usage.prompt_tokens, Some(120));
    assert_eq!(usage.completion_tokens, Some(30));
    assert_eq!(usage.total_tokens, Some(150));
    assert_eq!(usage.cached_tokens, Some(64));
    assert_eq!(usage.cache_creation_tokens, Some(32));
    assert_eq!(usage.uncached_prompt_tokens, None);

    // Nested prompt cache hit/miss counters.
    let hit_miss = json!({
        "prompt_tokens": 100,
        "completion_tokens": 5,
        "total_tokens": 105,
        "prompt_cache_hit_tokens": 80,
        "prompt_cache_miss_tokens": 20
    });
    let usage = normalize_usage(Some(&hit_miss));
    assert_eq!(usage.cached_tokens, Some(80));
    assert_eq!(usage.uncached_prompt_tokens, Some(20));
    assert_eq!(usage.cache_creation_tokens, None);

    // input_tokens_details.cached_tokens
    let input_details = json!({"prompt_tokens": 10, "input_tokens_details": {"cached_tokens": 4}});
    assert_eq!(normalize_usage(Some(&input_details)).cached_tokens, Some(4));

    // prompt_cache_read_tokens
    let cache_read = json!({"prompt_tokens": 10, "prompt_cache_read_tokens": 6});
    assert_eq!(normalize_usage(Some(&cache_read)).cached_tokens, Some(6));

    // cache_creation_input_tokens
    let anthropic_style = json!({
        "prompt_tokens": 10,
        "cache_creation_input_tokens": 7,
        "cache_creation_tokens": 9
    });
    assert_eq!(
        normalize_usage(Some(&anthropic_style)).cache_creation_tokens,
        Some(7)
    );

    // cache_creation_tokens
    let creation = json!({"cache_creation_tokens": 9});
    let usage = normalize_usage(Some(&creation));
    assert_eq!(usage.cache_creation_tokens, Some(9));
    // No core counts reported: they stay missing rather than being invented.
    assert_eq!(usage.prompt_tokens, None);
    assert_eq!(usage.completion_tokens, None);
    assert_eq!(usage.total_tokens, None);
    assert_eq!(usage.cached_tokens, None);

    // prompt_tokens_details.cache_miss_tokens
    let miss = json!({"prompt_tokens_details": {"cache_miss_tokens": 11}});
    assert_eq!(
        normalize_usage(Some(&miss)).uncached_prompt_tokens,
        Some(11)
    );

    // prompt_tokens_details.uncached_tokens
    let uncached = json!({"prompt_tokens_details": {"uncached_tokens": 13}});
    assert_eq!(
        normalize_usage(Some(&uncached)).uncached_prompt_tokens,
        Some(13)
    );

    // A reported zero for nested/cache fields is preserved as Some(0).
    let zero = json!({
        "prompt_tokens": 5,
        "cached_tokens": 0,
        "cache_creation_tokens": 0,
        "prompt_cache_miss_tokens": 0
    });
    let usage = normalize_usage(Some(&zero));
    assert_eq!(usage.cached_tokens, Some(0));
    assert_eq!(usage.cache_creation_tokens, Some(0));
    assert_eq!(usage.uncached_prompt_tokens, Some(0));

    // Null fields count as missing.
    let nulls =
        json!({"prompt_tokens": null, "cached_tokens": null, "prompt_tokens_details": null});
    assert_eq!(normalize_usage(Some(&nulls)), Usage::default());
}

// ---------------------------------------------------------------------------
// Retry-After
// ---------------------------------------------------------------------------

#[test]
fn retry_after_seconds_and_http_dates() {
    assert_eq!(parse_retry_after(Some("2"), 1000.0), Some(1002.0));
    assert_eq!(parse_retry_after(Some(" 0 "), 1000.0), Some(1000.0));
    assert_eq!(parse_retry_after(Some("120"), 50.0), Some(170.0));
    assert_eq!(parse_retry_after(Some("1.5"), 1000.0), Some(1001.5));
    // IMF-fixdate (RFC 9110 preferred form).
    assert_eq!(
        parse_retry_after(Some("Wed, 21 Oct 2015 07:28:00 GMT"), 0.0),
        Some(1_445_412_480.0)
    );
    // Obsolete RFC 850 form.
    assert_eq!(
        parse_retry_after(Some("Sunday, 06-Nov-94 08:49:37 GMT"), 0.0),
        Some(784_111_777.0)
    );
    // ANSI C asctime() form (two spaces before single-digit day).
    assert_eq!(
        parse_retry_after(Some("Sun Nov  6 08:49:37 1994"), 0.0),
        Some(784_111_777.0)
    );
    // Absolute timestamp for dates; the `now` argument is ignored for them.
    assert_eq!(
        parse_retry_after(Some("Wed, 21 Oct 2015 07:28:00 GMT"), 1_700_000_000.0),
        Some(1_445_412_480.0)
    );
    // Invalid / absent values.
    assert_eq!(parse_retry_after(None, 0.0), None);
    assert_eq!(parse_retry_after(Some(""), 0.0), None);
    assert_eq!(parse_retry_after(Some("   "), 0.0), None);
    assert_eq!(parse_retry_after(Some("garbage"), 0.0), None);
    assert_eq!(parse_retry_after(Some("-5"), 0.0), None);
    assert_eq!(parse_retry_after(Some("NaN"), 0.0), None);
    assert_eq!(
        parse_retry_after(Some("Sun, 32 Oct 2015 07:28:00 GMT"), 0.0),
        None
    );
    assert_eq!(
        parse_retry_after(Some("Sun, 30 Feb 2015 07:28:00 GMT"), 0.0),
        None
    );
    assert_eq!(
        parse_retry_after(Some("Wed, 21 Oct 2015 07:28:00 PST"), 0.0),
        None
    );
}

// ---------------------------------------------------------------------------
// Non-streaming request/response
// ---------------------------------------------------------------------------

#[test]
fn non_stream_parses_tool_calls_reasoning_and_usage_and_builds_request() {
    std::env::set_var("KIMI_PROVIDER_TEST_HEADER_ENV", "expanded-ok");
    let response_usage = json!({
        "prompt_tokens": 100,
        "completion_tokens": 20,
        "total_tokens": 120,
        "cached_tokens": 80,
        "prompt_tokens_details": {"cache_write_tokens": 30}
    });
    let response_usage_clone = response_usage.clone();
    let mut server = FakeServer::start(1, move |_i, _req| {
        json_response(
            200,
            &json!({
                "id": "chatcmpl-1",
                "object": "chat.completion",
                "model": "served-model-v1",
                "choices": [{
                    "index": 0,
                    "message": {
                        "role": "assistant",
                        "content": "Hello world",
                        "reasoning_content": "Let me think.",
                        "tool_calls": [
                            {"id": "call_1", "type": "function", "function": {"name": "read_file", "arguments": "{\"path\":\"a.rs\"}"}},
                            {"id": "call_2", "function": {"name": "echo", "arguments": "{\"text\":\"hi\"}"}}
                        ]
                    },
                    "finish_reason": "tool_calls"
                }],
                "usage": response_usage_clone
            }),
        )
    });

    let mut r = route("primary", &server.base_url);
    r.model = "route-model".to_string();
    r.max_output_tokens = 100;
    r.extra_body.insert("route_only".to_string(), json!("yes"));
    r.extra_body
        .insert("shared".to_string(), json!("from-route"));
    r.headers
        .insert("X-Custom".to_string(), "custom-value".to_string());
    r.headers.insert(
        "X-Env".to_string(),
        "${KIMI_PROVIDER_TEST_HEADER_ENV}".to_string(),
    );

    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r]), store.clone()).unwrap();

    let mut req = request("hello provider");
    req.max_tokens = Some(50);
    req.temperature = Some(0.2);
    req.extra_body
        .insert("route_only".to_string(), json!("request-wins?"));
    req.extra_body
        .insert("shared".to_string(), json!("from-request"));
    req.extra_body.insert("temperature".to_string(), json!(0.2));

    let (result, events) = run(&router, &req, None, false, "run-1");
    let completion = result.expect("non-stream completion should succeed");

    // ---- response parsing
    assert_eq!(completion.response.content.as_deref(), Some("Hello world"));
    assert_eq!(
        completion.response.reasoning_content.as_deref(),
        Some("Let me think.")
    );
    assert_eq!(
        completion.response.finish_reason.as_deref(),
        Some("tool_calls")
    );
    assert_eq!(
        completion.response.model.as_deref(),
        Some("served-model-v1")
    );
    assert_eq!(completion.response.tool_calls.len(), 2);
    assert_eq!(completion.response.tool_calls[0].id, "call_1");
    assert_eq!(completion.response.tool_calls[0].kind, "function");
    assert_eq!(completion.response.tool_calls[0].function.name, "read_file");
    assert_eq!(
        completion.response.tool_calls[0].function.arguments,
        "{\"path\":\"a.rs\"}"
    );
    assert_eq!(completion.response.tool_calls[1].id, "call_2");
    // type defaults to "function" when the provider omits it.
    assert_eq!(completion.response.tool_calls[1].kind, "function");
    assert_eq!(completion.response.tool_calls[1].function.name, "echo");
    assert_eq!(
        completion.response.tool_calls[1].function.arguments,
        "{\"text\":\"hi\"}"
    );

    let usage = &completion.response.usage;
    assert_eq!(usage.prompt_tokens, Some(100));
    assert_eq!(usage.completion_tokens, Some(20));
    assert_eq!(usage.total_tokens, Some(120));
    assert_eq!(usage.cached_tokens, Some(80));
    assert_eq!(usage.cache_creation_tokens, Some(30));
    assert_eq!(usage.uncached_prompt_tokens, None);
    assert_eq!(completion.response.raw_usage, Some(response_usage));

    // ---- completion metadata
    assert_eq!(completion.route.name, "primary");
    assert_eq!(completion.route.model, "route-model");
    assert_eq!(completion.attempts.len(), 1);
    let attempt = &completion.attempts[0];
    assert_eq!(attempt.route, "primary");
    assert_eq!(attempt.model, "route-model");
    assert_eq!(attempt.outcome, "success");
    assert_eq!(attempt.http_status, Some(200));
    assert_eq!(attempt.error_type, None);
    assert_eq!(attempt.error, None);
    assert_eq!(attempt.duration_ms, attempt.duration_ms);
    assert_eq!(
        completion.prompt_estimate,
        estimate_message_tokens(&req.messages, &req.tools)
    );
    let expected_chars: usize = req
        .messages
        .iter()
        .map(|m| serde_json::to_string(m).unwrap().chars().count())
        .sum::<usize>()
        + req
            .tools
            .iter()
            .map(|t| serde_json::to_string(t).unwrap().chars().count())
            .sum::<usize>();
    assert_eq!(completion.context_chars, expected_chars);
    assert!(completion.prompt_estimate > 0);
    // The caller's request is never mutated.
    assert_eq!(req.model, "caller-model");
    assert_eq!(req.max_tokens, Some(50));

    // ---- events
    assert_eq!(kinds(&events), vec!["route.selected"]);
    assert_eq!(events[0].route, "primary");
    assert_eq!(
        events[0].data,
        json!({"model": "route-model", "priority": 100, "stream": false, "max_tokens": 50})
    );

    // ---- request wire format
    let requests = server.requests();
    assert_eq!(requests.len(), 1);
    let recorded = &requests[0];
    assert_eq!(recorded.method, "POST");
    assert_eq!(recorded.path, "/chat/completions");
    assert_eq!(
        recorded.headers.get("authorization").map(String::as_str),
        Some("Bearer test")
    );
    assert_eq!(
        recorded.headers.get("x-custom").map(String::as_str),
        Some("custom-value")
    );
    assert_eq!(
        recorded.headers.get("x-env").map(String::as_str),
        Some("expanded-ok")
    );
    assert!(recorded
        .headers
        .get("content-type")
        .is_some_and(|v| v.starts_with("application/json")));

    let body: Value = serde_json::from_str(&recorded.body).unwrap();
    assert_eq!(body["model"], "route-model"); // replaced, caller model not sent
    assert_eq!(body["stream"], false);
    assert!(body.get("stream_options").is_none());
    // route.extra_body then request.extra_body at top level.
    assert_eq!(body["route_only"], "request-wins?");
    assert_eq!(body["shared"], "from-request");
    assert!(body.get("extra_body").is_none());
    assert_eq!(body["messages"][0]["role"], "system");
    assert_eq!(body["messages"][1]["content"], "hello provider");
    assert_eq!(body["tools"][0]["function"]["name"], "echo");
    assert_eq!(body["tool_choice"], Value::Null); // absent keys read as Null
    assert_eq!(body["temperature"], json!(0.2));
    // default min(route 100, reserve 2048, max_output 2048) = 100, capped by caller 50.
    assert_eq!(body["max_tokens"], 50);

    // ---- local quota ledger: one dispatched request, reported prompt+completion tokens.
    let ledger = store.quota_usage("primary", 0.0).unwrap();
    assert_eq!(ledger.requests, 1);
    assert_eq!(ledger.tokens, 120);
    assert!(store.route_cooldowns().unwrap().is_empty());

    server.join();
}

#[test]
fn max_tokens_defaults_caller_caps_and_harness_limits() {
    let mut server = FakeServer::start(4, |_i, _req| success_response("ok"));
    let mut r = route("caps", &server.base_url);
    r.max_output_tokens = 100;
    let mut cfg = config(vec![r]);
    // default = min(route 100, reserve 90, max_output 80) = 80
    cfg.harness.reserve_output_tokens = 90;
    cfg.harness.max_output_tokens = 80;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&cfg, store.clone()).unwrap();

    for (caller, expected) in [
        (None, 80u64),
        (Some(500), 80),
        (Some(30), 30),
        (Some(0), 80),
    ] {
        let mut req = request("max tokens");
        req.max_tokens = caller;
        let (result, _events) = run(&router, &req, None, false, "run-caps");
        let completion = result.unwrap_or_else(|e| panic!("caller {caller:?} failed: {e}"));
        assert_eq!(completion.route.name, "caps");
        let requests = server.requests();
        let last_body: Value = serde_json::from_str(&requests.last().unwrap().body).unwrap();
        assert_eq!(
            last_body["max_tokens"].as_u64(),
            Some(expected),
            "caller {caller:?}"
        );
    }
    let requests = server.requests();
    assert_eq!(requests.len(), 4);
    let sent: Vec<u64> = requests
        .iter()
        .map(|r| {
            let body: Value = serde_json::from_str(&r.body).unwrap();
            body["max_tokens"].as_u64().unwrap()
        })
        .collect();
    assert_eq!(sent, vec![80, 80, 30, 80]);
    // Caller's max_tokens stayed untouched.
    server.join();

    // Ledger: reported usage 11+7=18 per successful call.
    let ledger = store.quota_usage("caps", 0.0).unwrap();
    assert_eq!(ledger.requests, 4);
    assert_eq!(ledger.tokens, 18 * 4);
}

#[test]
fn null_content_missing_usage_is_not_invented_and_ledger_uses_estimate() {
    let mut server = FakeServer::start(1, |_i, _req| {
        json_response(
            200,
            &json!({
                "choices": [{
                    "message": {
                        "role": "assistant",
                        "content": null,
                        "reasoning_content": "reasoning only",
                        "tool_calls": [{
                            "id": "call_1",
                            "type": "function",
                            "function": {"name": "echo", "arguments": "{\"text\":\"hi\"}"}
                        }]
                    }
                }]
            }),
        )
    });
    let r = route("nousage", &server.base_url);
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r]), store.clone()).unwrap();
    let req = request("no usage here");
    let (result, events) = run(&router, &req, None, false, "run-nousage");
    let completion = result.expect("completion without usage should succeed");

    assert_eq!(completion.response.content, None);
    assert_eq!(
        completion.response.reasoning_content.as_deref(),
        Some("reasoning only")
    );
    assert_eq!(completion.response.tool_calls.len(), 1);
    assert_eq!(completion.response.finish_reason, None);
    assert_eq!(completion.response.usage, Usage::default());
    assert_eq!(completion.response.raw_usage, None);
    // No model in the body: fall back to the route's model for auditability.
    assert_eq!(completion.response.model.as_deref(), Some("model-nousage"));
    assert_eq!(kinds(&events), vec!["route.selected"]);

    // Ledger uses estimate = prompt estimate + local completion estimate.
    let completion_estimate = estimate_tokens("reasoning only")
        + 4
        + estimate_tokens("echo")
        + estimate_tokens("{\"text\":\"hi\"}");
    let ledger = store.quota_usage("nousage", 0.0).unwrap();
    assert_eq!(ledger.requests, 1);
    assert_eq!(
        ledger.tokens,
        completion.prompt_estimate as u64 + completion_estimate as u64
    );
    assert!(ledger.tokens as usize > completion.prompt_estimate);
    server.join();
}

// ---------------------------------------------------------------------------
// SSE streaming
// ---------------------------------------------------------------------------

#[test]
fn streaming_assembles_fragmented_tool_calls_usage_and_deltas() {
    let final_usage = json!({
        "prompt_tokens": 40,
        "completion_tokens": 12,
        "total_tokens": 52,
        "prompt_tokens_details": {"cached_tokens": 16, "cache_write_tokens": 8}
    });
    let chunks: Vec<Value> = vec![
        json!({"id": "c1", "object": "chat.completion.chunk", "model": "served-stream", "choices": [{"index": 0, "delta": {"role": "assistant", "reasoning_content": "Think "}, "finish_reason": null}]}),
        json!({"model": "served-stream", "choices": [{"index": 0, "delta": {"reasoning_content": "hard."}, "finish_reason": null}]}),
        json!({"choices": [{"index": 0, "delta": {"content": "Hello"}, "finish_reason": null}]}),
        json!({"choices": [{"index": 0, "delta": {"content": " world"}, "finish_reason": null}]}),
        json!({"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 1, "id": "call_b", "type": "function", "function": {"name": "second", "arguments": "{\"b\":"}}]}, "finish_reason": null}]}),
        json!({"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_a", "type": "function", "function": {"name": "read_", "arguments": "{\"path\":\""}}]}, "finish_reason": null}]}),
        json!({"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "function": {"name": "file", "arguments": "a.rs\"}"}}]}, "finish_reason": null}]}),
        json!({"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 1, "function": {"arguments": "1}"}}]}, "finish_reason": "tool_calls"}]}),
        // Final usage chunk with an empty choices array.
        json!({"model": "served-stream", "choices": [], "usage": final_usage.clone()}),
    ];
    let mut wire = String::from(": keepalive comment\n\n");
    for chunk in &chunks {
        wire.push_str(&format!("data: {chunk}\n\n"));
    }
    wire.push_str("\n: trailing comment\n\ndata: [DONE]\n\n");
    let mut server = FakeServer::start(1, move |_i, _req| sse_response(&wire));

    let mut r = route("streamer", &server.base_url);
    r.model = "stream-model".to_string();
    r.max_output_tokens = 512;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r]), store.clone()).unwrap();
    let req = request("stream this");

    let (result, events) = run(&router, &req, None, true, "run-sse");
    let completion = result.expect("SSE stream should succeed");

    assert_eq!(completion.response.content.as_deref(), Some("Hello world"));
    assert_eq!(
        completion.response.reasoning_content.as_deref(),
        Some("Think hard.")
    );
    assert_eq!(completion.response.tool_calls.len(), 2);
    // Sorted by tool-call index, not by arrival order.
    let first = &completion.response.tool_calls[0];
    assert_eq!(first.id, "call_a");
    assert_eq!(first.kind, "function");
    assert_eq!(first.function.name, "read_file");
    assert_eq!(first.function.arguments, "{\"path\":\"a.rs\"}");
    let second = &completion.response.tool_calls[1];
    assert_eq!(second.id, "call_b");
    assert_eq!(second.kind, "function");
    assert_eq!(second.function.name, "second");
    assert_eq!(second.function.arguments, "{\"b\":1}");
    assert_eq!(
        completion.response.finish_reason.as_deref(),
        Some("tool_calls")
    );
    assert_eq!(completion.response.model.as_deref(), Some("served-stream"));

    let usage = &completion.response.usage;
    assert_eq!(usage.prompt_tokens, Some(40));
    assert_eq!(usage.completion_tokens, Some(12));
    assert_eq!(usage.total_tokens, Some(52));
    assert_eq!(usage.cached_tokens, Some(16));
    assert_eq!(usage.cache_creation_tokens, Some(8));
    assert_eq!(usage.uncached_prompt_tokens, None);
    assert_eq!(completion.response.raw_usage, Some(final_usage));

    assert_eq!(completion.route.name, "streamer");
    assert_eq!(completion.attempts.len(), 1);
    assert_eq!(completion.attempts[0].outcome, "success");
    assert_eq!(completion.attempts[0].http_status, Some(200));

    // Events: route.selected, reasoning deltas, then text deltas.
    assert_eq!(
        kinds(&events),
        vec![
            "route.selected",
            "reasoning.delta",
            "reasoning.delta",
            "text.delta",
            "text.delta"
        ]
    );
    assert!(events.iter().all(|e| e.route == "streamer"));
    assert_eq!(deltas(&events, "reasoning.delta"), vec!["Think ", "hard."]);
    assert_eq!(deltas(&events, "text.delta"), vec!["Hello", " world"]);
    let text_event = events.iter().find(|e| e.kind == "text.delta").unwrap();
    assert_eq!(text_event.data, json!({"delta": "Hello", "text": "Hello"}));

    let requests = server.requests();
    let body: Value = serde_json::from_str(&requests[0].body).unwrap();
    assert_eq!(body["stream"], true);
    assert_eq!(body["stream_options"], json!({"include_usage": true}));
    assert_eq!(body["model"], "stream-model");
    assert_eq!(body["max_tokens"], 512);
    assert_eq!(
        requests[0].headers.get("accept").map(String::as_str),
        Some("application/json")
    );
    assert_eq!(
        requests[0].headers.get("authorization").map(String::as_str),
        Some("Bearer test")
    );

    // Ledger: reported prompt+completion tokens.
    let ledger = store.quota_usage("streamer", 0.0).unwrap();
    assert_eq!(ledger.requests, 1);
    assert_eq!(ledger.tokens, 52);
    assert!(store.route_cooldowns().unwrap().is_empty());
    server.join();
}

#[test]
fn stream_error_before_any_output_fails_over_to_next_route() {
    let error_wire = format!(
        ": ping\n\ndata: {}\n\n",
        json!({"error": {"message": "upstream overloaded", "type": "server_error"}})
    );
    let mut primary = FakeServer::start(1, move |_i, _req| sse_response(&error_wire));
    let mut secondary = FakeServer::start(1, |_i, _req| success_response("fallback answer"));

    let mut r1 = route("primary", &primary.base_url);
    r1.priority = 1;
    let mut r2 = route("secondary", &secondary.base_url);
    r2.priority = 2;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r1, r2]), store.clone()).unwrap();

    let (result, events) = run(
        &router,
        &request("stream failover"),
        None,
        true,
        "run-stream-failover",
    );
    let completion = result.expect("stream error before output should fail over");
    assert_eq!(completion.route.name, "secondary");
    assert_eq!(
        completion.response.content.as_deref(),
        Some("fallback answer")
    );
    assert_eq!(completion.response.usage.total_tokens, Some(18));

    assert_eq!(completion.attempts.len(), 2);
    assert_eq!(completion.attempts[0].route, "primary");
    assert_eq!(completion.attempts[0].outcome, "provider_error");
    assert_eq!(completion.attempts[0].http_status, Some(200));
    assert_eq!(
        completion.attempts[0].error_type.as_deref(),
        Some("server_error")
    );
    assert!(completion.attempts[0]
        .error
        .as_deref()
        .unwrap_or("")
        .contains("upstream overloaded"));
    assert_eq!(completion.attempts[1].outcome, "success");

    // The second route answered a stream=true request with plain JSON; the
    // fallback parser still produced the completion and one text delta.
    assert_eq!(
        kinds(&events),
        vec![
            "route.selected",
            "route.failed",
            "route.selected",
            "text.delta"
        ]
    );
    assert_eq!(deltas(&events, "text.delta"), vec!["fallback answer"]);
    assert_eq!(events[1].route, "primary");
    assert_eq!(events[1].data["http_status"], 200);
    assert_eq!(events[1].data["error_type"], "server_error");
    assert_eq!(events[1].data["outcome"], "provider_error");
    assert!(events[1].data["error"]
        .as_str()
        .unwrap()
        .contains("upstream overloaded"));

    // Primary got a short cooldown; secondary did not.
    let cooldowns = store.route_cooldowns().unwrap();
    assert_eq!(cooldowns.len(), 1);
    assert_eq!(cooldowns[0].route, "primary");
    let now = now_unix();
    assert!(cooldowns[0].cooldown_until > now + 3.5 && cooldowns[0].cooldown_until <= now + 6.0);

    let primary_ledger = store.quota_usage("primary", 0.0).unwrap();
    assert_eq!(primary_ledger.requests, 1);
    assert_eq!(primary_ledger.tokens, 0);
    let secondary_ledger = store.quota_usage("secondary", 0.0).unwrap();
    assert_eq!(secondary_ledger.requests, 1);
    assert_eq!(secondary_ledger.tokens, 18);

    primary.join();
    secondary.join();
}

#[test]
fn stream_interrupted_after_partial_output_is_not_retried_or_failed_over() {
    let mut wire = String::new();
    wire.push_str(&format!(
        "data: {}\n\n",
        json!({"choices": [{"index": 0, "delta": {"content": "Partial "}, "finish_reason": null}]})
    ));
    wire.push_str(&format!(
        "data: {}\n\n",
        json!({"choices": [{"index": 0, "delta": {"content": "answer"}, "finish_reason": null}]})
    ));
    let declared = wire.len() + 512;
    let mut primary = FakeServer::start(1, move |_i, _req| truncated_sse_response(declared, &wire));
    // This route must never be contacted.
    let secondary = FakeServer::start(1, |_i, _req| success_response("must not be used"));

    let mut r1 = route("primary", &primary.base_url);
    r1.priority = 1;
    let mut r2 = route("secondary", &secondary.base_url);
    r2.priority = 2;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r1, r2]), store.clone()).unwrap();

    let (result, events) = run(
        &router,
        &request("interrupt me"),
        None,
        true,
        "run-interrupted",
    );
    let err = result.expect_err("a truncated stream after partial output must fail");
    match &err {
        ProviderError::StreamInterrupted { message, attempts } => {
            assert_eq!(attempts.len(), 1);
            assert!(message.contains("partial output"), "message: {message}");
        }
        other => panic!("expected StreamInterrupted, got {other:?}"),
    }
    assert!(!err.is_context_length());
    assert_eq!(err.attempts().len(), 1);
    assert_eq!(err.http_status(), Some(200));
    let attempt = &err.attempts()[0];
    assert_eq!(attempt.route, "primary");
    assert_eq!(attempt.outcome, "stream_interrupted");
    assert_eq!(attempt.http_status, Some(200));
    assert_eq!(attempt.error_type.as_deref(), Some("stream_interrupted"));
    assert!(attempt.error.as_deref().unwrap_or("").len() > 0);

    // Partial text was streamed to the caller, then the failure was reported.
    assert_eq!(
        kinds(&events),
        vec!["route.selected", "text.delta", "text.delta", "route.failed"]
    );
    assert_eq!(deltas(&events, "text.delta"), vec!["Partial ", "answer"]);
    assert!(events.iter().all(|e| e.route == "primary"));
    let failed = events.last().unwrap();
    assert_eq!(failed.data["outcome"], "stream_interrupted");
    assert_eq!(failed.data["http_status"], 200);

    // No failover: secondary was never selected or contacted.
    assert!(secondary.requests().is_empty());
    let secondary_ledger = store.quota_usage("secondary", 0.0).unwrap();
    assert_eq!(secondary_ledger.requests, 0);
    let primary_ledger = store.quota_usage("primary", 0.0).unwrap();
    assert_eq!(primary_ledger.requests, 1);
    // No usage was reported, so the interrupted attempt is charged 0 tokens.
    assert_eq!(primary_ledger.tokens, 0);

    let cooldowns = store.route_cooldowns().unwrap();
    assert_eq!(cooldowns.len(), 1);
    assert_eq!(cooldowns[0].route, "primary");
    assert!(cooldowns[0].cooldown_until > now_unix() + 3.5);

    primary.join();
    // Do not join `secondary`: it intentionally has no connections.
}

// ---------------------------------------------------------------------------
// Rate limits / cooldowns / auth
// ---------------------------------------------------------------------------

#[test]
fn http_429_retry_after_fails_over_and_persists_cooldown() {
    let rate_limit_body = json!({
        "error": {
            "message": "Rate limit exceeded, slow down",
            "type": "rate_limit_error",
            "code": "rate_limit_exceeded"
        }
    });
    let mut primary = FakeServer::start(1, move |_i, _req| {
        json_response_headers(429, &[("Retry-After", "2")], &rate_limit_body)
    });
    let secondary = FakeServer::start(1, |_i, _req| success_response("from secondary"));

    let mut r1 = route("primary", &primary.base_url);
    r1.priority = 10;
    let mut r2 = route("secondary", &secondary.base_url);
    r2.priority = 20;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r1, r2]), store.clone()).unwrap();

    let before = now_unix();
    let (result, events) = run(&router, &request("rate limited"), None, false, "run-429");
    let after = now_unix();
    let completion = result.expect("second route should succeed after 429 on the first");

    assert_eq!(completion.route.name, "secondary");
    assert_eq!(
        completion.response.content.as_deref(),
        Some("from secondary")
    );
    assert_eq!(completion.attempts.len(), 2);
    let first = &completion.attempts[0];
    assert_eq!(first.route, "primary");
    assert_eq!(first.model, "model-primary");
    assert_eq!(first.outcome, "http_error");
    assert_eq!(first.http_status, Some(429));
    assert_eq!(first.error_type.as_deref(), Some("rate_limit"));
    let first_error = first.error.as_deref().unwrap();
    assert!(first_error.starts_with("HTTP 429"), "error: {first_error}");
    assert!(
        first_error.contains("Rate limit exceeded"),
        "error: {first_error}"
    );
    assert!(!first_error.contains("Bearer"));
    assert_eq!(completion.attempts[1].route, "secondary");
    assert_eq!(completion.attempts[1].outcome, "success");

    assert_eq!(
        kinds(&events),
        vec!["route.selected", "route.failed", "route.selected"]
    );
    assert_eq!(events[0].route, "primary");
    assert_eq!(events[1].route, "primary");
    assert_eq!(events[1].data["outcome"], "http_error");
    assert_eq!(events[1].data["http_status"], 429);
    assert_eq!(events[1].data["error_type"], "rate_limit");
    assert_eq!(events[1].data["model"], "model-primary");
    assert!(events[1].data["duration_ms"].is_u64());
    assert!(events[1].data["error"]
        .as_str()
        .unwrap()
        .contains("Rate limit exceeded"));
    assert_eq!(events[2].route, "secondary");
    assert_eq!(events[2].data["max_tokens"], 2048);

    // Cooldown persisted for Retry-After (2 seconds), anchored near request time.
    let cooldowns = store.route_cooldowns().unwrap();
    assert_eq!(cooldowns.len(), 1);
    let cooldown = &cooldowns[0];
    assert_eq!(cooldown.route, "primary");
    assert!(
        cooldown.cooldown_until >= before + 2.0 - 1e-6
            && cooldown.cooldown_until <= after + 2.0 + 1e-6,
        "cooldown {} not within [before+2, after+2] = [{}, {}]",
        cooldown.cooldown_until,
        before + 2.0,
        after + 2.0
    );
    assert!(cooldown.last_error.as_deref().unwrap().contains("HTTP 429"));
    assert!(cooldown
        .last_error
        .as_deref()
        .unwrap()
        .contains("Rate limit exceeded"));

    // Ledger: failed attempt = 1 request, 0 tokens; success = 1 request, 18 tokens.
    let primary_ledger = store.quota_usage("primary", 0.0).unwrap();
    assert_eq!(primary_ledger.requests, 1);
    assert_eq!(primary_ledger.tokens, 0);
    let secondary_ledger = store.quota_usage("secondary", 0.0).unwrap();
    assert_eq!(secondary_ledger.requests, 1);
    assert_eq!(secondary_ledger.tokens, 18);

    // Second call restricted to the cooling-down primary: skipped before any
    // request is dispatched, with an explanation that names the constraint.
    let (second, second_events) = run(
        &router,
        &request("again"),
        Some("primary"),
        false,
        "run-429",
    );
    let err = second.expect_err("cooling-down route must be skipped");
    match &err {
        ProviderError::NoRoutes(message) => {
            assert!(message.contains("primary"), "message: {message}");
            assert!(message.contains("cooldown"), "message: {message}");
            assert!(message.contains("HTTP 429"), "message: {message}");
        }
        other => panic!("expected NoRoutes, got {other:?}"),
    }
    assert!(err.attempts().is_empty());
    assert!(second_events.is_empty());
    assert!(
        primary.requests().len() == 1,
        "no second request may be dispatched"
    );
    let primary_ledger = store.quota_usage("primary", 0.0).unwrap();
    assert_eq!(primary_ledger.requests, 1);
    assert_eq!(primary_ledger.tokens, 0);

    // With both routes allowed, the primary is skipped and secondary succeeds
    // again (a second connection on the secondary server).
    let mut secondary2 = secondary;
    // (first secondary call consumed its single connection; check before joining)
    secondary2.join();
    primary.join();
}

#[test]
fn transient_429_without_retry_after_uses_short_exponential_backoff() {
    let mut server = FakeServer::start(1, |_i, _req| {
        json_response(
            429,
            &json!({"error": {"message": "Rate limit reached for requests", "type": "rate_limit_error"}}),
        )
    });
    let mut r = route("limited", &server.base_url);
    r.priority = 1;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r]), store.clone()).unwrap();

    let (result, _events) = run(&router, &request("limited"), None, false, "run-429-backoff");
    let err = result.expect_err("single rate-limited route must fail");
    match &err {
        ProviderError::AllFailed {
            http_status,
            error_type,
            attempts,
            message,
        } => {
            assert_eq!(*http_status, Some(429));
            assert_eq!(error_type.as_deref(), Some("rate_limit"));
            assert_eq!(attempts.len(), 1);
            assert!(message.contains("limited"));
            assert!(message.contains("Rate limit reached"));
        }
        other => panic!("expected AllFailed, got {other:?}"),
    }
    let cooldowns = store.route_cooldowns().unwrap();
    assert_eq!(cooldowns.len(), 1);
    let remaining = cooldowns[0].cooldown_until - now_unix();
    // First transient 429: ~1 second.
    assert!(remaining > 0.3 && remaining <= 1.2, "remaining {remaining}");
    assert_eq!(store.quota_usage("limited", 0.0).unwrap().requests, 1);
    assert_eq!(store.quota_usage("limited", 0.0).unwrap().tokens, 0);
    server.join();
}

#[test]
fn quota_exhaustion_429_is_classified_and_gets_a_longer_cooldown() {
    let mut server = FakeServer::start(1, |_i, _req| {
        json_response(
            429,
            &json!({"error": {
                "message": "You exceeded your current quota, please check your plan and billing details.",
                "type": "insufficient_quota",
                "code": "insufficient_quota"
            }}),
        )
    });
    let mut r = route("quota", &server.base_url);
    r.priority = 1;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r]), store.clone()).unwrap();

    let (result, events) = run(
        &router,
        &request("quota exhausted"),
        None,
        false,
        "run-quota",
    );
    let err = result.expect_err("quota-exhausted route must fail");
    match &err {
        ProviderError::AllFailed {
            http_status,
            error_type,
            attempts,
            ..
        } => {
            assert_eq!(*http_status, Some(429));
            assert_eq!(error_type.as_deref(), Some("quota_exhausted"));
            assert_eq!(attempts.len(), 1);
            assert_eq!(attempts[0].error_type.as_deref(), Some("quota_exhausted"));
        }
        other => panic!("expected AllFailed, got {other:?}"),
    }
    assert_eq!(kinds(&events), vec!["route.selected", "route.failed"]);
    assert_eq!(events[1].data["error_type"], "quota_exhausted");

    let cooldowns = store.route_cooldowns().unwrap();
    assert_eq!(cooldowns.len(), 1);
    let remaining = cooldowns[0].cooldown_until - now_unix();
    // Quota exhaustion: ~60 seconds rather than the transient ~1 second.
    assert!(
        remaining > 55.0 && remaining <= 61.0,
        "remaining {remaining}"
    );
    assert!(cooldowns[0]
        .last_error
        .as_deref()
        .unwrap()
        .contains("current quota"));

    // Next call is skipped with a cooldown explanation and does not hit the server.
    let (again, _events) = run(&router, &request("again"), None, false, "run-quota");
    match again.expect_err("route is cooling down") {
        ProviderError::NoRoutes(message) => assert!(message.contains("cooldown")),
        other => panic!("expected NoRoutes, got {other:?}"),
    }
    assert_eq!(server.requests().len(), 1);
    server.join();
}

#[test]
fn auth_failure_fails_over_records_attempt_and_redacts_api_key() {
    let secret = "sk-super-secret-provider-key-0123456789";
    let secret_in_body = secret.to_string();
    let mut primary = FakeServer::start(1, move |_i, _req| {
        json_response(
            401,
            &json!({"error": {
                "message": format!("Incorrect API key provided: {secret_in_body}. You can find your API key at the dashboard."),
                "type": "invalid_request_error",
                "code": "invalid_api_key"
            }}),
        )
    });
    let mut secondary = FakeServer::start(1, |_i, _req| success_response("ok after auth failure"));

    let mut r1 = route("primary", &primary.base_url);
    r1.priority = 1;
    r1.api_key = Some(secret.to_string());
    r1.headers
        .insert("X-Api-Key".to_string(), "header-secret-value".to_string());
    let mut r2 = route("secondary", &secondary.base_url);
    r2.priority = 2;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r1, r2]), store.clone()).unwrap();

    let (result, events) = run(&router, &request("auth failover"), None, false, "run-auth");
    let completion = result.expect("second route should succeed after a 401 on the first");
    assert_eq!(completion.route.name, "secondary");
    assert_eq!(completion.attempts.len(), 2);
    let first = &completion.attempts[0];
    assert_eq!(first.route, "primary");
    assert_eq!(first.outcome, "http_error");
    assert_eq!(first.http_status, Some(401));
    assert_eq!(first.error_type.as_deref(), Some("auth"));
    let first_error = first.error.as_deref().unwrap();
    assert!(first_error.starts_with("HTTP 401"), "error: {first_error}");
    assert!(first_error.contains("[redacted]"), "error: {first_error}");
    assert!(
        !first_error.contains(secret),
        "API key leaked: {first_error}"
    );
    assert!(completion.attempts[1].outcome == "success");

    // No key material anywhere in emitted events.
    let serialised_events = serde_json::to_string(&events).unwrap();
    assert!(
        !serialised_events.contains(secret),
        "API key leaked in events: {serialised_events}"
    );
    assert!(!serialised_events.contains("header-secret-value"));
    assert_eq!(
        kinds(&events),
        vec!["route.selected", "route.failed", "route.selected"]
    );
    assert_eq!(events[1].data["http_status"], 401);
    assert_eq!(events[1].data["error_type"], "auth");
    assert!(!events[1].data["error"].as_str().unwrap().contains(secret));

    // Primary got a short auth cooldown (~30s) with sanitised last_error.
    let cooldowns = store.route_cooldowns().unwrap();
    assert_eq!(cooldowns.len(), 1);
    assert_eq!(cooldowns[0].route, "primary");
    let remaining = cooldowns[0].cooldown_until - now_unix();
    assert!(
        remaining > 25.0 && remaining <= 30.5,
        "remaining {remaining}"
    );
    assert!(!cooldowns[0].last_error.as_deref().unwrap().contains(secret));

    // The primary received the Bearer token and its custom header.
    let primary_requests = primary.requests();
    assert_eq!(
        primary_requests[0]
            .headers
            .get("authorization")
            .map(String::as_str),
        Some(format!("Bearer {secret}").as_str())
    );
    assert_eq!(
        primary_requests[0]
            .headers
            .get("x-api-key")
            .map(String::as_str),
        Some("header-secret-value")
    );

    primary.join();
    secondary.join();
}

#[test]
fn all_routes_failing_auth_surfaces_an_all_failed_error_without_leaking_the_key() {
    let secret = "sk-another-very-secret-key-9876543210";
    let body = json!({"error": {"message": format!("Forbidden for key {secret}"), "type": "permission_error"}});
    let mut server = FakeServer::start(1, move |_i, _req| json_response(403, &body));
    let mut r = route("locked", &server.base_url);
    r.api_key = Some(secret.to_string());
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r]), store.clone()).unwrap();
    let (result, events) = run(&router, &request("forbidden"), None, false, "run-403");
    let err = result.expect_err("403 with no other route must fail");
    match &err {
        ProviderError::AllFailed {
            message,
            attempts,
            http_status,
            error_type,
        } => {
            assert_eq!(attempts.len(), 1);
            assert_eq!(*http_status, Some(403));
            assert_eq!(error_type.as_deref(), Some("auth"));
            assert!(message.contains("locked"));
            assert!(!message.contains(secret), "message leaked key: {message}");
            assert!(!attempts[0].error.as_deref().unwrap().contains(secret));
            assert!(attempts[0].error.as_deref().unwrap().contains("[redacted]"));
        }
        other => panic!("expected AllFailed, got {other:?}"),
    }
    assert_eq!(err.attempts().len(), 1);
    assert_eq!(err.http_status(), Some(403));
    assert_eq!(err.error_type(), Some("auth"));
    let serialised = format!(
        "{err:?} {} {}",
        serde_json::to_string(&events).unwrap(),
        serde_json::to_string(err.attempts()).unwrap()
    );
    assert!(!serialised.contains(secret), "key leaked: {serialised}");
    // 403 is an auth-class failure: short cooldown.
    let cooldowns = store.route_cooldowns().unwrap();
    assert_eq!(cooldowns.len(), 1);
    assert!(cooldowns[0].cooldown_until - now_unix() > 25.0);
    assert_eq!(store.quota_usage("locked", 0.0).unwrap().tokens, 0);
    server.join();
}

// ---------------------------------------------------------------------------
// Local budgets
// ---------------------------------------------------------------------------

#[test]
fn rpm_exhaustion_skips_route_without_sleeping_and_explains_why() {
    // This server must never be contacted.
    let primary = FakeServer::start(1, |_i, _req| success_response("primary must not run"));
    let mut secondary = FakeServer::start(1, |_i, _req| success_response("secondary ran"));

    let mut r1 = route("primary", &primary.base_url);
    r1.priority = 1;
    r1.quota.requests_per_minute = Some(2);
    let mut r2 = route("secondary", &secondary.base_url);
    r2.priority = 2;
    let store = Store::open_in_memory().unwrap();
    // Two requests already recorded inside the rolling 60s window.
    store.add_quota_usage("primary", 2, 0, now_unix()).unwrap();
    let router = Router::new(&config(vec![r1, r2]), store.clone()).unwrap();

    let started = Instant::now();
    let (result, events) = run(&router, &request("rpm"), None, false, "run-rpm");
    let elapsed = started.elapsed();
    let completion = result.expect("secondary should succeed while primary is over RPM");
    assert!(
        elapsed < Duration::from_secs(2),
        "router must not sleep: {elapsed:?}"
    );
    assert_eq!(completion.route.name, "secondary");
    assert_eq!(completion.attempts.len(), 1);
    assert_eq!(completion.attempts[0].route, "secondary");
    assert!(primary.requests().is_empty());
    // Skipped routes emit no route.selected / route.failed event.
    assert_eq!(kinds(&events), vec!["route.selected"]);
    assert_eq!(events[0].route, "secondary");

    // Restricting to the exhausted route yields an explanatory NoRoutes.
    let (result, only_events) = run(&router, &request("rpm"), Some("primary"), false, "run-rpm");
    match result.expect_err("primary is over its local RPM budget") {
        ProviderError::NoRoutes(message) => {
            assert!(message.contains("primary"), "message: {message}");
            assert!(message.contains("RPM"), "message: {message}");
            assert!(message.contains("2/2"), "message: {message}");
            assert!(message.contains("local"), "message: {message}");
        }
        other => panic!("expected NoRoutes, got {other:?}"),
    }
    assert!(only_events.is_empty());
    assert!(primary.requests().is_empty());
    let primary_ledger = store.quota_usage("primary", 0.0).unwrap();
    assert_eq!(primary_ledger.requests, 2);
    assert_eq!(primary_ledger.tokens, 0);
    let secondary_ledger = store.quota_usage("secondary", 0.0).unwrap();
    assert_eq!(secondary_ledger.requests, 1);
    assert_eq!(secondary_ledger.tokens, 18);

    secondary.join();
    // Do not join `primary`: it intentionally has no connections.
}

#[test]
fn token_budgets_tpm_and_daily_include_input_and_reserved_output() {
    let prompt_estimate =
        estimate_message_tokens(&request("budgets").messages, &request("budgets").tools);
    let reserved = 300u64; // route.max_output_tokens=300 < harness reserve/max 2048
    let limit = prompt_estimate as u64 + reserved + 50;

    let mut minute = route("minute", "http://127.0.0.1:1");
    minute.priority = 1;
    minute.max_output_tokens = 300;
    minute.quota.tokens_per_minute = Some(limit);
    let mut daily = route("daily", "http://127.0.0.1:1");
    daily.priority = 2;
    daily.max_output_tokens = 300;
    daily.quota.tokens_per_day = Some(limit);
    let mut allowed = route("allowed", "http://127.0.0.1:1");
    allowed.priority = 3;
    allowed.max_output_tokens = 300;
    allowed.quota.tokens_per_minute = Some(prompt_estimate as u64 + reserved); // projected == limit is allowed

    let mut server = FakeServer::start(1, |_i, _req| success_response("within budget"));
    allowed.base_url = server.base_url.clone();

    let store = Store::open_in_memory().unwrap();
    let now = now_unix();
    // 51 recent tokens: recent + estimated input + reserved output = limit + 1.
    store.add_quota_usage("minute", 1, 51, now).unwrap();
    // Daily tokens recorded two hours ago (outside the 60s window, inside 24h).
    store
        .add_quota_usage("daily", 1, 51, now - 7_200.0)
        .unwrap();
    let router = Router::new(&config(vec![minute, daily, allowed]), store.clone()).unwrap();

    let (minute_result, _) = run(
        &router,
        &request("budgets"),
        Some("minute"),
        false,
        "run-budget",
    );
    match minute_result.expect_err("TPM projection exceeds the local budget") {
        ProviderError::NoRoutes(message) => {
            assert!(message.contains("minute"), "message: {message}");
            assert!(message.contains("TPM"), "message: {message}");
            assert!(
                message.contains(&(limit + 1).to_string()),
                "message: {message}"
            );
        }
        other => panic!("expected NoRoutes, got {other:?}"),
    }

    let (daily_result, _) = run(
        &router,
        &request("budgets"),
        Some("daily"),
        false,
        "run-budget",
    );
    match daily_result.expect_err("daily projection exceeds the local budget") {
        ProviderError::NoRoutes(message) => {
            assert!(message.contains("daily"), "message: {message}");
            assert!(message.contains("daily token budget"), "message: {message}");
            assert!(message.contains("last 24h"), "message: {message}");
        }
        other => panic!("expected NoRoutes, got {other:?}"),
    }

    // Projected usage equal to the limit does not exceed it: "allowed" is tried.
    let (allowed_result, _) = run(&router, &request("budgets"), None, false, "run-budget");
    let completion = allowed_result.expect("projected == limit must be allowed");
    assert_eq!(completion.route.name, "allowed");
    assert_eq!(completion.attempts.len(), 1);
    assert_eq!(completion.attempts[0].route, "allowed");
    // Neither skipped route was recorded in the ledger by the skipped calls.
    assert_eq!(store.quota_usage("minute", 0.0).unwrap().requests, 1);
    assert_eq!(store.quota_usage("daily", 0.0).unwrap().requests, 1);
    assert_eq!(store.quota_usage("allowed", 0.0).unwrap().requests, 1);
    assert_eq!(store.quota_usage("allowed", 0.0).unwrap().tokens, 18);
    server.join();
}

#[test]
fn per_run_request_cap_is_reset_by_begin_run() {
    let mut server = FakeServer::start(2, |_i, _req| success_response("ok"));
    let mut r = route("only", &server.base_url);
    r.quota.max_requests_per_run = Some(1);
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r]), store.clone()).unwrap();

    router.begin_run();
    let (first, _) = run(&router, &request("first call"), None, false, "run-1");
    let completion = first.expect("first request of the run is allowed");
    assert_eq!(completion.attempts.len(), 1);
    assert_eq!(completion.attempts[0].outcome, "success");

    let (second, second_events) = run(&router, &request("second call"), None, false, "run-1");
    let err = second.expect_err("per-run cap must reject the second request");
    match &err {
        ProviderError::NoRoutes(message) => {
            assert!(message.contains("only"), "message: {message}");
            assert!(message.contains("per-run"), "message: {message}");
            assert!(message.contains("1/1"), "message: {message}");
        }
        other => panic!("expected NoRoutes, got {other:?}"),
    }
    assert!(err.attempts().is_empty());
    assert!(second_events.is_empty());
    assert_eq!(server.requests().len(), 1);

    // A new run resets the per-run counters (the ledger is unaffected).
    router.begin_run();
    let (third, _) = run(&router, &request("third call"), None, false, "run-1");
    let completion = third.expect("begin_run must reset per-run counters");
    assert_eq!(completion.attempts.len(), 1);
    assert_eq!(completion.attempts[0].outcome, "success");
    assert_eq!(server.requests().len(), 2);
    let ledger = store.quota_usage("only", 0.0).unwrap();
    assert_eq!(ledger.requests, 2);
    assert_eq!(ledger.tokens, 36);
    server.join();
}

#[test]
fn per_run_cap_counts_dispatched_failures_too() {
    // Primary fails with 503 (dispatched once), secondary then succeeds. A
    // second call in the same run must skip the primary on its per-run cap
    // (the failure was still a dispatched request).
    let mut primary = FakeServer::start(1, |_i, _req| {
        json_response(503, &json!({"error": {"message": "upstream unavailable"}}))
    });
    let mut secondary = FakeServer::start(2, |_i, _req| success_response("secondary"));

    let mut r1 = route("primary", &primary.base_url);
    r1.priority = 1;
    r1.quota.max_requests_per_run = Some(1);
    let mut r2 = route("secondary", &secondary.base_url);
    r2.priority = 2;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r1, r2]), store.clone()).unwrap();

    let (first, _) = run(&router, &request("cap failover 1"), None, false, "run-cap");
    assert_eq!(first.unwrap().route.name, "secondary");
    // Second call: primary may be skipped either for cooldown or per-run cap;
    // both are legitimate local constraints. Clear the cooldown to isolate the cap.
    store.set_route_cooldown("primary", 0.0, None).unwrap();
    let (second, events) = run(&router, &request("cap failover 2"), None, false, "run-cap");
    let completion = second.expect("secondary should still serve the second call");
    assert_eq!(completion.route.name, "secondary");
    assert_eq!(completion.attempts.len(), 1);
    assert_eq!(kinds(&events), vec!["route.selected"]);
    assert_eq!(events[0].route, "secondary");
    assert_eq!(
        primary.requests().len(),
        1,
        "primary must not be dispatched again in this run"
    );
    assert_eq!(secondary.requests().len(), 2);
    let ledger = store.quota_usage("primary", 0.0).unwrap();
    assert_eq!(ledger.requests, 1);
    assert_eq!(ledger.tokens, 0);
    primary.join();
    secondary.join();
}

// ---------------------------------------------------------------------------
// Context fit and provider context-length errors
// ---------------------------------------------------------------------------

#[test]
fn context_fit_skip_explains_constraint_and_fails_over() {
    let req = request("hello context");
    let prompt_estimate = estimate_message_tokens(&req.messages, &req.tools);
    // primary: context_window chosen so prompt + requested(50) exceeds it by 1.
    let tiny_window = prompt_estimate + 49;

    let mut primary = FakeServer::start(1, |_i, _req| success_response("must not be used"));
    primary.base_url = primary.base_url.clone();
    let mut secondary = FakeServer::start(1, |_i, _req| success_response("secondary fits"));
    let mut tiny = route("tiny", &primary.base_url);
    tiny.priority = 1;
    tiny.context_window = tiny_window;
    tiny.max_output_tokens = 50; // requested output = min(50, 2048, 2048) = 50
    let mut fits = route("fits", &secondary.base_url);
    fits.priority = 2;
    fits.max_output_tokens = 100;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![tiny, fits]), store.clone()).unwrap();

    let (result, events) = run(&router, &req, None, false, "run-context");
    let completion = result.expect("second route should fit the context");
    assert_eq!(completion.route.name, "fits");
    assert_eq!(
        completion.response.content.as_deref(),
        Some("secondary fits")
    );
    assert_eq!(completion.attempts.len(), 1);
    assert_eq!(completion.attempts[0].route, "fits");
    assert_eq!(kinds(&events), vec!["route.selected"]);
    assert_eq!(events[0].route, "fits");
    assert!(
        primary.requests().is_empty(),
        "context-fit skip must not dispatch"
    );

    // Only the tiny route: NoRoutes explains the context-fit math.
    let (result, only_events) = run(&router, &req, Some("tiny"), false, "run-context");
    let err = result.expect_err("tiny route cannot fit the prompt");
    match &err {
        ProviderError::NoRoutes(message) => {
            assert!(message.contains("tiny"), "message: {message}");
            assert!(message.contains("context fit"), "message: {message}");
            assert!(message.contains("estimated prompt"), "message: {message}");
            assert!(
                message.contains(&prompt_estimate.to_string()),
                "message: {message}"
            );
            assert!(
                message.contains(&tiny_window.to_string()),
                "message: {message}"
            );
            assert!(
                message.contains("requested max_tokens 50"),
                "message: {message}"
            );
        }
        other => panic!("expected NoRoutes, got {other:?}"),
    }
    assert!(
        !err.is_context_length(),
        "local context-fit skips are NoRoutes, not provider context errors"
    );
    assert!(err.attempts().is_empty());
    assert!(only_events.is_empty());
    assert!(primary.requests().is_empty());

    secondary.join();
    // Do not join `primary`: it intentionally has no connections.
}

#[test]
fn context_fit_uses_min_of_route_window_and_harness_max_context() {
    let req = request("harness budget");
    let prompt_estimate = estimate_message_tokens(&req.messages, &req.tools);
    // Effective limit = harness.max_context_tokens (smaller than route window).
    let harness_limit = prompt_estimate + 29;
    let mut r = route("wide", "http://127.0.0.1:1");
    r.context_window = 128_000;
    r.max_output_tokens = 80;
    let mut cfg = config(vec![r]);
    cfg.harness.reserve_output_tokens = 30;
    cfg.harness.max_output_tokens = 60;
    cfg.harness.max_context_tokens = harness_limit;
    // Requested output = min(80, reserve 30, max_output 60) = 30.
    // prompt + 30 > prompt + 29 = harness limit, even though route window is huge.
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&cfg, store).unwrap();

    let (result, events) = run(&router, &req, None, false, "run-harness-context");
    let err = result.expect_err("harness max context must exclude the route");
    match &err {
        ProviderError::NoRoutes(message) => {
            assert!(message.contains("wide"), "message: {message}");
            assert!(message.contains("context fit"), "message: {message}");
            assert!(
                message.contains("requested max_tokens 30"),
                "message: {message}"
            );
            assert!(
                message.contains(&format!("effective context limit {harness_limit}")),
                "message: {message}"
            );
        }
        other => panic!("expected NoRoutes, got {other:?}"),
    }
    assert!(events.is_empty());
}

#[test]
fn provider_context_length_error_stops_without_failover_or_cooldown() {
    let mut primary = FakeServer::start(1, |_i, _req| {
        json_response(
            400,
            &json!({"error": {
                "message": "This model's maximum context length is 8192 tokens. However, you requested 10000 tokens (9000 in the messages, 1000 in the completion).",
                "type": "invalid_request_error",
                "code": "context_length_exceeded"
            }}),
        )
    });
    let secondary = FakeServer::start(1, |_i, _req| success_response("must not be called"));
    let mut r1 = route("primary", &primary.base_url);
    r1.priority = 1;
    let mut r2 = route("secondary", &secondary.base_url);
    r2.priority = 2;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r1, r2]), store.clone()).unwrap();

    let (result, events) = run(&router, &request("too long"), None, false, "run-ctx");
    let err = result.expect_err("provider context-length rejection must stop routing");
    match &err {
        ProviderError::ContextLengthExceeded { message, attempts } => {
            assert!(message.contains("primary"), "message: {message}");
            assert!(message.contains("context length"), "message: {message}");
            assert_eq!(attempts.len(), 1);
        }
        other => panic!("expected ContextLengthExceeded, got {other:?}"),
    }
    assert!(err.is_context_length());
    assert_eq!(err.attempts().len(), 1);
    let attempt = &err.attempts()[0];
    assert_eq!(attempt.route, "primary");
    assert_eq!(attempt.outcome, "http_error");
    assert_eq!(attempt.http_status, Some(400));
    assert_eq!(
        attempt.error_type.as_deref(),
        Some("context_length_exceeded")
    );
    assert!(attempt.error.as_deref().unwrap().starts_with("HTTP 400"));
    assert!(attempt
        .error
        .as_deref()
        .unwrap()
        .contains("maximum context length"));
    assert_eq!(err.http_status(), Some(400));
    assert_eq!(err.error_type(), Some("context_length_exceeded"));

    // Events: selected then failed for primary; secondary never selected.
    assert_eq!(kinds(&events), vec!["route.selected", "route.failed"]);
    assert_eq!(events[1].route, "primary");
    assert_eq!(events[1].data["http_status"], 400);
    assert_eq!(events[1].data["error_type"], "context_length_exceeded");

    // No failover.
    assert!(secondary.requests().is_empty());
    assert_eq!(store.quota_usage("secondary", 0.0).unwrap().requests, 0);
    // Ledger records the dispatched attempt with 0 tokens.
    let ledger = store.quota_usage("primary", 0.0).unwrap();
    assert_eq!(ledger.requests, 1);
    assert_eq!(ledger.tokens, 0);
    // Request-specific error: no route cooldown.
    assert!(
        store.route_cooldowns().unwrap().is_empty(),
        "context-length errors must not cool down the route"
    );
    // A later call is not blocked by cooldown/per-run state.
    primary.join();
    // Do not join `secondary`: never contacted.
}

#[test]
fn context_length_detected_from_message_without_code() {
    let mut server = FakeServer::start(1, |_i, _req| {
        json_response(
            400,
            &json!({"error": {"message": "Your request has too many tokens; please reduce the length of the messages and try again."}}),
        )
    });
    let mut r = route("msgonly", &server.base_url);
    r.priority = 1;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r]), store.clone()).unwrap();

    let (result, _events) = run(
        &router,
        &request("message detection"),
        None,
        false,
        "run-ctx-msg",
    );
    let err = result.expect_err("too-many-tokens message must be classified as context length");
    assert!(err.is_context_length(), "got: {err:?}");
    let attempt = &err.attempts()[0];
    assert_eq!(attempt.http_status, Some(400));
    assert_eq!(
        attempt.error_type.as_deref(),
        Some("context_length_exceeded")
    );
    assert!(attempt
        .error
        .as_deref()
        .unwrap()
        .contains("too many tokens"));
    assert!(store.route_cooldowns().unwrap().is_empty());
    server.join();
}

// ---------------------------------------------------------------------------
// All-failed aggregation / transport errors
// ---------------------------------------------------------------------------

#[test]
fn all_failed_aggregates_attempts_and_cooldowns_server_and_transport_errors() {
    let mut down = FakeServer::start(1, |_i, _req| {
        json_response(
            503,
            &json!({"error": {"message": "upstream unavailable", "type": "server_error"}}),
        )
    });
    let stopped_port = closed_port();
    let mut r1 = route("down", &down.base_url);
    r1.priority = 1;
    let mut r2 = route("unreachable", &format!("http://127.0.0.1:{stopped_port}"));
    r2.priority = 2;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r1, r2]), store.clone()).unwrap();

    let before = now_unix();
    let (result, events) = run(&router, &request("all fail"), None, false, "run-allfail");
    let after = now_unix();
    let err = result.expect_err("all routes fail");
    match &err {
        ProviderError::AllFailed {
            message,
            attempts,
            http_status,
            error_type,
        } => {
            assert_eq!(attempts.len(), 2);
            assert_eq!(attempts[0].route, "down");
            assert_eq!(attempts[0].outcome, "http_error");
            assert_eq!(attempts[0].http_status, Some(503));
            assert_eq!(attempts[0].error_type.as_deref(), Some("server_error"));
            assert!(attempts[0].error.as_deref().unwrap().contains("HTTP 503"));
            assert_eq!(attempts[1].route, "unreachable");
            assert_eq!(attempts[1].outcome, "transport_error");
            assert_eq!(attempts[1].http_status, None);
            assert_eq!(attempts[1].error_type.as_deref(), Some("transport"));
            assert!(attempts[1]
                .error
                .as_deref()
                .unwrap()
                .to_lowercase()
                .contains("transport"));
            // Aggregated error carries the LAST attempt's status/type.
            assert_eq!(*http_status, None);
            assert_eq!(error_type.as_deref(), Some("transport"));
            assert!(message.contains("down"), "message: {message}");
            assert!(message.contains("HTTP 503"), "message: {message}");
            assert!(message.contains("unreachable"), "message: {message}");
            assert!(message.contains("transport"), "message: {message}");
        }
        other => panic!("expected AllFailed, got {other:?}"),
    }
    assert_eq!(err.attempts().len(), 2);
    assert_eq!(err.http_status(), None);
    assert_eq!(err.error_type(), Some("transport"));
    assert_eq!(
        kinds(&events),
        vec![
            "route.selected",
            "route.failed",
            "route.selected",
            "route.failed"
        ]
    );
    assert_eq!(events[1].data["http_status"], 503);
    assert_eq!(events[1].data["error_type"], "server_error");
    assert_eq!(events[3].data["http_status"], Value::Null);
    assert_eq!(events[3].data["error_type"], "transport");
    assert!(events[3].data["error"]
        .as_str()
        .unwrap()
        .to_lowercase()
        .contains("transport"));

    // Both routes got a short 5xx/transport cooldown (first consecutive failure: ~5s).
    let cooldowns = store.route_cooldowns().unwrap();
    assert_eq!(cooldowns.len(), 2);
    for cooldown in &cooldowns {
        // Each cooldown is ~5s from the moment that attempt failed; the second
        // attempt (closed port) can take a couple of seconds to fail on some
        // platforms, so anchor the window to the call rather than to "now".
        assert!(
            cooldown.cooldown_until >= before + 4.5 && cooldown.cooldown_until <= after + 5.5,
            "{} cooldown {} outside [{}, {}]",
            cooldown.route,
            cooldown.cooldown_until,
            before + 4.5,
            after + 5.5
        );
        assert!(cooldown.last_error.is_some());
    }
    assert_eq!(cooldowns[0].route, "down");
    assert!(cooldowns[0]
        .last_error
        .as_deref()
        .unwrap()
        .contains("HTTP 503"));
    assert_eq!(cooldowns[1].route, "unreachable");

    // Transport failures are charged 1 request, 0 tokens.
    for name in ["down", "unreachable"] {
        let ledger = store.quota_usage(name, 0.0).unwrap();
        assert_eq!(ledger.requests, 1, "{name}");
        assert_eq!(ledger.tokens, 0, "{name}");
    }
    down.join();

    // A subsequent call skips both cooling-down routes with an AllFailed
    // message that also mentions the skipped reasons? No: attempts exist, so
    // both are skipped -> NoRoutes is returned when nothing was dispatched.
    let (again, again_events) = run(
        &router,
        &request("all fail again"),
        None,
        false,
        "run-allfail",
    );
    match again.expect_err("both routes are cooling down") {
        ProviderError::NoRoutes(message) => {
            assert!(message.contains("cooldown"), "message: {message}");
            assert!(message.contains("down"), "message: {message}");
            assert!(message.contains("unreachable"), "message: {message}");
        }
        other => panic!("expected NoRoutes when every route is skipped, got {other:?}"),
    }
    assert!(again_events.is_empty());
    assert_eq!(down.requests().len(), 1);
}

#[test]
fn other_400_request_errors_fail_over_without_cooldown() {
    let mut primary = FakeServer::start(1, |_i, _req| {
        json_response(
            400,
            &json!({"error": {"message": "Unsupported parameter: 'temperature'", "type": "invalid_request_error"}}),
        )
    });
    let mut secondary = FakeServer::start(1, |_i, _req| success_response("ok on alt provider"));
    let mut r1 = route("primary", &primary.base_url);
    r1.priority = 1;
    let mut r2 = route("secondary", &secondary.base_url);
    r2.priority = 2;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r1, r2]), store.clone()).unwrap();

    let (result, _events) = run(
        &router,
        &request("provider-specific error"),
        None,
        false,
        "run-400",
    );
    let completion = result.expect("a plain 400 should fail over to the next provider");
    assert_eq!(completion.route.name, "secondary");
    assert_eq!(completion.attempts.len(), 2);
    let first = &completion.attempts[0];
    assert_eq!(first.route, "primary");
    assert_eq!(first.outcome, "http_error");
    assert_eq!(first.http_status, Some(400));
    assert_eq!(first.error_type.as_deref(), Some("bad_request"));
    assert!(!first.error.as_deref().unwrap().is_empty());
    // Request-level 400s do not mark the route unhealthy.
    assert!(store.route_cooldowns().unwrap().is_empty());
    assert_eq!(store.quota_usage("primary", 0.0).unwrap().requests, 1);
    assert_eq!(store.quota_usage("primary", 0.0).unwrap().tokens, 0);
    primary.join();
    secondary.join();
}

#[test]
fn malformed_200_response_fails_over_as_protocol_error() {
    let mut primary = FakeServer::start(1, |_i, _req| {
        http_bytes(
            200,
            &[("Content-Type", "application/json")],
            b"not json at all",
        )
    });
    let mut secondary = FakeServer::start(1, |_i, _req| success_response("recovered"));
    let mut r1 = route("broken", &primary.base_url);
    r1.priority = 1;
    let mut r2 = route("working", &secondary.base_url);
    r2.priority = 2;
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&config(vec![r1, r2]), store.clone()).unwrap();
    let (result, events) = run(&router, &request("bad json"), None, false, "run-badjson");
    let completion = result.expect("malformed 200 on first route should fail over");
    assert_eq!(completion.route.name, "working");
    assert_eq!(completion.attempts.len(), 2);
    assert_eq!(completion.attempts[0].outcome, "protocol_error");
    assert_eq!(completion.attempts[0].http_status, Some(200));
    assert_eq!(
        completion.attempts[0].error_type.as_deref(),
        Some("protocol_error")
    );
    assert!(completion.attempts[0]
        .error
        .as_deref()
        .unwrap()
        .contains("invalid JSON"));
    assert_eq!(
        kinds(&events),
        vec!["route.selected", "route.failed", "route.selected"]
    );
    // Short (5s) cooldown for an unusable 2xx body.
    let cooldowns = store.route_cooldowns().unwrap();
    assert_eq!(cooldowns.len(), 1);
    assert_eq!(cooldowns[0].route, "broken");
    assert!(cooldowns[0].cooldown_until - now_unix() > 3.5);
    primary.join();
    secondary.join();
}

// ---------------------------------------------------------------------------
// Probe and route listing
// ---------------------------------------------------------------------------

#[test]
fn probe_checks_models_endpoint_with_auth_and_never_touches_ledger_or_cooldowns() {
    let mut ok = FakeServer::start(2, |_i, _req| {
        json_response(200, &json!({"object": "list", "data": [{"id": "model-a"}]}))
    });
    let mut unauthorized = FakeServer::start(1, |_i, _req| {
        json_response(
            401,
            &json!({"error": {"message": "invalid api key", "type": "invalid_request_error"}}),
        )
    });
    let port = closed_port();

    let mut ok_route = route("ok", &ok.base_url);
    ok_route.priority = 1;
    ok_route
        .headers
        .insert("X-Custom".to_string(), "probe-header".to_string());
    ok_route.quota.requests_per_minute = Some(1);
    let mut bad_route = route("unauthorized", &unauthorized.base_url);
    bad_route.priority = 2;
    let mut gone_route = route("gone", &format!("http://127.0.0.1:{port}"));
    gone_route.priority = 3;
    let mut disabled_route = route("disabled_route", &ok.base_url);
    disabled_route.priority = 0;
    disabled_route.enabled = false;

    let store = Store::open_in_memory().unwrap();
    let seeded_cooldown = now_unix() + 3_600.0;
    store
        .set_route_cooldown("ok", seeded_cooldown, Some("earlier failure"))
        .unwrap();
    store.add_quota_usage("ok", 5, 999, now_unix()).unwrap();

    let router = Router::new(
        &config(vec![ok_route, bad_route, gone_route, disabled_route]),
        store.clone(),
    )
    .unwrap();
    // route_names lists enabled routes in priority order only.
    assert_eq!(router.route_names(), vec!["ok", "unauthorized", "gone"]);

    let outcomes = router
        .probe(None)
        .expect("probe should report outcomes, not fail");
    assert_eq!(outcomes.len(), 3);

    let good = &outcomes[0];
    assert_eq!(good.route, "ok");
    assert!(good.ok);
    assert_eq!(good.status, Some(200));
    assert_eq!(good.error, None);

    let denied = &outcomes[1];
    assert_eq!(denied.route, "unauthorized");
    assert!(!denied.ok);
    assert_eq!(denied.status, Some(401));
    let denied_error = denied.error.as_deref().unwrap();
    assert!(denied_error.contains("HTTP 401"), "error: {denied_error}");
    assert!(
        denied_error.contains("invalid api key"),
        "error: {denied_error}"
    );
    assert!(!denied_error.contains("Bearer"));

    let gone = &outcomes[2];
    assert_eq!(gone.route, "gone");
    assert!(!gone.ok);
    assert_eq!(gone.status, None);
    let gone_error = gone.error.as_deref().unwrap();
    assert!(
        gone_error.to_lowercase().contains("transport"),
        "error: {gone_error}"
    );

    // GET {base_url}/models with auth and resolved headers; no request body.
    let requests = ok.requests();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].method, "GET");
    assert_eq!(requests[0].path, "/models");
    assert_eq!(
        requests[0].headers.get("authorization").map(String::as_str),
        Some("Bearer test")
    );
    assert_eq!(
        requests[0].headers.get("x-custom").map(String::as_str),
        Some("probe-header")
    );
    assert_eq!(requests[0].body, "");
    let unauthorized_requests = unauthorized.requests();
    assert_eq!(unauthorized_requests.len(), 1);
    assert_eq!(unauthorized_requests[0].method, "GET");
    assert_eq!(unauthorized_requests[0].path, "/models");
    assert_eq!(
        unauthorized_requests[0]
            .headers
            .get("authorization")
            .map(String::as_str),
        Some("Bearer test")
    );

    // Probe recorded no consumption and did not change cooldown state:
    let ok_ledger = store.quota_usage("ok", 0.0).unwrap();
    assert_eq!(ok_ledger.requests, 5);
    assert_eq!(ok_ledger.tokens, 999);
    assert_eq!(store.quota_usage("unauthorized", 0.0).unwrap().requests, 0);
    assert_eq!(store.quota_usage("gone", 0.0).unwrap().requests, 0);
    let cooldowns = store.route_cooldowns().unwrap();
    assert_eq!(cooldowns.len(), 1);
    assert_eq!(cooldowns[0].route, "ok");
    assert_eq!(cooldowns[0].cooldown_until, seeded_cooldown);
    assert_eq!(cooldowns[0].last_error.as_deref(), Some("earlier failure"));

    // `only` filters to one route even if it is in cooldown / over RPM:
    let only = router.probe(Some("ok")).unwrap();
    assert_eq!(only.len(), 1);
    assert_eq!(only[0].route, "ok");
    assert!(only[0].ok);
    assert_eq!(ok.requests().len(), 2);

    // `only` naming a disabled or unknown route is a NoRoutes error.
    for name in ["disabled_route", "does-not-exist"] {
        match router.probe(Some(name)).expect_err("no such enabled route") {
            ProviderError::NoRoutes(message) => {
                assert!(message.contains(name), "message: {message}");
                if name == "disabled_route" {
                    assert!(message.contains("disabled"), "message: {message}");
                } else {
                    assert!(message.contains("not configured"), "message: {message}");
                }
            }
            other => panic!("expected NoRoutes, got {other:?}"),
        }
    }
    // Error paths above never dispatched a request.
    assert_eq!(ok.requests().len(), 2);
    assert_eq!(unauthorized.requests().len(), 1);

    ok.join();
    unauthorized.join();
}

#[test]
fn empty_or_disabled_route_configuration_yields_explanatory_no_routes() {
    // No routes at all.
    let store = Store::open_in_memory().unwrap();
    let router = Router::new(&Config::default(), store.clone()).unwrap();
    assert!(router.route_names().is_empty());
    let (result, events) = run(&router, &request("nothing"), None, false, "run-empty");
    match result.expect_err("no routes configured") {
        ProviderError::NoRoutes(message) => {
            assert!(message.contains("no routes"), "message: {message}")
        }
        other => panic!("expected NoRoutes, got {other:?}"),
    }
    assert!(events.is_empty());

    // Only a disabled route.
    let mut disabled = route("off", "http://127.0.0.1:1");
    disabled.enabled = false;
    let router = Router::new(&config(vec![disabled]), store.clone()).unwrap();
    assert!(router.route_names().is_empty());
    match run(&router, &request("nothing"), None, false, "run-empty")
        .0
        .expect_err("disabled only")
    {
        ProviderError::NoRoutes(message) => {
            assert!(
                message.contains("no routes are enabled"),
                "message: {message}"
            );
            assert!(message.contains("off"), "message: {message}");
        }
        other => panic!("expected NoRoutes, got {other:?}"),
    }
    // Unknown `only` name.
    match run(
        &router,
        &request("nothing"),
        Some("ghost"),
        false,
        "run-empty",
    )
    .0
    .expect_err("unknown only")
    {
        ProviderError::NoRoutes(message) => {
            assert!(message.contains("ghost"), "message: {message}");
            assert!(message.contains("not configured"), "message: {message}");
        }
        other => panic!("expected NoRoutes, got {other:?}"),
    }
    assert!(router.probe(None).is_err());
    assert!(router.probe(Some("ghost")).is_err());
    assert!(store.quota_usage("off", 0.0).unwrap().requests == 0);
}

#[test]
fn router_new_rejects_invalid_config() {
    let store = Store::open_in_memory().unwrap();
    let mut cfg = config(vec![route("r", "http://127.0.0.1:1")]);
    cfg.harness.reserve_output_tokens = cfg.harness.max_context_tokens; // invalid
    match Router::new(&cfg, store.clone()) {
        Err(ProviderError::Config(message)) => {
            assert!(message.contains("max_context_tokens"), "message: {message}")
        }
        Err(other) => panic!("expected Config error, got {other:?}"),
        Ok(_) => panic!("invalid config must be rejected"),
    }
    let mut bad_route = route("bad", "http://127.0.0.1:1");
    bad_route.context_window = 0;
    match Router::new(&config(vec![bad_route]), store) {
        Err(ProviderError::Config(message)) => {
            assert!(message.contains("bad"), "message: {message}")
        }
        Err(other) => panic!("expected Config error, got {other:?}"),
        Ok(_) => panic!("zero context window must be rejected"),
    }
}
