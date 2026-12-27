//! Tool registry and built-in tools for Kimi Harness.
//!
//! `ToolRegistry` owns the provider-facing schemas and the execution of the
//! nine built-in tools plus tools discovered from enabled stdio MCP servers.
//! `update_state` is exposed as a schema but intercepted by the runtime; calling
//! it through the registry directly returns an explanatory error.
//!
//! All file tools are confined to the canonicalized workspace. Writes and edits
//! are additionally forbidden inside the harness data directory. Shell access
//! is opt-in via `harness.allow_shell`; MCP servers are spawned lazily at
//! registry construction and reaped by `close()` (and on drop).

mod mcp;
mod paths;
mod tools;

use std::collections::BTreeMap;
use std::path::Path;
use std::time::Duration;

use kimi_core::{Config, Store, ToolSchema};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use thiserror::Error;

use crate::mcp::McpClient;
use crate::paths::PathPolicy;
use crate::tools::Builtin;

/// Result of executing one tool. `is_error` is true for tool-level failures
/// (blocked path, non-zero shell exit, MCP `isError`, timeout, ...). The
/// registry's `execute` never panics and always returns an outcome.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ToolOutcome {
    pub content: String,
    pub is_error: bool,
}

impl ToolOutcome {
    /// Successful outcome (`is_error = false`).
    pub fn success(content: impl Into<String>) -> Self {
        Self {
            content: content.into(),
            is_error: false,
        }
    }

    /// Failed outcome (`is_error = true`).
    pub fn error(content: impl Into<String>) -> Self {
        Self {
            content: content.into(),
            is_error: true,
        }
    }
}

#[derive(Debug, Error)]
pub enum ToolError {
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("JSON error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid arguments: {0}")]
    InvalidArgs(String),
    #[error("path escapes workspace: {0}")]
    PathEscapes(String),
    #[error("store error: {0}")]
    Store(#[from] kimi_core::CoreError),
    #[error("MCP server '{server}': {message}")]
    Mcp { server: String, message: String },
    #[error("{0}")]
    Other(String),
}

#[derive(Clone, Debug)]
pub(crate) enum ToolKind {
    Builtin(Builtin),
    Mcp {
        server_index: usize,
        original_name: String,
    },
    Host,
}

/// Callback invoked for tools registered dynamically by an embedding host
/// (such as PocketLLM on iPadOS providing web search, code execution, and
/// Kernarium Linux / POSIX shell execution).
pub type HostToolExecutor = Box<dyn FnMut(&str, &str) -> ToolOutcome + Send>;

#[derive(Clone, Debug)]
pub(crate) struct ToolDef {
    pub(crate) schema: ToolSchema,
    pub(crate) kind: ToolKind,
    pub(crate) side_effecting: bool,
}

/// Registry of all tools available to one harness run.
///
/// Schemas are sorted deterministically by name (backed by a `BTreeMap`).
/// MCP children are owned by the registry; dropping it kills and reaps them.
pub struct ToolRegistry {
    config: Config,
    paths: PathPolicy,
    store: Store,
    tools: BTreeMap<String, ToolDef>,
    mcp_clients: Vec<McpClient>,
    host_executor: Option<HostToolExecutor>,
    closed: bool,
}

impl ToolRegistry {
    /// Build the built-in tools and connect every enabled stdio MCP server.
    ///
    /// `workspace` and `data_dir` are resolved to canonical absolute paths
    /// (`data_dir` may not exist yet; its nearest existing ancestor is used).
    /// Any MCP server that fails to spawn, handshake or list tools aborts
    /// construction with an informative error containing the server name and
    /// stderr tail; children started earlier in the same call are closed, and
    /// each handshake request is bounded by `config.harness.tool_timeout_secs`.
    pub fn new(
        config: &Config,
        workspace: &Path,
        data_dir: &Path,
        store: Store,
    ) -> Result<Self, ToolError> {
        let paths = PathPolicy::new(workspace, data_dir)?;
        let mut tools: BTreeMap<String, ToolDef> = BTreeMap::new();
        for def in tools::builtin_defs(config) {
            tools.insert(def.schema.function.name.clone(), def);
        }

        let timeout = Duration::from_secs(config.harness.tool_timeout_secs.max(1));
        let mut clients: Vec<McpClient> = Vec::new();
        for (server_name, server_cfg) in config.mcp_servers.iter() {
            if !server_cfg.enabled {
                continue;
            }
            match McpClient::connect(server_name, server_cfg, paths.workspace(), timeout) {
                Ok((client, discovered)) => {
                    let server_index = clients.len();
                    let mut new_defs: Vec<ToolDef> = Vec::new();
                    let mut collision: Option<String> = None;
                    for discovered_tool in discovered {
                        let full_name = mcp::tool_name(server_name, &discovered_tool.name);
                        let already_known = tools.contains_key(&full_name)
                            || new_defs.iter().any(|d| d.schema.function.name == full_name);
                        if already_known {
                            collision = Some(format!(
                                "tool name collision on '{full_name}' (original tool '{}'); rename the server or tool to make provider-facing names unique",
                                discovered_tool.name
                            ));
                            break;
                        }
                        new_defs.push(ToolDef {
                            schema: ToolSchema::new(
                                full_name,
                                discovered_tool.description,
                                discovered_tool.input_schema,
                            ),
                            kind: ToolKind::Mcp {
                                server_index,
                                original_name: discovered_tool.name.clone(),
                            },
                            // Fail-safe: MCP tools are side-effecting unless
                            // the server explicitly declared readOnlyHint=true.
                            side_effecting: !discovered_tool.read_only,
                        });
                    }
                    if let Some(message) = collision {
                        let mut client = client;
                        client.close();
                        for c in clients.iter_mut() {
                            c.close();
                        }
                        return Err(ToolError::Mcp {
                            server: server_name.clone(),
                            message,
                        });
                    }
                    for def in new_defs {
                        tools.insert(def.schema.function.name.clone(), def);
                    }
                    clients.push(client);
                }
                Err(err) => {
                    for c in clients.iter_mut() {
                        c.close();
                    }
                    return Err(err);
                }
            }
        }

        Ok(Self {
            config: config.clone(),
            paths,
            store,
            tools,
            mcp_clients: clients,
            host_executor: None,
            closed: false,
        })
    }

    /// Register or override a tool implemented by the embedding host (e.g.
    /// iOS Swift host tools for `run_shell`, `run_code`, `web_search`, etc.).
    /// `update_state` is reserved by the runtime and ignored if passed here.
    pub fn register_host_tool(&mut self, schema: ToolSchema, side_effecting: bool) {
        let name = schema.function.name.clone();
        if name.is_empty() || name == "update_state" {
            return;
        }
        self.tools.insert(
            name,
            ToolDef {
                schema,
                kind: ToolKind::Host,
                side_effecting,
            },
        );
    }

    /// Remove all previously registered host tools and restore ONLY built-in
    /// tools that were shadowed by a host override (preserving explicit
    /// `unregister_tool` removals).
    pub fn clear_host_tools(&mut self) {
        let mut removed_host: Vec<String> = Vec::new();
        self.tools.retain(|name, def| {
            if matches!(def.kind, ToolKind::Host) {
                removed_host.push(name.clone());
                false
            } else {
                true
            }
        });
        for def in tools::builtin_defs(&self.config) {
            if removed_host.contains(&def.schema.function.name) {
                self.tools
                    .entry(def.schema.function.name.clone())
                    .or_insert(def);
            }
        }
    }

    /// Remove a tool by name (e.g. when the user disables an optional tool).
    /// `update_state` cannot be removed.
    pub fn unregister_tool(&mut self, name: &str) {
        if name != "update_state" {
            self.tools.remove(name);
        }
    }

    /// Install or replace the host tool dispatcher callback.
    pub fn set_host_tool_executor(&mut self, executor: Option<HostToolExecutor>) {
        self.host_executor = executor;
    }

    /// Provider-facing schemas for every tool, sorted deterministically by
    /// function name. Includes `update_state` (intercepted by the runtime).
    pub fn schemas(&self) -> Vec<ToolSchema> {
        self.tools.values().map(|d| d.schema.clone()).collect()
    }

    /// Whether the tool is known to modify state (filesystem, shell, MCP with
    /// no explicit `readOnlyHint=true`, or runtime state). Unknown names return
    /// `false`; the registry is not a security boundary for unknown tools.
    pub fn side_effecting(&self, name: &str) -> bool {
        self.tools
            .get(name)
            .map(|d| d.side_effecting)
            .unwrap_or(false)
    }

    /// True when `name` is a built-in or discovered MCP tool in this registry.
    pub fn is_known(&self, name: &str) -> bool {
        self.tools.contains_key(name)
    }

    /// All tool names in deterministic sorted order.
    pub fn tool_names(&self) -> Vec<String> {
        self.tools.keys().cloned().collect()
    }

    /// Execute one tool. Never panics: unknown tools, malformed arguments,
    /// blocked paths, missing files, MCP failures and timeouts all come back
    /// as `ToolOutcome { is_error: true, .. }` with a clear message.
    ///
    /// `update_state` is intentionally not executed here; the runtime
    /// intercepts it. Calling it directly returns an error saying so.
    pub fn execute(&mut self, name: &str, args_json: &str, session_id: &str) -> ToolOutcome {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            self.execute_inner(name, args_json, session_id)
        }));
        match result {
            Ok(Ok(outcome)) => outcome,
            Ok(Err(err)) => ToolOutcome::error(err.to_string()),
            Err(payload) => {
                let detail = if let Some(s) = payload.downcast_ref::<&str>() {
                    (*s).to_string()
                } else if let Some(s) = payload.downcast_ref::<String>() {
                    s.clone()
                } else {
                    "unknown panic payload".to_string()
                };
                ToolOutcome::error(format!(
                    "internal error: tool '{name}' failed unexpectedly: {detail}"
                ))
            }
        }
    }

    fn execute_inner(
        &mut self,
        name: &str,
        args_json: &str,
        session_id: &str,
    ) -> Result<ToolOutcome, ToolError> {
        if name == "update_state" {
            return Ok(ToolOutcome::error(
                "tool 'update_state' is handled by the runtime, not by ToolRegistry::execute; call it through the engine so the state capsule is updated",
            ));
        }
        let Some(def) = self.tools.get(name).cloned() else {
            return Err(ToolError::Other(format!(
                "unknown tool: '{name}' (use one of the tool schemas provided in this request)"
            )));
        };
        let value: Value = serde_json::from_str(args_json).map_err(|e| {
            ToolError::InvalidArgs(format!(
                "{name}: arguments are not valid JSON: {e}; expected a JSON object matching the tool schema"
            ))
        })?;
        let args = match value {
            Value::Object(map) => map,
            other => {
                return Err(ToolError::InvalidArgs(format!(
                    "{name}: arguments must be a JSON object, got {}",
                    match other {
                        Value::Null => "null",
                        Value::Bool(_) => "boolean",
                        Value::Number(_) => "number",
                        Value::String(_) => "string",
                        Value::Array(_) => "array",
                        Value::Object(_) => "object",
                    }
                )))
            }
        };

        match def.kind {
            ToolKind::Builtin(kind) => tools::execute_builtin(
                &kind,
                &self.config,
                &self.paths,
                &self.store,
                &args,
                session_id,
            ),
            ToolKind::Mcp {
                server_index,
                original_name,
            } => {
                if self.closed {
                    return Err(ToolError::Other(format!(
                        "tool registry is closed; MCP tool '{name}' is unavailable"
                    )));
                }
                let Some(client) = self.mcp_clients.get_mut(server_index) else {
                    return Err(ToolError::Other(format!(
                        "MCP server for tool '{name}' is not connected"
                    )));
                };
                client.call_tool(&original_name, &args)
            }
            ToolKind::Host => {
                let Some(exec) = self.host_executor.as_mut() else {
                    return Err(ToolError::Other(format!(
                        "host tool '{name}' has no registered executor"
                    )));
                };
                let normalized_args = serde_json::to_string(&Value::Object(args))
                    .unwrap_or_else(|_| args_json.to_string());
                Ok(exec(name, &normalized_args))
            }
        }
    }

    /// Kill and reap every MCP child, drop their stdin pipes, and mark the
    /// registry closed for MCP calls. Idempotent; built-in file/history tools
    /// remain callable, MCP tools return an error after close.
    pub fn close(&mut self) {
        for client in self.mcp_clients.iter_mut() {
            client.close();
        }
        self.closed = true;
    }
}

impl Drop for ToolRegistry {
    fn drop(&mut self) {
        self.close();
    }
}
