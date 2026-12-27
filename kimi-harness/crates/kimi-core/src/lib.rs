//! Shared, UI-independent types for Kimi Harness.
//!
//! The core crate deliberately has no networking, terminal or GUI code. It owns
//! the state capsule, deterministic prompt rendering, durable SQLite storage
//! and the provider-neutral chat/tool vocabulary.

pub mod capsule;
pub mod config;
pub mod model;
pub mod prompt;
pub mod store;

pub use capsule::{Capsule, CapsulePatch};
pub use config::{
    Config, HarnessConfig, McpServerConfig, QuotaConfig, RouteConfig, VerificationConfig,
};
pub use model::*;
pub use prompt::{
    build_context_frame, estimate_message_tokens, estimate_tokens, prune_tool_output,
    render_state_delta, system_prompt,
};
pub use store::{
    ContextItem, Event, HistoryEntry, HistoryHit, QuotaUsage, RouteCooldown, Store, ToolExecution,
    UsageRecord,
};
