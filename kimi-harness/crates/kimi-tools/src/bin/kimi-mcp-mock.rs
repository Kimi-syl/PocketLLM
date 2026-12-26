//! Tiny configurable stdio MCP server used by kimi-tools' integration tests.
//!
//! This is a development/test helper binary (not a built-in tool). It speaks
//! newline-delimited JSON-RPC 2.0 and exercises the client paths the real
//! bundled MCP servers do not cover in unit tests: initialize handshake,
//! paginated tools/list, readOnlyHint annotations, text/non-text content,
//! isError results, JSON-RPC errors, server-initiated ping requests, slow
//! calls (client-side timeout + late response) and handshake failures.
//!
//! Flags:
//!   --page-size N        tools per tools/list page (default 100)
//!   --ping               send a server ping request before list/call replies
//!   --fail-handshake     write a diagnostic to stderr and exit before replying
//!   --hang               receive initialize and never reply (client timeout test)
//!   --reject-handshake   reply to initialize with a JSON-RPC error
//!   --label VALUE        value returned by the `context` tool (after env expansion)

use std::io::{self, BufRead, Write};
use std::thread;
use std::time::Duration;

use serde_json::{json, Value};

const LONG_TOOL: &str =
    "long_tool_name_abcdefghijklmnopqrstuvwxyz_ABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789";
const WEIRD_TOOL: &str = "weird name!";

struct Options {
    page_size: usize,
    ping: bool,
    fail_handshake: bool,
    hang: bool,
    reject_handshake: bool,
    label: String,
}

impl Options {
    fn parse() -> Self {
        let mut opts = Self {
            page_size: 100,
            ping: false,
            fail_handshake: false,
            hang: false,
            reject_handshake: false,
            label: String::new(),
        };
        let args: Vec<String> = std::env::args().skip(1).collect();
        let mut i = 0;
        while i < args.len() {
            match args[i].as_str() {
                "--page-size" => {
                    i += 1;
                    if let Some(v) = args.get(i) {
                        opts.page_size = v.parse::<usize>().unwrap_or(100);
                    }
                }
                "--ping" => opts.ping = true,
                "--fail-handshake" => opts.fail_handshake = true,
                "--hang" => opts.hang = true,
                "--reject-handshake" => opts.reject_handshake = true,
                "--label" => {
                    i += 1;
                    if let Some(v) = args.get(i) {
                        opts.label = v.clone();
                    }
                }
                _ => {}
            }
            i += 1;
        }
        opts.page_size = opts.page_size.max(1);
        opts
    }
}

fn catalog() -> Vec<Value> {
    vec![
        json!({
            "name": "echo",
            "description": "Echo text back as one text content block.",
            "inputSchema": {
                "type": "object",
                "properties": {"text": {"type": "string", "description": "Text to echo."}},
                "required": ["text"],
                "additionalProperties": false
            },
            "annotations": {"readOnlyHint": true}
        }),
        json!({
            "name": "write_note",
            "description": "Pretend to write a note (no annotations, so side-effecting).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "text": {"type": "string"}
                },
                "required": ["path", "text"]
            }
        }),
        json!({
            "name": "multi_block",
            "description": "Returns two text blocks and one image block (no inputSchema on purpose).",
            "annotations": {"readOnlyHint": true}
        }),
        json!({
            "name": "fail",
            "description": "Always returns isError=true with a text detail.",
            "inputSchema": {"type": "object", "properties": {}},
            "annotations": {"readOnlyHint": false}
        }),
        json!({
            "name": "slow",
            "description": "Sleeps for ms milliseconds, then echoes text. Used for timeout tests.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "ms": {"type": "integer"},
                    "text": {"type": "string"}
                }
            },
            "annotations": {"readOnlyHint": true}
        }),
        json!({
            "name": "rpc_error",
            "description": "Replies with a JSON-RPC error instead of a result.",
            "inputSchema": {"type": "object", "properties": {}}
        }),
        json!({
            "name": "config.read",
            "description": "Original name contains a dot; the registry sanitizes it.",
            "inputSchema": {"type": "object", "properties": {}},
            "annotations": {"readOnlyHint": true}
        }),
        json!({
            "name": LONG_TOOL,
            "description": "A deliberately long original name exercising the 64-character limit.",
            "inputSchema": {"type": "object", "properties": {}},
            "annotations": {"readOnlyHint": true}
        }),
        json!({
            "name": WEIRD_TOOL,
            "description": "Original name contains a space and punctuation.",
            "inputSchema": {"type": "object", "properties": {}},
            "annotations": {"readOnlyHint": true}
        }),
        json!({
            "name": "context",
            "description": "Returns the mock server's cwd and selected environment values.",
            "inputSchema": {"type": "object", "properties": {}},
            "annotations": {"readOnlyHint": true}
        }),
    ]
}

fn write_message(out: &mut impl Write, message: &Value) -> io::Result<()> {
    let rendered = serde_json::to_string(message)
        .map_err(|e| io::Error::new(io::ErrorKind::Other, e.to_string()))?;
    out.write_all(rendered.as_bytes())?;
    out.write_all(b"\n")?;
    out.flush()
}

/// Send a server-initiated `ping` request and wait for the client's reply with
/// the matching id. The client must answer `{"jsonrpc":"2.0","id":..,"result":{}}`.
fn server_ping(out: &mut impl Write, input: &mut impl BufRead, next_id: &mut u64) -> bool {
    let id = *next_id;
    *next_id = next_id.wrapping_add(1);
    if write_message(out, &json!({"jsonrpc": "2.0", "id": id, "method": "ping"})).is_err() {
        return false;
    }
    let mut line = String::new();
    loop {
        line.clear();
        match input.read_line(&mut line) {
            Ok(0) | Err(_) => return false,
            Ok(_) => {}
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(value) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        if value.get("method").is_some() {
            // Not a response; keep waiting for the ping reply.
            continue;
        }
        if value.get("id").and_then(Value::as_u64) == Some(id) {
            let ok = value
                .get("result")
                .and_then(Value::as_object)
                .map(|o| o.is_empty())
                .unwrap_or(false);
            if !ok {
                eprintln!("kimi-mcp-mock: invalid ping response: {value}");
            }
            return ok;
        }
    }
}

fn main() {
    let opts = Options::parse();
    eprintln!(
        "kimi-mcp-mock: started (page_size={}, ping={}, label={})",
        opts.page_size, opts.ping, opts.label
    );

    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut input = stdin.lock();
    let mut output = stdout.lock();
    let mut ping_id: u64 = 9_000;

    let mut line = String::new();
    loop {
        line.clear();
        match input.read_line(&mut line) {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let request: Value = match serde_json::from_str(trimmed) {
            Ok(v) => v,
            Err(_) => continue,
        };
        let method = match request.get("method").and_then(Value::as_str) {
            Some(m) => m.to_string(),
            None => continue, // response to one of our pings, consumed inline
        };
        let id = request.get("id").filter(|v| !v.is_null()).cloned();

        match method.as_str() {
            "initialize" => {
                if opts.fail_handshake {
                    eprintln!(
                        "mock handshake failure: intentional test failure detail (missing happy thoughts)"
                    );
                    std::process::exit(3);
                }
                if opts.hang {
                    loop {
                        thread::sleep(Duration::from_secs(3600));
                    }
                }
                if let Some(id) = id {
                    if opts.reject_handshake {
                        let _ = write_message(
                            &mut output,
                            &json!({
                                "jsonrpc": "2.0",
                                "id": id,
                                "error": {"code": -32000, "message": "mock initialize rejected"}
                            }),
                        );
                    } else {
                        let _ = write_message(
                            &mut output,
                            &json!({
                                "jsonrpc": "2.0",
                                "id": id,
                                "result": {
                                    "protocolVersion": "2024-11-05",
                                    "capabilities": {"tools": {"listChanged": false}},
                                    "serverInfo": {"name": "kimi-mcp-mock", "version": "0.1.0"}
                                }
                            }),
                        );
                    }
                }
            }
            "notifications/initialized" => {
                // Notification: no reply.
            }
            "tools/list" => {
                if opts.ping && !server_ping(&mut output, &mut input, &mut ping_id) {
                    eprintln!("kimi-mcp-mock: ping round-trip failed during tools/list");
                    std::process::exit(4);
                }
                let all = catalog();
                let total = all.len();
                let cursor = request
                    .get("params")
                    .and_then(|p| p.get("cursor"))
                    .and_then(Value::as_str);
                let start = cursor
                    .and_then(|c| c.strip_prefix("page-"))
                    .and_then(|n| n.parse::<usize>().ok())
                    .unwrap_or(0)
                    .min(total);
                let end = start.saturating_add(opts.page_size).min(total);
                let page: Vec<Value> = all[start..end].to_vec();
                let mut result = json!({"tools": page});
                if end < total {
                    result["nextCursor"] = json!(format!("page-{end}"));
                }
                if let Some(id) = id {
                    let _ = write_message(
                        &mut output,
                        &json!({"jsonrpc": "2.0", "id": id, "result": result}),
                    );
                }
            }
            "tools/call" => {
                let params = request.get("params");
                let name = params
                    .and_then(|p| p.get("name"))
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                let arguments = params
                    .and_then(|p| p.get("arguments"))
                    .cloned()
                    .unwrap_or_else(|| json!({}));
                let arg_str = |key: &str| -> String {
                    arguments
                        .get(key)
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string()
                };
                let mut rpc_error: Option<&'static str> = None;
                let result: Value = match name.as_str() {
                    "echo" => json!({
                        "content": [{"type": "text", "text": format!("echo: {}", arg_str("text"))}]
                    }),
                    "write_note" => json!({
                        "content": [{"type": "text", "text": format!("noted {}", arg_str("path"))}]
                    }),
                    "multi_block" => json!({
                        "content": [
                            {"type": "text", "text": "first block"},
                            {"type": "text", "text": "second block"},
                            {"type": "image", "data": "AAAA", "mimeType": "image/png"}
                        ]
                    }),
                    "fail" => json!({
                        "isError": true,
                        "content": [{"type": "text", "text": "mock tool failed deliberately"}]
                    }),
                    "slow" => {
                        let ms = arguments
                            .get("ms")
                            .and_then(Value::as_u64)
                            .unwrap_or(1_500)
                            .min(60_000);
                        thread::sleep(Duration::from_millis(ms));
                        json!({
                            "content": [{"type": "text", "text": format!("echo: {}", arg_str("text"))}]
                        })
                    }
                    "rpc_error" => {
                        rpc_error = Some("mock rpc failure for rpc_error");
                        Value::Null
                    }
                    "config.read" => json!({
                        "content": [{"type": "text", "text": "called: config.read"}]
                    }),
                    "context" => {
                        let cwd = std::env::current_dir()
                            .map(|p| p.display().to_string())
                            .unwrap_or_else(|_| "<unknown>".to_string());
                        let marker = std::env::var("KIMI_MOCK_MARKER")
                            .unwrap_or_else(|_| "<unset>".to_string());
                        json!({
                            "content": [{
                                "type": "text",
                                "text": format!("cwd={cwd}\nmarker={marker}\nlabel={}", opts.label)
                            }]
                        })
                    }
                    other => {
                        if other == WEIRD_TOOL
                            || other == LONG_TOOL
                            || other.starts_with("long_tool_name_")
                        {
                            json!({
                                "content": [{"type": "text", "text": format!("called original: {other}")}]
                            })
                        } else {
                            json!({
                                "isError": true,
                                "content": [{"type": "text", "text": format!("unknown mock tool: {other}")}]
                            })
                        }
                    }
                };
                if opts.ping && !server_ping(&mut output, &mut input, &mut ping_id) {
                    eprintln!(
                        "kimi-mcp-mock: ping round-trip failed during tools/call for '{name}'"
                    );
                    std::process::exit(4);
                }
                if let Some(id) = id {
                    if let Some(message) = rpc_error {
                        let _ = write_message(
                            &mut output,
                            &json!({
                                "jsonrpc": "2.0",
                                "id": id,
                                "error": {"code": -32000, "message": message}
                            }),
                        );
                    } else {
                        let _ = write_message(
                            &mut output,
                            &json!({"jsonrpc": "2.0", "id": id, "result": result}),
                        );
                    }
                }
            }
            other => {
                if let Some(id) = id {
                    let _ = write_message(
                        &mut output,
                        &json!({
                            "jsonrpc": "2.0",
                            "id": id,
                            "error": {"code": -32601, "message": format!("Method not found: {other}")}
                        }),
                    );
                }
            }
        }
    }
}
