//! Normalisation of raw provider `usage` objects.
//!
//! `None` always means "the provider did not report this value"; it is never
//! turned into zero. A reported zero (for example `cached_tokens: 0`) stays
//! `Some(0)`. No field is derived from another (e.g. we do not compute
//! `uncached = prompt - cached`): only values actually present are mapped.

use kimi_core::Usage;
use serde_json::Value;

fn opt_u64(value: Option<&Value>) -> Option<u64> {
    match value? {
        Value::Number(n) => {
            if let Some(u) = n.as_u64() {
                Some(u)
            } else if let Some(i) = n.as_i64() {
                if i >= 0 {
                    Some(i as u64)
                } else {
                    None
                }
            } else {
                n.as_f64()
                    .filter(|f| f.is_finite() && *f >= 0.0)
                    .map(|f| f.trunc() as u64)
            }
        }
        Value::String(s) => s.trim().parse::<u64>().ok(),
        _ => None,
    }
}

fn at_path<'a>(usage: &'a Value, path: &[&str]) -> Option<&'a Value> {
    let mut current = usage;
    for key in path {
        current = current.get(*key)?;
    }
    if current.is_null() {
        None
    } else {
        Some(current)
    }
}

fn first_u64(usage: &Value, paths: &[&[&str]]) -> Option<u64> {
    for path in paths {
        if let Some(v) = opt_u64(at_path(usage, path)) {
            return Some(v);
        }
    }
    None
}

/// Normalise a raw `usage` JSON value into the provider-neutral `Usage`.
///
/// * `prompt_tokens`, `completion_tokens`, `total_tokens` are mapped as-is.
/// * Cached/cache-hit tokens are taken from the first present field among
///   `cached_tokens`, `prompt_cache_hit_tokens`,
///   `prompt_tokens_details.cached_tokens`,
///   `input_tokens_details.cached_tokens`, `prompt_cache_read_tokens`.
/// * Cache creation/write tokens come from
///   `prompt_tokens_details.cache_write_tokens` (nested prompt cache-write detail),
///   `cache_creation_input_tokens` or `cache_creation_tokens`.
/// * Uncached prompt tokens come from `prompt_cache_miss_tokens`,
///   `prompt_tokens_details.cache_miss_tokens` or
///   `prompt_tokens_details.uncached_tokens`.
pub fn normalize_usage(raw: Option<&Value>) -> Usage {
    let Some(usage) = raw else {
        return Usage::default();
    };
    if !usage.is_object() {
        return Usage::default();
    }
    Usage {
        prompt_tokens: first_u64(usage, &[&["prompt_tokens"]]),
        completion_tokens: first_u64(usage, &[&["completion_tokens"]]),
        total_tokens: first_u64(usage, &[&["total_tokens"]]),
        cached_tokens: first_u64(
            usage,
            &[
                &["cached_tokens"],
                &["prompt_cache_hit_tokens"],
                &["prompt_tokens_details", "cached_tokens"],
                &["input_tokens_details", "cached_tokens"],
                &["prompt_cache_read_tokens"],
            ],
        ),
        cache_creation_tokens: first_u64(
            usage,
            &[
                &["prompt_tokens_details", "cache_write_tokens"],
                &["cache_creation_input_tokens"],
                &["cache_creation_tokens"],
            ],
        ),
        uncached_prompt_tokens: first_u64(
            usage,
            &[
                &["prompt_cache_miss_tokens"],
                &["prompt_tokens_details", "cache_miss_tokens"],
                &["prompt_tokens_details", "uncached_tokens"],
            ],
        ),
    }
}
