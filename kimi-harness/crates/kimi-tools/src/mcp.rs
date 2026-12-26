//! Dependency-free synchronous stdio JSON-RPC 2.0 client for MCP servers.
//!
//! Transport is newline-delimited JSON over the child's stdin/stdout. A reader
//! thread turns stdout lines into channel messages, and a second thread
//! continuously drains stderr into a bounded tail that is attached to every
//! error. Requests are matched by numeric id: notifications are ignored,
//! server `ping` requests are answered, and late responses to earlier
//! timed-out requests are skipped when waiting for a newer id.

use std::collections::HashSet;
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use kimi_core::config::{expand_env, McpServerConfig};
use kimi_core::sha256_hex;
use serde_json::{json, Value};

use crate::{ToolError, ToolOutcome};

const MCP_PROTOCOL_VERSION: &str = "2024-11-05";
const CLIENT_NAME: &str = "kimi-harness";
const CLIENT_VERSION: &str = "0.1.0";
const MAX_MCP_TOOLS: usize = 500;
const MAX_TOOL_NAME_CHARS: usize = 64;
const STDERR_TAIL_BYTES: usize = 8 * 1024;

pub(crate) struct McpTool {
    pub(crate) name: String,
    pub(crate) description: String,
    pub(crate) input_schema: Value,
    pub(crate) read_only: bool,
}

enum StdoutEvent {
    Line(String),
    Closed,
    Error(String),
}

pub(crate) struct McpClient {
    server_name: String,
    child: Option<Child>,
    stdin: Option<ChildStdin>,
    rx: Receiver<StdoutEvent>,
    stderr_tail: Arc<Mutex<String>>,
    next_id: u64,
    request_timeout: Duration,
    closed: bool,
}

fn default_input_schema() -> Value {
    json!({"type": "object", "properties": {}})
}

fn sanitize_component(raw: &str) -> String {
    if raw.is_empty() {
        return "_".to_string();
    }
    raw.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

/// Build the provider-facing tool name for an MCP tool.
///
/// Characters outside `[A-Za-z0-9_-]` become `_`. If the resulting
/// `mcp__{server}__{tool}` name is longer than 64 characters it is shortened
/// to a 55-character prefix plus `_` and an 8-hex-digit SHA-256 suffix of the
/// unsanitized identity. The mapping back to the original tool name lives in
/// the registry, never in this string.
pub(crate) fn tool_name(server: &str, tool: &str) -> String {
    let full = format!(
        "mcp__{}__{}",
        sanitize_component(server),
        sanitize_component(tool)
    );
    if full.chars().count() <= MAX_TOOL_NAME_CHARS {
        return full;
    }
    let digest = sha256_hex(format!("mcp__{server}__{tool}").as_bytes());
    let hash = &digest[..8];
    let prefix_len = MAX_TOOL_NAME_CHARS - 1 - hash.len();
    let prefix: String = full.chars().take(prefix_len).collect();
    format!("{prefix}_{hash}")
}

fn append_stderr_tail(shared: &Arc<Mutex<String>>, text: &str) {
    if let Ok(mut tail) = shared.lock() {
        tail.push_str(text);
        if tail.len() > STDERR_TAIL_BYTES {
            let mut cut = tail.len() - STDERR_TAIL_BYTES;
            while cut < tail.len() && !tail.is_char_boundary(cut) {
                cut += 1;
            }
            tail.drain(..cut);
        }
    }
}

/// Human-readable seconds for timeout messages: whole numbers stay integers
/// (matching `timeout_secs=1`), fractional remaining handshake budgets get one
/// decimal place.
fn time_label(d: Duration) -> String {
    if d.subsec_millis() == 0 {
        format!("{}", d.as_secs())
    } else {
        format!("{:.1}", d.as_secs_f64())
    }
}

fn brief_json(value: &Value, max_chars: usize) -> String {
    let rendered = serde_json::to_string(value).unwrap_or_else(|_| "\"?\"".to_string());
    if rendered.chars().count() <= max_chars {
        rendered
    } else {
        let head: String = rendered.chars().take(max_chars).collect();
        format!("{head}…[truncated]")
    }
}

impl McpClient {
    /// Spawn one MCP server, perform the initialize handshake, discover every
    /// page of tools, and return the connected client plus discovered tools.
    /// On any failure the child is killed and reaped before returning `Err`.
    pub(crate) fn connect(
        server_name: &str,
        cfg: &McpServerConfig,
        workspace: &Path,
        timeout: Duration,
    ) -> Result<(Self, Vec<McpTool>), ToolError> {
        let server_error = |message: String| ToolError::Mcp {
            server: server_name.to_string(),
            message,
        };
        let command = expand_env(&cfg.command);
        if command.trim().is_empty() {
            return Err(server_error(
                "configuration has an empty command".to_string(),
            ));
        }
        let args: Vec<String> = cfg.args.iter().map(|a| expand_env(a)).collect();
        let cwd: PathBuf = match cfg.cwd.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            Some(raw) => {
                let expanded = expand_env(raw);
                let given = PathBuf::from(&expanded);
                let joined = if given.is_absolute() {
                    given
                } else {
                    workspace.join(given)
                };
                fs::canonicalize(&joined).map_err(|e| {
                    server_error(format!("cannot resolve configured cwd '{expanded}': {e}"))
                })?
            }
            None => workspace.to_path_buf(),
        };
        if !cwd.is_dir() {
            return Err(server_error(format!(
                "configured cwd is not a directory: {}",
                cwd.display()
            )));
        }

        let mut cmd = Command::new(&command);
        cmd.args(&args)
            .current_dir(&cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        for (key, value) in &cfg.env {
            cmd.env(key, expand_env(value));
        }
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            // CREATE_NO_WINDOW: pipes only, no flashing console window.
            cmd.creation_flags(0x0800_0000);
        }
        let mut child = cmd
            .spawn()
            .map_err(|e| server_error(format!("failed to start command '{command}': {e}")))?;
        let pipes = (child.stdin.take(), child.stdout.take(), child.stderr.take());
        let (Some(stdin), Some(stdout), Some(stderr)) = pipes else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(server_error(
                "failed to capture stdio pipes for the MCP server".to_string(),
            ));
        };

        let (tx, rx) = mpsc::channel::<StdoutEvent>();
        let _stdout_reader = thread::spawn(move || {
            let mut reader = BufReader::new(stdout);
            loop {
                let mut buf: Vec<u8> = Vec::new();
                match reader.read_until(b'\n', &mut buf) {
                    Ok(0) => {
                        let _ = tx.send(StdoutEvent::Closed);
                        break;
                    }
                    Ok(_) => {
                        while buf
                            .last()
                            .map(|b| *b == b'\n' || *b == b'\r')
                            .unwrap_or(false)
                        {
                            buf.pop();
                        }
                        if buf.is_empty() {
                            continue;
                        }
                        // Non-UTF-8 stdout noise is not protocol data; ignore
                        // it rather than killing an otherwise working server.
                        if let Ok(line) = String::from_utf8(buf) {
                            if tx.send(StdoutEvent::Line(line)).is_err() {
                                break;
                            }
                        }
                    }
                    Err(e) => {
                        let _ = tx.send(StdoutEvent::Error(e.to_string()));
                        break;
                    }
                }
            }
        });

        let stderr_tail = Arc::new(Mutex::new(String::new()));
        let stderr_shared = Arc::clone(&stderr_tail);
        let _stderr_reader = thread::spawn(move || {
            let mut stderr = stderr;
            let mut buf = [0u8; 4096];
            loop {
                match stderr.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        let text = String::from_utf8_lossy(&buf[..n]);
                        append_stderr_tail(&stderr_shared, &text);
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                    Err(_) => break,
                }
            }
        });

        let mut client = Self {
            server_name: server_name.to_string(),
            child: Some(child),
            stdin: Some(stdin),
            rx,
            stderr_tail,
            next_id: 1,
            request_timeout: timeout,
            closed: false,
        };
        match client.handshake_and_list(timeout) {
            Ok(tools) => Ok((client, tools)),
            Err(err) => {
                client.close();
                Err(err)
            }
        }
    }

    /// Remaining slice of the single overall handshake deadline established by
    /// `handshake_and_list`. `tool_timeout_secs` bounds the whole handshake,
    /// not merely each individual request/page.
    fn handshake_remaining(
        &self,
        deadline: Instant,
        total: Duration,
        method: &str,
    ) -> Result<Duration, ToolError> {
        let now = Instant::now();
        if now >= deadline {
            let label = time_label(total);
            return Err(self.error_with_tail(format!(
                "timed out after {label}s (timeout_secs={label}) during handshake while waiting for {method} response"
            )));
        }
        Ok(deadline.saturating_duration_since(now))
    }

    fn handshake_and_list(&mut self, timeout: Duration) -> Result<Vec<McpTool>, ToolError> {
        let deadline = Instant::now() + timeout;
        let init_params = json!({
            "protocolVersion": MCP_PROTOCOL_VERSION,
            "capabilities": {},
            "clientInfo": {"name": CLIENT_NAME, "version": CLIENT_VERSION}
        });
        let remaining = self.handshake_remaining(deadline, timeout, "initialize")?;
        let _init_result = self.request("initialize", init_params, remaining)?;
        self.notify("notifications/initialized", None)?;

        let mut tools: Vec<McpTool> = Vec::new();
        let mut cursor: Option<String> = None;
        let mut seen_cursors: HashSet<String> = HashSet::new();
        let mut pages = 0usize;
        loop {
            let params = match &cursor {
                Some(c) => json!({"cursor": c}),
                None => json!({}),
            };
            let remaining = self.handshake_remaining(deadline, timeout, "tools/list")?;
            let result = self.request("tools/list", params, remaining)?;
            if let Some(arr) = result.get("tools").and_then(Value::as_array) {
                for item in arr {
                    if tools.len() >= MAX_MCP_TOOLS {
                        break;
                    }
                    let Some(obj) = item.as_object() else {
                        continue;
                    };
                    let Some(name) = obj.get("name").and_then(Value::as_str) else {
                        continue;
                    };
                    if name.is_empty() {
                        continue;
                    }
                    let description = obj
                        .get("description")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    let input_schema = obj
                        .get("inputSchema")
                        .cloned()
                        .filter(|v| v.is_object())
                        .unwrap_or_else(default_input_schema);
                    // Fail-safe: only an explicit boolean `true` marks a tool
                    // read-only. Missing/unknown annotations mean side-effecting.
                    let read_only = obj
                        .get("annotations")
                        .and_then(|a| a.get("readOnlyHint"))
                        .and_then(Value::as_bool)
                        .unwrap_or(false);
                    tools.push(McpTool {
                        name: name.to_string(),
                        description,
                        input_schema,
                        read_only,
                    });
                }
            }
            if tools.len() >= MAX_MCP_TOOLS {
                break;
            }
            let next = result
                .get("nextCursor")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            match next {
                None => break,
                Some(next) => {
                    if !seen_cursors.insert(next.clone()) {
                        // A repeated cursor would loop forever; treat it as
                        // the end of pagination.
                        break;
                    }
                    cursor = Some(next);
                }
            }
            pages += 1;
            if pages > 100 {
                break;
            }
        }
        Ok(tools)
    }

    fn notify(&mut self, method: &str, params: Option<Value>) -> Result<(), ToolError> {
        let mut message = json!({"jsonrpc": "2.0", "method": method});
        if let Some(p) = params {
            message["params"] = p;
        }
        self.write_message(&message, method)
    }

    fn write_message(&mut self, message: &Value, context: &str) -> Result<(), ToolError> {
        let mut line = match serde_json::to_string(message) {
            Ok(s) => s,
            Err(e) => return Err(self.error_with_tail(format!("cannot encode {context}: {e}"))),
        };
        line.push('\n');
        let written = match self.stdin.as_mut() {
            Some(stdin) => stdin.write_all(line.as_bytes()).and_then(|_| stdin.flush()),
            None => {
                return Err(self.error_with_tail(format!("cannot write {context}: stdin is closed")))
            }
        };
        if let Err(e) = written {
            return Err(
                self.error_with_tail(format!("failed to write {context} to the MCP server: {e}"))
            );
        }
        Ok(())
    }

    /// Send a request and wait for the response with the matching numeric id.
    /// Notifications and server requests are handled while waiting. The
    /// timeout does not kill the child (a later call can still succeed); late
    /// responses are ignored because ids are checked strictly.
    pub(crate) fn request(
        &mut self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, ToolError> {
        let id = self.next_id;
        self.next_id = self.next_id.wrapping_add(1);
        let message = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        self.write_message(&message, method)?;
        let label = time_label(timeout);
        let deadline = Instant::now() + timeout;
        loop {
            let now = Instant::now();
            if now >= deadline {
                return Err(self.error_with_tail(format!(
                    "timed out after {label}s (timeout_secs={label}) waiting for {method} response"
                )));
            }
            let remaining = deadline.saturating_duration_since(now);
            match self.rx.recv_timeout(remaining) {
                Ok(StdoutEvent::Line(line)) => {
                    let value: Value = match serde_json::from_str(&line) {
                        Ok(v) => v,
                        Err(_) => continue, // protocol noise on stdout
                    };
                    let Some(obj) = value.as_object() else {
                        continue;
                    };
                    if let Some(method_value) = obj.get("method").and_then(Value::as_str) {
                        // Server request (has an id) or notification (no id).
                        if let Some(request_id) = obj.get("id") {
                            if request_id.is_null() {
                                continue;
                            }
                            let response = if method_value == "ping" {
                                json!({"jsonrpc": "2.0", "id": request_id, "result": {}})
                            } else {
                                json!({
                                    "jsonrpc": "2.0",
                                    "id": request_id,
                                    "error": {"code": -32601, "message": format!("Method not found: {method_value}")}
                                })
                            };
                            let context = format!("response to server request '{method_value}'");
                            self.write_message(&response, &context)?;
                        }
                        continue;
                    }
                    let response_id = obj.get("id").and_then(Value::as_u64);
                    if response_id != Some(id) {
                        // Late response for an earlier timed-out request, or a
                        // stray message: skip it and keep waiting for `id`.
                        continue;
                    }
                    return self.response_result(&value, method);
                }
                Ok(StdoutEvent::Closed) => {
                    return Err(self.error_with_tail(format!(
                        "MCP server closed stdout (process exited or closed its pipe) while waiting for {method} response"
                    )));
                }
                Ok(StdoutEvent::Error(e)) => {
                    return Err(self.error_with_tail(format!(
                        "stdout reader failed while waiting for {method} response: {e}"
                    )));
                }
                Err(RecvTimeoutError::Timeout) => {
                    return Err(self.error_with_tail(format!(
                        "timed out after {label}s (timeout_secs={label}) waiting for {method} response"
                    )));
                }
                Err(RecvTimeoutError::Disconnected) => {
                    return Err(self.error_with_tail(format!(
                        "stdout reader stopped while waiting for {method} response"
                    )));
                }
            }
        }
    }

    fn response_result(&self, value: &Value, method: &str) -> Result<Value, ToolError> {
        if let Some(error) = value.get("error") {
            if !error.is_null() {
                let code = error
                    .get("code")
                    .and_then(Value::as_i64)
                    .map(|c| c.to_string())
                    .unwrap_or_else(|| "?".to_string());
                let message = error
                    .get("message")
                    .and_then(Value::as_str)
                    .unwrap_or("unknown error");
                let mut detail = format!("{method} returned JSON-RPC error {code}: {message}");
                if let Some(data) = error.get("data") {
                    if !data.is_null() {
                        detail.push_str(&format!(" (data: {})", brief_json(data, 200)));
                    }
                }
                return Err(self.error_with_tail(detail));
            }
        }
        match value.get("result") {
            Some(result) => Ok(result.clone()),
            None => Err(self.error_with_tail(format!(
                "invalid JSON-RPC response for {method}: missing result"
            ))),
        }
    }

    pub(crate) fn call_tool(
        &mut self,
        original_name: &str,
        arguments: &serde_json::Map<String, Value>,
    ) -> Result<ToolOutcome, ToolError> {
        if self.closed {
            return Err(ToolError::Mcp {
                server: self.server_name.clone(),
                message: format!("connection is closed; cannot call '{original_name}'"),
            });
        }
        let params = json!({"name": original_name, "arguments": Value::Object(arguments.clone())});
        let timeout = self.request_timeout;
        let result = self.request("tools/call", params, timeout)?;
        let Some(obj) = result.as_object() else {
            return Ok(ToolOutcome::error(format!(
                "MCP tool '{original_name}' returned an invalid result: expected a JSON object"
            )));
        };
        let is_error = obj.get("isError").and_then(Value::as_bool).unwrap_or(false);
        let mut parts: Vec<String> = Vec::new();
        if let Some(blocks) = obj.get("content").and_then(Value::as_array) {
            for block in blocks {
                let block_type = block.get("type").and_then(Value::as_str).unwrap_or("");
                if block_type == "text" {
                    let text = block
                        .get("text")
                        .and_then(Value::as_str)
                        .or_else(|| block.get("content").and_then(Value::as_str));
                    match text {
                        Some(t) => parts.push(t.to_string()),
                        None => parts.push(brief_json(block, 200)),
                    }
                } else {
                    // Non-text blocks (images, audio, resources, ...) are
                    // JSON-stringified briefly so the model can tell what came
                    // back without embedding megabytes of base64.
                    parts.push(brief_json(block, 200));
                }
            }
        }
        let mut content = parts.join("\n");
        if content.is_empty() {
            if let Some(structured) = obj.get("structuredContent") {
                content = brief_json(structured, 1000);
            }
        }
        if content.is_empty() && is_error {
            content = format!("MCP tool '{original_name}' reported an error with no details");
        }
        Ok(ToolOutcome { content, is_error })
    }

    fn stderr_snapshot(&self) -> String {
        match self.stderr_tail.lock() {
            Ok(g) => g.trim().to_string(),
            Err(poisoned) => poisoned.into_inner().trim().to_string(),
        }
    }

    fn error_with_tail(&self, message: impl Into<String>) -> ToolError {
        let mut tail = self.stderr_snapshot();
        if tail.is_empty() {
            // The stderr reader runs on its own thread; give it a brief moment
            // to observe output written just before the server exited.
            for _ in 0..20 {
                if !tail.is_empty() {
                    break;
                }
                thread::sleep(Duration::from_millis(5));
                tail = self.stderr_snapshot();
            }
        }
        let mut full = message.into();
        if tail.is_empty() {
            full.push_str("; stderr tail: (empty)");
        } else {
            full.push_str("; stderr tail: ");
            full.push_str(&tail);
        }
        ToolError::Mcp {
            server: self.server_name.clone(),
            message: full,
        }
    }

    /// Close stdin, kill the child if still running and reap it. Idempotent.
    /// The stdout/stderr reader threads are detached; they observe EOF once
    /// the process (and any inherited pipe handles) are gone.
    pub(crate) fn close(&mut self) {
        self.stdin.take();
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        self.closed = true;
    }
}

impl Drop for McpClient {
    fn drop(&mut self) {
        self.close();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tool_names_are_sanitized_and_bounded() {
        assert_eq!(tool_name("mock", "echo"), "mcp__mock__echo");
        assert_eq!(
            tool_name("my.server", "config.read"),
            "mcp__my_server__config_read"
        );
        assert_eq!(tool_name("s", "weird name!"), "mcp__s__weird_name_");
        let long =
            "long_tool_name_abcdefghijklmnopqrstuvwxyz_ABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789";
        let full = tool_name("mock", long);
        assert_eq!(full.chars().count(), 64);
        assert!(full
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-'));
        let suffix = &full[full.len() - 8..];
        assert!(suffix.chars().all(|c| c.is_ascii_hexdigit()));
        // Deterministic and different for different originals.
        assert_eq!(full, tool_name("mock", long));
        assert_ne!(full, tool_name("mock", &format!("{long}x")));
        // A name of exactly 64 characters is left untouched.
        let exact = "a".repeat(64 - "mcp__mock__".len());
        assert_eq!(tool_name("mock", &exact), format!("mcp__mock__{exact}"));
    }

    #[test]
    fn brief_json_is_bounded() {
        let huge = json!({"type": "image", "data": "A".repeat(10_000), "mimeType": "image/png"});
        let brief = brief_json(&huge, 80);
        assert!(brief.chars().count() < 120);
        assert!(brief.starts_with("{\"data\":\""), "{brief}");
        assert!(brief.ends_with("…[truncated]"), "{brief}");
        // Small blocks are emitted verbatim, including their type metadata.
        let small = json!({"type": "image", "data": "AAAA", "mimeType": "image/png"});
        let full = brief_json(&small, 200);
        assert!(full.contains("\"type\":\"image\""));
        assert!(full.contains("image/png"));
    }
}
