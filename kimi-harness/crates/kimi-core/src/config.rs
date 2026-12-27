use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::model::{CoreError, Result};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct Config {
    pub harness: HarnessConfig,
    pub verification: VerificationConfig,
    pub routes: Vec<RouteConfig>,
    #[serde(alias = "mcpServers")]
    pub mcp_servers: BTreeMap<String, McpServerConfig>,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            harness: HarnessConfig::default(),
            verification: VerificationConfig::default(),
            routes: Vec::new(),
            mcp_servers: BTreeMap::new(),
        }
    }
}

impl Config {
    pub fn from_toml_str(raw: &str) -> Result<Self> {
        let expanded = expand_env(raw);
        let cfg: Config = toml::from_str(&expanded)
            .map_err(|e| CoreError::Config(format!("invalid kimi.toml: {e}")))?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn load(path: &Path) -> Result<Self> {
        let raw = std::fs::read_to_string(path).map_err(|e| {
            CoreError::Config(format!("cannot read config {}: {e}", path.display()))
        })?;
        Self::from_toml_str(&raw)
    }

    pub fn validate(&self) -> Result<()> {
        if self.harness.max_turns == 0 {
            return Err(CoreError::Config("harness.max_turns must be >= 1".into()));
        }
        if self.harness.max_context_tokens <= self.harness.reserve_output_tokens {
            return Err(CoreError::Config(
                "harness.max_context_tokens must exceed harness.reserve_output_tokens".into(),
            ));
        }
        if self.harness.max_output_tokens == 0 {
            return Err(CoreError::Config(
                "harness.max_output_tokens must be >= 1".into(),
            ));
        }
        let mut names = std::collections::BTreeSet::new();
        for route in &self.routes {
            if route.name.trim().is_empty() {
                return Err(CoreError::Config("route.name must not be empty".into()));
            }
            if !names.insert(route.name.clone()) {
                return Err(CoreError::Config(format!(
                    "duplicate route name: {}",
                    route.name
                )));
            }
            if route.base_url.trim().is_empty() || route.model.trim().is_empty() {
                return Err(CoreError::Config(format!(
                    "route {} needs base_url and model",
                    route.name
                )));
            }
            if route.context_window == 0 || route.max_output_tokens == 0 {
                return Err(CoreError::Config(format!(
                    "route {} needs non-zero context_window and max_output_tokens",
                    route.name
                )));
            }
            route.quota.validate(&route.name)?;
        }
        for (name, server) in &self.mcp_servers {
            if name.trim().is_empty() || server.command.trim().is_empty() {
                return Err(CoreError::Config(
                    "each MCP server needs a name and a non-empty command".into(),
                ));
            }
        }
        Ok(())
    }

    /// Resolve a path from the config file's directory or the project base.
    pub fn resolve_path(&self, config_dir: &Path, value: &str) -> PathBuf {
        let p = PathBuf::from(value);
        if p.is_absolute() {
            p
        } else {
            config_dir.join(p)
        }
    }

    pub fn workspace(&self, config_dir: &Path) -> PathBuf {
        self.resolve_path(config_dir, &self.harness.workspace)
    }

    pub fn data_dir(&self, config_dir: &Path) -> PathBuf {
        self.resolve_path(config_dir, &self.harness.data_dir)
    }

    pub fn selected_routes(&self, only: Option<&str>) -> Vec<RouteConfig> {
        let mut routes: Vec<RouteConfig> = self
            .routes
            .iter()
            .filter(|r| r.enabled && only.map(|name| name == r.name).unwrap_or(true))
            .cloned()
            .collect();
        routes.sort_by(|a, b| a.priority.cmp(&b.priority).then(a.name.cmp(&b.name)));
        routes
    }

    pub fn template() -> &'static str {
        include_str!("../kimi.example.toml")
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct HarnessConfig {
    pub workspace: String,
    pub data_dir: String,
    pub max_turns: u32,
    /// Prompt + reserved output budget for one request. Also capped by the
    /// selected route's `context_window`.
    pub max_context_tokens: usize,
    pub reserve_output_tokens: usize,
    /// Upper bound sent to the endpoint as `max_tokens`.
    pub max_output_tokens: u32,
    pub max_tool_result_chars: usize,
    pub max_history_excerpt_chars: usize,
    pub recent_turns: usize,
    pub max_working_items: usize,
    pub allow_shell: bool,
    pub shell_timeout_secs: u64,
    pub tool_timeout_secs: u64,
    pub stream: bool,
    /// Soft rollover percentage of input budget (default 80, clamped 40..=95).
    /// Lowering this (e.g. 70-75) keeps extra headroom for KV cache on 8 GB iPads.
    pub auto_compact_pct: u8,
    /// Automatically salvage a critically poisoned session on `resume`.
    pub auto_salvage: bool,
    /// Number of identical (tool, args, outcome) completions in a row that
    /// constitutes a no-progress loop.
    pub poison_loop_threshold: u32,
    pub temperature: Option<f32>,
}

impl Default for HarnessConfig {
    fn default() -> Self {
        Self {
            workspace: ".".into(),
            data_dir: ".kimi".into(),
            max_turns: 12,
            max_context_tokens: 24_000,
            reserve_output_tokens: 2_048,
            max_output_tokens: 2_048,
            max_tool_result_chars: 6_000,
            max_history_excerpt_chars: 1_200,
            recent_turns: 4,
            max_working_items: 12,
            allow_shell: false,
            shell_timeout_secs: 60,
            tool_timeout_secs: 60,
            stream: false,
            auto_compact_pct: 80,
            auto_salvage: false,
            poison_loop_threshold: 3,
            temperature: None,
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct VerificationConfig {
    /// Runs with a larger turn allowance or initial context than this are
    /// treated as long runs and must pass the configured verification commands.
    pub long_run_threshold: u32,
    pub commands: Vec<String>,
    /// Optional credential check against GET {base_url}/models (no completion
    /// is requested and therefore no model tokens should be billed).
    pub probe_provider: bool,
    pub command_timeout_secs: u64,
    pub initial_context_threshold: usize,
}

impl Default for VerificationConfig {
    fn default() -> Self {
        Self {
            long_run_threshold: 8,
            commands: Vec::new(),
            probe_provider: false,
            command_timeout_secs: 120,
            initial_context_threshold: 8_000,
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct RouteConfig {
    pub name: String,
    pub base_url: String,
    pub model: String,
    #[serde(default)]
    pub api_key_env: Option<String>,
    #[serde(default)]
    pub api_key: Option<String>,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default = "default_priority")]
    pub priority: u32,
    #[serde(default = "default_context_window")]
    pub context_window: usize,
    #[serde(default = "default_route_max_output")]
    pub max_output_tokens: u32,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    #[serde(default)]
    pub quota: QuotaConfig,
    #[serde(default)]
    pub extra_body: BTreeMap<String, serde_json::Value>,
}

impl RouteConfig {
    pub fn api_key(&self) -> Option<String> {
        if let Some(env) = self.api_key_env.as_ref().filter(|s| !s.is_empty()) {
            if let Ok(value) = std::env::var(env) {
                if !value.is_empty() {
                    return Some(value);
                }
            }
        }
        self.api_key.clone().filter(|s| !s.is_empty())
    }

    pub fn endpoint(&self, suffix: &str) -> String {
        format!(
            "{}/{}",
            self.base_url.trim_end_matches('/'),
            suffix.trim_start_matches('/')
        )
    }

    pub fn resolved_headers(&self) -> Vec<(String, String)> {
        self.headers
            .iter()
            .map(|(k, v)| (k.clone(), expand_env(v)))
            .collect()
    }
}

fn default_true() -> bool {
    true
}
fn default_priority() -> u32 {
    100
}
fn default_context_window() -> usize {
    128_000
}
fn default_route_max_output() -> u32 {
    4_096
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct QuotaConfig {
    /// Local budgets, not provider-reported limits. Sliding 60-second window.
    pub requests_per_minute: Option<u32>,
    pub tokens_per_minute: Option<u64>,
    /// Sliding 24-hour token cap.
    pub tokens_per_day: Option<u64>,
    /// Optional cap per harness run.
    pub max_requests_per_run: Option<u32>,
}

impl QuotaConfig {
    pub fn validate(&self, route: &str) -> Result<()> {
        if self.requests_per_minute == Some(0) {
            return Err(CoreError::Config(format!(
                "route {route}: quota.requests_per_minute must be > 0 when set"
            )));
        }
        if self.tokens_per_minute == Some(0) || self.tokens_per_day == Some(0) {
            return Err(CoreError::Config(format!(
                "route {route}: token quotas must be > 0 when set"
            )));
        }
        Ok(())
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct McpServerConfig {
    pub command: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default = "default_true")]
    pub enabled: bool,
}

/// Expand `${NAME}` from the environment. Unknown variables become empty; an
/// error is avoided so an unset optional token never prevents `kimi init`.
pub fn expand_env(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut rest = raw;
    while let Some(start) = rest.find("${") {
        out.push_str(&rest[..start]);
        let after = &rest[start + 2..];
        if let Some(end) = after.find('}') {
            let name = &after[..end];
            out.push_str(&std::env::var(name).unwrap_or_default());
            rest = &after[end + 1..];
        } else {
            out.push_str("${");
            rest = after;
            break;
        }
    }
    out.push_str(rest);
    out
}
