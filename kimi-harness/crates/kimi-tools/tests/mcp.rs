//! Integration tests for the stdio MCP client, driven by the crate's own
//! `kimi-mcp-mock` helper binary (Cargo sets CARGO_BIN_EXE_<name> here).

use std::collections::BTreeMap;
use std::fs;
use std::path::PathBuf;
use std::time::Instant;

use kimi_core::{Config, McpServerConfig, Store};
use kimi_tools::{ToolOutcome, ToolRegistry};
use serde_json::{json, Value};
use tempfile::TempDir;

const MOCK: &str = env!("CARGO_BIN_EXE_kimi-mcp-mock");
const LONG_ORIGINAL: &str =
    "long_tool_name_abcdefghijklmnopqrstuvwxyz_ABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789";

struct Env {
    _tmp: TempDir,
    workspace: PathBuf,
    data_dir: PathBuf,
    store: Store,
}

/// Tempdirs live under Cargo's `target/tmp` (inside the workspace) because
/// some sandboxed test runners deny writes to the OS temp directory.
fn test_tempdir() -> TempDir {
    let base = PathBuf::from(env!("CARGO_TARGET_TMPDIR"));
    fs::create_dir_all(&base).expect("create cargo target tmp dir");
    tempfile::Builder::new()
        .prefix("kimi-tools-mcp-")
        .tempdir_in(&base)
        .expect("create temp dir under cargo target tmp")
}

impl Env {
    fn new() -> Self {
        let tmp = test_tempdir();
        let workspace = tmp.path().join("ws");
        fs::create_dir_all(&workspace).unwrap();
        let data_dir = workspace.join(".kimi");
        Self {
            _tmp: tmp,
            workspace,
            data_dir,
            store: Store::open_in_memory().unwrap(),
        }
    }
}

fn mock_server(args: &[&str]) -> McpServerConfig {
    McpServerConfig {
        command: MOCK.to_string(),
        args: args.iter().map(|s| s.to_string()).collect(),
        env: BTreeMap::new(),
        cwd: None,
        enabled: true,
    }
}

fn single_server_config(name: &str, server: McpServerConfig, timeout_secs: u64) -> Config {
    let mut cfg = Config::default();
    cfg.harness.tool_timeout_secs = timeout_secs;
    cfg.mcp_servers.insert(name.to_string(), server);
    cfg
}

fn try_registry(env: &Env, cfg: &Config) -> Result<ToolRegistry, kimi_tools::ToolError> {
    ToolRegistry::new(cfg, &env.workspace, &env.data_dir, env.store.clone())
}

fn must_registry(env: &Env, cfg: &Config) -> ToolRegistry {
    match try_registry(env, cfg) {
        Ok(reg) => reg,
        Err(e) => panic!("registry construction failed: {e}"),
    }
}

fn call(reg: &mut ToolRegistry, name: &str, args: Value) -> ToolOutcome {
    reg.execute(name, &args.to_string(), "mcp-test-session")
}

fn ok(outcome: &ToolOutcome) -> &str {
    assert!(
        !outcome.is_error,
        "expected success from MCP tool, got error: {}",
        outcome.content
    );
    &outcome.content
}

#[test]
fn mcp_handshake_paginates_discovers_and_calls() {
    let env = Env::new();
    let mut cfg = single_server_config("mock", mock_server(&["--page-size", "2", "--ping"]), 5);
    // A disabled server must never be spawned or contacted.
    cfg.mcp_servers.insert(
        "disabled".to_string(),
        McpServerConfig {
            command: "kimi-tool-that-definitely-does-not-exist".to_string(),
            args: Vec::new(),
            env: BTreeMap::new(),
            cwd: None,
            enabled: false,
        },
    );
    let mut reg = must_registry(&env, &cfg);

    let names = reg.tool_names();
    let schema_names: Vec<String> = reg
        .schemas()
        .iter()
        .map(|s| s.function.name.clone())
        .collect();
    assert_eq!(names, schema_names);
    let mut sorted = names.clone();
    sorted.sort();
    assert_eq!(names, sorted, "tool names/schemas must be sorted by name");
    assert_eq!(
        reg.schemas(),
        reg.schemas(),
        "schemas must be deterministic"
    );
    assert!(!names.iter().any(|n| n.contains("disabled")));

    let mcp_names: Vec<&str> = names
        .iter()
        .filter(|n| n.starts_with("mcp__"))
        .map(String::as_str)
        .collect();
    assert_eq!(
        mcp_names.len(),
        10,
        "expected 10 discovered tools: {mcp_names:?}"
    );
    for expected in [
        "mcp__mock__echo",
        "mcp__mock__write_note",
        "mcp__mock__multi_block",
        "mcp__mock__fail",
        "mcp__mock__slow",
        "mcp__mock__rpc_error",
        "mcp__mock__config_read",
        "mcp__mock__weird_name_",
        "mcp__mock__context",
    ] {
        assert!(
            mcp_names.contains(&expected),
            "missing {expected}: {mcp_names:?}"
        );
    }
    let long_name = *mcp_names
        .iter()
        .find(|n| n.starts_with("mcp__mock__long_tool_name"))
        .expect("truncated long tool name should start with its sanitized prefix");
    assert_eq!(long_name.chars().count(), 64, "{long_name}");
    let suffix = &long_name[long_name.len() - 8..];
    assert!(
        suffix.chars().all(|c| c.is_ascii_hexdigit()),
        "long names need a short hex hash suffix: {long_name}"
    );
    for name in &mcp_names {
        assert!(name.len() <= 64, "tool name too long: {name}");
        assert!(
            name.chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-'),
            "tool name has disallowed characters: {name}"
        );
    }
    // Built-ins are still present alongside discovered MCP tools.
    for builtin in ["read_file", "write_file", "update_state", "history_search"] {
        assert!(
            names.iter().any(|n| n == builtin),
            "missing builtin {builtin}"
        );
    }
    assert!(reg.is_known("mcp__mock__echo"));
    assert!(!reg.is_known("mcp__mock__missing"));

    // Side-effecting classification: only explicit readOnlyHint=true is safe.
    for read_only in [
        "mcp__mock__echo",
        "mcp__mock__multi_block",
        "mcp__mock__slow",
        "mcp__mock__config_read",
        "mcp__mock__weird_name_",
        "mcp__mock__context",
        long_name,
    ] {
        assert!(
            !reg.side_effecting(read_only),
            "{read_only} should be read-only (readOnlyHint=true)"
        );
    }
    for side_effecting in [
        "mcp__mock__write_note",
        "mcp__mock__fail",
        "mcp__mock__rpc_error",
    ] {
        assert!(
            reg.side_effecting(side_effecting),
            "{side_effecting} should be fail-safe side-effecting"
        );
    }

    // Schemas come from the server: description, inputSchema, and the default
    // object schema when the server omits inputSchema.
    let schemas = reg.schemas();
    let find = |name: &str| {
        schemas
            .iter()
            .find(|s| s.function.name == name)
            .unwrap_or_else(|| panic!("schema {name} missing"))
            .clone()
    };
    let echo = find("mcp__mock__echo");
    assert!(echo.function.description.contains("Echo text"));
    assert_eq!(
        echo.function.parameters["properties"]["text"]["type"],
        "string"
    );
    assert_eq!(echo.function.parameters["required"], json!(["text"]));
    let multi = find("mcp__mock__multi_block");
    assert_eq!(
        multi.function.parameters,
        json!({"type": "object", "properties": {}}),
        "missing inputSchema must default to an empty object schema"
    );

    // --- tools/call: read-only echo, plain side-effecting call ---
    let out = call(&mut reg, "mcp__mock__echo", json!({"text": "hello"}));
    assert_eq!(ok(&out), "echo: hello");
    let out = call(
        &mut reg,
        "mcp__mock__write_note",
        json!({"path": "notes/todo.txt", "text": "buy milk"}),
    );
    assert_eq!(ok(&out), "noted notes/todo.txt");

    // Multiple text blocks are joined with newlines; non-text blocks are
    // JSON-stringified briefly (so the image type and mimeType are visible).
    let out = call(&mut reg, "mcp__mock__multi_block", json!({}));
    let content = ok(&out);
    assert!(
        content.starts_with("first block\nsecond block\n"),
        "text blocks should be newline-joined: {content:?}"
    );
    assert!(content.contains("\"type\":\"image\""), "{content}");
    assert!(content.contains("image/png"), "{content}");
    assert!(content.contains("AAAA"), "{content}");

    // result.isError=true is a tool error, with the server's text preserved.
    let out = call(&mut reg, "mcp__mock__fail", json!({}));
    assert!(
        out.is_error,
        "isError=true must map to is_error: {}",
        out.content
    );
    assert_eq!(out.content, "mock tool failed deliberately");

    // JSON-RPC error => is_error, with server name, code and message.
    let out = call(&mut reg, "mcp__mock__rpc_error", json!({}));
    assert!(
        out.is_error,
        "JSON-RPC error must map to is_error: {}",
        out.content
    );
    let lower = out.content.to_lowercase();
    assert!(lower.contains("json-rpc error"), "{}", out.content);
    assert!(out.content.contains("-32000"), "{}", out.content);
    assert!(
        out.content.contains("mock rpc failure for rpc_error"),
        "{}",
        out.content
    );
    assert!(out.content.contains("mock"), "{}", out.content);

    // Mapping back to the original tool names: dotted, weird and very long.
    let out = call(&mut reg, "mcp__mock__config_read", json!({}));
    assert_eq!(ok(&out), "called: config.read");
    let out = call(&mut reg, "mcp__mock__weird_name_", json!({}));
    assert_eq!(ok(&out), "called original: weird name!");
    let out = call(&mut reg, long_name, json!({}));
    assert_eq!(ok(&out), format!("called original: {LONG_ORIGINAL}"));

    // Argument errors for MCP tools are reported as tool errors, not panics.
    let out = reg.execute("mcp__mock__echo", "[]", "s");
    assert!(out.is_error);
    assert!(
        out.content.contains("must be a JSON object"),
        "{}",
        out.content
    );
    let out = reg.execute("mcp__mock__echo", "{bad json", "s");
    assert!(out.is_error);
    assert!(out.content.contains("not valid JSON"), "{}", out.content);
    let out = call(&mut reg, "mcp__mock__missing", json!({}));
    assert!(out.is_error);
    assert!(out.content.contains("unknown tool"), "{}", out.content);

    // The mock is still healthy after all those calls (including errors).
    let out = call(&mut reg, "mcp__mock__echo", json!({"text": "still alive"}));
    assert_eq!(ok(&out), "echo: still alive");

    // close() is idempotent and makes MCP calls fail clearly.
    reg.close();
    reg.close();
    let out = call(&mut reg, "mcp__mock__echo", json!({"text": "after close"}));
    assert!(
        out.is_error,
        "MCP call after close must fail: {}",
        out.content
    );
    assert!(
        out.content.to_lowercase().contains("closed"),
        "{}",
        out.content
    );
    assert_eq!(reg.tool_names(), names, "schemas remain listed after close");
    // Built-ins remain usable after close.
    fs::write(env.workspace.join("after_close.txt"), "ok\n").unwrap();
    let out = call(&mut reg, "read_file", json!({"path": "after_close.txt"}));
    assert!(ok(&out).contains("1: ok"));
}

#[test]
fn mcp_handshake_failures_include_server_name_and_stderr_tail() {
    let env = Env::new();

    // Server exits before answering initialize; its stderr must be in the error.
    let cfg = single_server_config("broken", mock_server(&["--fail-handshake"]), 5);
    let start = Instant::now();
    let err = match try_registry(&env, &cfg) {
        Ok(_) => panic!("a failing handshake must abort registry construction"),
        Err(e) => e,
    };
    let elapsed = start.elapsed();
    let msg = err.to_string();
    assert!(msg.contains("broken"), "server name missing: {msg}");
    assert!(msg.contains("MCP server"), "{msg}");
    assert!(
        msg.contains("mock handshake failure") || msg.contains("intentional test failure detail"),
        "stderr tail missing: {msg}"
    );
    assert!(msg.contains("stderr"), "{msg}");
    assert!(
        elapsed.as_secs() < 4,
        "failed handshake should not hang: {elapsed:?}"
    );

    // Server answers initialize with a JSON-RPC error.
    let cfg = single_server_config("rejector", mock_server(&["--reject-handshake"]), 5);
    let err = match try_registry(&env, &cfg) {
        Ok(_) => panic!("a rejected handshake must abort registry construction"),
        Err(e) => e,
    };
    let msg = err.to_string();
    assert!(msg.contains("rejector"), "{msg}");
    assert!(msg.contains("mock initialize rejected"), "{msg}");
    assert!(msg.contains("JSON-RPC error"), "{msg}");

    // A later failing server aborts construction and earlier children are
    // closed by the cleanup path (the call still returns promptly).
    let mut cfg = Config::default();
    cfg.harness.tool_timeout_secs = 5;
    cfg.mcp_servers
        .insert("alpha_first".to_string(), mock_server(&[]));
    cfg.mcp_servers.insert(
        "broken_second".to_string(),
        mock_server(&["--fail-handshake"]),
    );
    let start = Instant::now();
    let err = match try_registry(&env, &cfg) {
        Ok(_) => panic!("second server failure must abort construction"),
        Err(e) => e,
    };
    let elapsed = start.elapsed();
    let msg = err.to_string();
    assert!(msg.contains("broken_second"), "{msg}");
    assert!(msg.contains("mock handshake failure"), "{msg}");
    assert!(
        elapsed.as_secs() < 4,
        "cleanup should be prompt: {elapsed:?}"
    );

    // cwd pointing at a nonexistent directory is reported as a server error.
    let mut srv = mock_server(&[]);
    srv.cwd = Some("no/such/cwd".to_string());
    let err = match try_registry(&env, &single_server_config("badcwd", srv, 5)) {
        Ok(_) => panic!("bad cwd must abort registry construction"),
        Err(e) => e,
    };
    let msg = err.to_string();
    assert!(msg.contains("badcwd"), "{msg}");
    assert!(msg.contains("cwd"), "{msg}");
}

#[test]
fn mcp_handshake_timeout_is_bounded_and_reaps_child() {
    let env = Env::new();
    // The mock accepts initialize and never replies; client timeout is 1s.
    let cfg = single_server_config("slowpoke", mock_server(&["--hang"]), 1);
    let start = Instant::now();
    let err = match try_registry(&env, &cfg) {
        Ok(_) => panic!("a hanging handshake must fail after the configured timeout"),
        Err(e) => e,
    };
    let elapsed = start.elapsed();
    let msg = err.to_string();
    assert!(msg.contains("slowpoke"), "server name missing: {msg}");
    assert!(msg.to_lowercase().contains("timed out"), "{msg}");
    assert!(msg.contains("timeout_secs=1"), "{msg}");
    assert!(msg.contains("initialize"), "{msg}");
    assert!(
        elapsed.as_secs() < 4,
        "handshake timeout must not hang much beyond tool_timeout_secs=1: {elapsed:?}"
    );

    // After the failed construction, a normal server still works.
    let cfg = single_server_config("mock", mock_server(&[]), 5);
    let mut reg = must_registry(&env, &cfg);
    let out = call(&mut reg, "mcp__mock__echo", json!({"text": "recovered"}));
    assert_eq!(ok(&out), "echo: recovered");
}

#[test]
fn mcp_call_timeout_returns_error_then_next_call_skips_late_response() {
    let env = Env::new();
    // No --ping here: the single-threaded mock must be free to pick up the
    // client's next request from its stdin queue as soon as the slow handler
    // returns. (Server ping handling is covered by the first MCP test.)
    let cfg = single_server_config("mock", mock_server(&["--page-size", "100"]), 1);
    let mut reg = must_registry(&env, &cfg);

    // slow sleeps 1300ms while the client timeout is 1s. The server is NOT
    // killed, so its late response for this request id arrives later.
    let start = Instant::now();
    let out = call(
        &mut reg,
        "mcp__mock__slow",
        json!({"ms": 1300, "text": "late-slow"}),
    );
    let elapsed = start.elapsed();
    assert!(
        out.is_error,
        "timed-out call must be an error: {}",
        out.content
    );
    let lower = out.content.to_lowercase();
    assert!(lower.contains("timed out"), "{}", out.content);
    assert!(out.content.contains("timeout_secs=1"), "{}", out.content);
    assert!(out.content.contains("tools/call"), "{}", out.content);
    assert!(out.content.contains("mock"), "{}", out.content);
    assert!(
        elapsed.as_secs() < 3,
        "tools/call timeout was not enforced promptly: {elapsed:?}"
    );

    // The next call must ignore the late response to the slow request and
    // return its own echo.
    let out = call(
        &mut reg,
        "mcp__mock__echo",
        json!({"text": "after-timeout"}),
    );
    assert_eq!(
        ok(&out),
        "echo: after-timeout",
        "next call got the late response from the timed-out request?"
    );
    // Subsequent calls keep working normally.
    let out = call(&mut reg, "mcp__mock__multi_block", json!({}));
    assert!(ok(&out).starts_with("first block\nsecond block\n"));
    reg.close();
}

#[test]
fn mcp_server_receives_expanded_command_args_env_and_relative_cwd() {
    let env = Env::new();
    fs::create_dir_all(env.workspace.join("sub")).unwrap();
    let parent_var = "KIMI_TOOLS_MCP_PARENT_VAR";
    let bin_var = "KIMI_TOOLS_MCP_BIN";
    // Unique variable names only used by this test.
    unsafe {
        std::env::set_var(parent_var, "expanded-ok");
        std::env::set_var(bin_var, MOCK);
    }
    let srv = McpServerConfig {
        command: format!("${{{bin_var}}}"),
        args: vec![
            "--page-size".to_string(),
            "100".to_string(),
            "--label".to_string(),
            format!("label-${{{parent_var}}}"),
        ],
        env: BTreeMap::from([(
            "KIMI_MOCK_MARKER".to_string(),
            format!("marker-${{{parent_var}}}"),
        )]),
        cwd: Some("sub".to_string()),
        enabled: true,
    };
    let cfg = single_server_config("mock", srv, 5);
    let result = try_registry(&env, &cfg);
    unsafe {
        std::env::remove_var(parent_var);
        std::env::remove_var(bin_var);
    }
    let mut reg = match result {
        Ok(r) => r,
        Err(e) => panic!("mock server with ${{VAR}} command/env/args should start: {e}"),
    };
    let out = call(&mut reg, "mcp__mock__context", json!({}));
    let content = ok(&out);
    assert!(
        content.contains("marker=marker-expanded-ok"),
        "env value ${{VAR}} should be expanded: {content}"
    );
    assert!(
        content.contains("label=label-expanded-ok"),
        "arg ${{VAR}} should be expanded: {content}"
    );
    let cwd_line = content
        .lines()
        .find(|l| l.starts_with("cwd="))
        .unwrap_or_else(|| panic!("no cwd line in {content}"));
    let cwd = PathBuf::from(&cwd_line["cwd=".len()..]);
    let got = fs::canonicalize(&cwd).expect("mock cwd should exist");
    let want = fs::canonicalize(env.workspace.join("sub")).unwrap();
    assert_eq!(
        got, want,
        "MCP server did not start in the configured relative cwd"
    );
}
