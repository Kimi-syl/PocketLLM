//! Provider access for Kimi Harness.
//!
//! `Router` speaks the OpenAI-compatible Chat Completions protocol against a
//! priority-ordered list of configured routes. It applies *local* budgets
//! (RPM/TPM/day/per-run request caps from configuration), persists route
//! cooldowns and the quota ledger in `Store`, fails over on transport/HTTP
//! errors without blocking sleeps, and normalises provider usage without ever
//! inventing a number the provider did not report.
//!
//! Event shapes emitted through `complete(.., on_event)`:
//!
//! * `route.selected`  data: `{ model, priority, stream, max_tokens }`
//! * `route.failed`    data: `{ model, outcome, http_status, error_type, error, duration_ms }`
//! * `text.delta`      data: `{ delta, text }`
//! * `reasoning.delta` data: `{ delta, text }`

mod retry;
mod router;
#[cfg(test)]
mod tests;
mod usage;

pub use retry::parse_retry_after;
pub use router::{ProbeOutcome, Router};
pub use usage::normalize_usage;

use kimi_core::{ChatResponse, RouteConfig};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use thiserror::Error;

/// One actually dispatched attempt against one route. Skipped routes never
/// produce an `Attempt`; they are only described in `ProviderError::NoRoutes`
/// (or in the trailing "skipped" part of an `AllFailed` message).
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Attempt {
    pub route: String,
    pub model: String,
    /// `success`, `http_error`, `transport_error`, `protocol_error`,
    /// `provider_error` or `stream_interrupted`.
    pub outcome: String,
    pub http_status: Option<u16>,
    pub error_type: Option<String>,
    /// Sanitised, human-readable failure detail. Never contains credentials.
    pub error: Option<String>,
    pub duration_ms: u64,
}

/// A streaming/UI event emitted while a completion is running.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct ProviderEvent {
    /// `route.selected`, `route.failed`, `text.delta` or `reasoning.delta`.
    pub kind: String,
    pub route: String,
    pub data: Value,
}

/// Result of a successful `Router::complete` call.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Completion {
    pub response: ChatResponse,
    /// The route that actually produced the response.
    pub route: RouteConfig,
    /// Every dispatched attempt in order (the last one succeeded).
    pub attempts: Vec<Attempt>,
    /// Local heuristic input-token estimate (never provider-reported usage).
    pub prompt_estimate: usize,
    /// Local count of Unicode scalar values in the serialised messages+tools
    /// (the same inputs as `prompt_estimate`).
    pub context_chars: usize,
}

#[derive(Debug, Error)]
pub enum ProviderError {
    /// No route could even be attempted. The message names the constraint that
    /// excluded each selected route (cooldown, local budget, context fit, ...).
    #[error("no eligible route: {0}")]
    NoRoutes(String),
    /// At least one route was attempted and every one failed.
    #[error("{message}")]
    AllFailed {
        message: String,
        attempts: Vec<Attempt>,
        http_status: Option<u16>,
        error_type: Option<String>,
    },
    /// The provider rejected the request as exceeding its context length.
    /// Callers may compact/shrink the prompt and retry; other routes are not
    /// tried for this error.
    #[error("{message}")]
    ContextLengthExceeded {
        message: String,
        attempts: Vec<Attempt>,
    },
    /// A stream failed after partial output was already produced. The router
    /// never fails over in that case, to avoid duplicated output.
    #[error("{message}")]
    StreamInterrupted {
        message: String,
        attempts: Vec<Attempt>,
    },
    /// Invalid configuration or an internal store/serialisation failure.
    #[error("provider configuration error: {0}")]
    Config(String),
}

impl ProviderError {
    /// Attempts that were actually dispatched before this error, in order.
    pub fn attempts(&self) -> &[Attempt] {
        match self {
            Self::AllFailed { attempts, .. }
            | Self::ContextLengthExceeded { attempts, .. }
            | Self::StreamInterrupted { attempts, .. } => attempts.as_slice(),
            Self::NoRoutes(_) | Self::Config(_) => &[],
        }
    }

    /// True for a provider-reported context-length rejection.
    pub fn is_context_length(&self) -> bool {
        matches!(self, Self::ContextLengthExceeded { .. })
    }

    /// Last observed HTTP status, when there was one.
    pub fn http_status(&self) -> Option<u16> {
        match self {
            Self::AllFailed { http_status, .. } => *http_status,
            Self::ContextLengthExceeded { attempts, .. }
            | Self::StreamInterrupted { attempts, .. } => {
                attempts.last().and_then(|a| a.http_status)
            }
            Self::NoRoutes(_) | Self::Config(_) => None,
        }
    }

    /// Classification of the last attempt, when there was one.
    pub fn error_type(&self) -> Option<&str> {
        match self {
            Self::AllFailed {
                error_type,
                attempts,
                ..
            } => error_type
                .as_deref()
                .or_else(|| attempts.last().and_then(|a| a.error_type.as_deref())),
            Self::ContextLengthExceeded { attempts, .. }
            | Self::StreamInterrupted { attempts, .. } => {
                attempts.last().and_then(|a| a.error_type.as_deref())
            }
            Self::NoRoutes(_) | Self::Config(_) => None,
        }
    }
}
