//! Measured reporting. Provider-reported usage is kept separate from local
//! heuristic estimates; missing measurements stay `None` rather than becoming
//! zero. No monetary savings are invented.

use std::collections::BTreeMap;

use kimi_core::{now_unix, Capsule, Config, Result as CoreResult, Store, UsageRecord};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
pub struct UsageSummary {
    /// Successful assistant responses recorded for this session.
    pub responses: usize,
    /// Responses for which the provider returned any token counts.
    pub responses_with_reported_usage: usize,
    /// Sum over responses that reported prompt tokens (missing values excluded).
    pub prompt_tokens_reported: u64,
    pub responses_missing_prompt_tokens: usize,
    pub completion_tokens_reported: u64,
    pub responses_missing_completion_tokens: usize,
    pub total_tokens_reported: u64,
    pub cached_tokens_reported: u64,
    pub cache_creation_tokens_reported: u64,
    pub uncached_prompt_tokens_reported: u64,
    pub responses_with_cache_hit_field: usize,
    /// Prompt tokens on the exact subset of responses that reported cached tokens.
    pub cache_denominator_prompt_tokens: u64,
    /// cached_tokens / prompt_tokens, restricted to responses reporting both.
    /// `None` until the provider exposes a cache-hit field; absent is not 0%.
    pub cache_hit_rate: Option<f64>,
    pub peak_prompt_tokens_reported: Option<u64>,
    /// Local heuristic for responses where prompt usage was not reported.
    pub estimated_prompt_tokens_for_unreported: u64,
    /// Local heuristic over every recorded request, including reported ones.
    pub peak_local_prompt_estimate: usize,
    pub context_chars_peak: usize,
    pub context_chars_last: usize,
}

pub fn summarize_usage(records: &[UsageRecord]) -> UsageSummary {
    let mut s = UsageSummary {
        responses: records.len(),
        ..Default::default()
    };
    let mut cache_denominator = 0u64;
    for r in records {
        if r.reported {
            s.responses_with_reported_usage += 1;
        }
        if let Some(p) = r.prompt_tokens.filter(|p| *p >= 0) {
            s.prompt_tokens_reported += p as u64;
            s.peak_prompt_tokens_reported =
                Some(s.peak_prompt_tokens_reported.unwrap_or(0).max(p as u64));
        } else {
            s.responses_missing_prompt_tokens += 1;
            s.estimated_prompt_tokens_for_unreported += r.prompt_estimate as u64;
        }
        if let Some(c) = r.completion_tokens.filter(|c| *c >= 0) {
            s.completion_tokens_reported += c as u64;
        } else {
            s.responses_missing_completion_tokens += 1;
        }
        if let Some(t) = r.total_tokens.filter(|t| *t >= 0) {
            s.total_tokens_reported += t as u64;
        }
        s.cached_tokens_reported += r.cached_tokens.unwrap_or(0).max(0) as u64;
        s.cache_creation_tokens_reported += r.cache_creation_tokens.unwrap_or(0).max(0) as u64;
        s.uncached_prompt_tokens_reported += r.uncached_prompt_tokens.unwrap_or(0).max(0) as u64;
        if let Some(cached) = r.cached_tokens.filter(|c| *c >= 0) {
            s.responses_with_cache_hit_field += 1;
            if let Some(prompt) = r.prompt_tokens.filter(|p| *p >= 0) {
                cache_denominator += prompt as u64;
                let _ = cached;
            }
        }
        s.peak_local_prompt_estimate = s.peak_local_prompt_estimate.max(r.prompt_estimate);
        s.context_chars_peak = s.context_chars_peak.max(r.context_chars);
        s.context_chars_last = r.context_chars;
    }
    s.cache_denominator_prompt_tokens = cache_denominator;
    if cache_denominator > 0 && s.responses_with_cache_hit_field > 0 {
        s.cache_hit_rate = Some(s.cached_tokens_reported as f64 / cache_denominator as f64);
    }
    s
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RouteUsageSummary {
    pub route: String,
    pub model: String,
    pub responses: usize,
    pub prompt_tokens_reported: u64,
    pub completion_tokens_reported: u64,
    pub cached_tokens_reported: u64,
    pub cache_hit_rate: Option<f64>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RouteQuotaSnapshot {
    pub route: String,
    pub enabled: bool,
    pub cooldown_until: Option<f64>,
    pub requests_last_minute: u64,
    pub tokens_last_minute: u64,
    pub tokens_last_day: u64,
    pub configured_requests_per_minute: Option<u32>,
    pub configured_tokens_per_minute: Option<u64>,
    pub configured_tokens_per_day: Option<u64>,
    pub configured_max_requests_per_run: Option<u32>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SessionReport {
    pub session_id: String,
    pub title: String,
    pub status: String,
    pub workspace: String,
    pub capsule: Capsule,
    pub capsule_revision: u32,
    pub epoch: i64,
    pub parent_id: Option<String>,
    pub salvaged_to: Option<String>,
    pub quarantined: bool,
    pub created_at: f64,
    pub updated_at: f64,
    pub history_entries: u64,
    /// Includes the initial checkpoint and each context compaction checkpoint.
    pub checkpoints: usize,
    pub compactions: usize,
    pub tool_calls: usize,
    pub tool_successes: usize,
    pub tool_errors: usize,
    pub tool_interrupted: usize,
    pub tool_results_pruned: usize,
    pub usage: UsageSummary,
    pub routes: Vec<RouteUsageSummary>,
    pub local_quota: Vec<RouteQuotaSnapshot>,
    pub measurement_note: String,
    pub generated_at: f64,
}

pub const MEASUREMENT_NOTE: &str = "Token and cache figures are taken only from provider `usage` fields. Absent fields are reported as missing (cache_hit_rate = null), never as zero. Local prompt estimates use a documented character heuristic and are not provider tokens. Cache hit rate uses cached_tokens / prompt_tokens on responses that reported both. No monetary savings or counterfactual full-history token counts are claimed.";

pub fn build_report(store: &Store, config: &Config, session_id: &str) -> CoreResult<SessionReport> {
    let session = store.get_session(session_id)?;
    let history = store.all_history(session_id)?;
    let executions = store.tool_executions(session_id, None)?;
    let usage_records = store.usage_records(session_id)?;
    let usage = summarize_usage(&usage_records);
    let checkpoints = history.iter().filter(|h| h.kind == "checkpoint").count();
    let tool_results_pruned = history
        .iter()
        .filter(|h| {
            h.kind == "tool_result"
                && h.metadata
                    .get("pruned")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false)
        })
        .count();
    let tool_successes = executions
        .iter()
        .filter(|e| e.status == "completed")
        .count();
    let tool_errors = executions.iter().filter(|e| e.status == "error").count();
    let tool_interrupted = executions
        .iter()
        .filter(|e| e.status == "interrupted")
        .count();

    let mut routes_map: BTreeMap<String, Vec<&UsageRecord>> = BTreeMap::new();
    for r in &usage_records {
        routes_map.entry(r.route.clone()).or_default().push(r);
    }
    let mut routes = Vec::new();
    for (route, recs) in routes_map {
        let model = recs.last().map(|r| r.model.clone()).unwrap_or_default();
        let prompt: u64 = recs
            .iter()
            .filter_map(|r| r.prompt_tokens)
            .filter(|v| *v >= 0)
            .map(|v| v as u64)
            .sum();
        let completion: u64 = recs
            .iter()
            .filter_map(|r| r.completion_tokens)
            .filter(|v| *v >= 0)
            .map(|v| v as u64)
            .sum();
        let cached: u64 = recs
            .iter()
            .filter_map(|r| r.cached_tokens)
            .filter(|v| *v >= 0)
            .map(|v| v as u64)
            .sum();
        let cache_prompt: u64 = recs
            .iter()
            .filter(|r| r.cached_tokens.is_some())
            .filter_map(|r| r.prompt_tokens)
            .filter(|v| *v >= 0)
            .map(|v| v as u64)
            .sum();
        routes.push(RouteUsageSummary {
            route,
            model,
            responses: recs.len(),
            prompt_tokens_reported: prompt,
            completion_tokens_reported: completion,
            cached_tokens_reported: cached,
            cache_hit_rate: if cache_prompt > 0 {
                Some(cached as f64 / cache_prompt as f64)
            } else {
                None
            },
        });
    }

    let now = now_unix();
    let cooldowns: BTreeMap<String, f64> = store
        .route_cooldowns()?
        .into_iter()
        .filter(|c| c.cooldown_until > now)
        .map(|c| (c.route, c.cooldown_until))
        .collect();
    let mut local_quota = Vec::new();
    for route in &config.routes {
        let minute = store.quota_usage(&route.name, now - 60.0)?;
        let day = store.quota_usage(&route.name, now - 86_400.0)?;
        local_quota.push(RouteQuotaSnapshot {
            route: route.name.clone(),
            enabled: route.enabled,
            cooldown_until: cooldowns.get(&route.name).copied(),
            requests_last_minute: minute.requests,
            tokens_last_minute: minute.tokens,
            tokens_last_day: day.tokens,
            configured_requests_per_minute: route.quota.requests_per_minute,
            configured_tokens_per_minute: route.quota.tokens_per_minute,
            configured_tokens_per_day: route.quota.tokens_per_day,
            configured_max_requests_per_run: route.quota.max_requests_per_run,
        });
    }

    Ok(SessionReport {
        session_id: session.id.clone(),
        title: session.title.clone(),
        status: session.status.to_string(),
        workspace: session.workspace.clone(),
        capsule: session.capsule.clone(),
        capsule_revision: session.capsule_revision,
        epoch: session.epoch,
        parent_id: session.parent_id.clone(),
        salvaged_to: session.salvaged_to.clone(),
        quarantined: session.quarantined,
        created_at: session.created_at,
        updated_at: session.updated_at,
        history_entries: history.len() as u64,
        checkpoints,
        compactions: checkpoints.saturating_sub(1),
        tool_calls: executions.len(),
        tool_successes,
        tool_errors,
        tool_interrupted,
        tool_results_pruned,
        usage,
        routes,
        local_quota,
        measurement_note: MEASUREMENT_NOTE.to_string(),
        generated_at: now,
    })
}

impl SessionReport {
    /// Human-readable summary that never upgrades missing data into zeros.
    pub fn render_text(&self) -> String {
        let mut out = String::new();
        out.push_str(&format!("Session {} — {}\n", self.session_id, self.title));
        out.push_str(&format!(
            "Status: {} | capsule rev {} | epoch {}\n",
            self.status, self.capsule_revision, self.epoch
        ));
        out.push_str(&format!(
            "Responses: {} ({} with provider usage, {} with cache-hit field)\n",
            self.usage.responses,
            self.usage.responses_with_reported_usage,
            self.usage.responses_with_cache_hit_field
        ));
        out.push_str(&format!(
            "Prompt tokens reported: {} | completion: {} | total: {} | missing prompt usage: {}\n",
            self.usage.prompt_tokens_reported,
            self.usage.completion_tokens_reported,
            self.usage.total_tokens_reported,
            self.usage.responses_missing_prompt_tokens
        ));
        match self.usage.cache_hit_rate {
            Some(rate) => out.push_str(&format!(
                "Cache: {:.2}% hit ({}/{} prompt tokens on reporting responses); cached tokens: {}; cache writes: {}\n",
                rate * 100.0, self.usage.cached_tokens_reported, self.usage.cache_denominator_prompt_tokens, self.usage.cached_tokens_reported, self.usage.cache_creation_tokens_reported
            )),
            None => out.push_str("Cache: hit rate not reported by provider (missing, not 0%)\n"),
        }
        out.push_str(&format!(
            "Local estimate: peak {} tokens for a request (heuristic); context peak {} chars; peak reported prompt {} tokens\n",
            self.usage.peak_local_prompt_estimate,
            self.usage.context_chars_peak,
            self.usage.peak_prompt_tokens_reported.map(|v| v.to_string()).unwrap_or_else(|| "not reported".into())
        ));
        out.push_str(&format!(
            "Tools: {} calls, {} succeeded, {} errors, {} interrupted; pruned live results: {}\n",
            self.tool_calls,
            self.tool_successes,
            self.tool_errors,
            self.tool_interrupted,
            self.tool_results_pruned
        ));
        out.push_str(&format!(
            "Context: {} checkpoints, {} compactions; full history {} records\n",
            self.checkpoints, self.compactions, self.history_entries
        ));
        if self.quarantined {
            out.push_str(&format!(
                "Quarantined: yes; salvaged to {:?}\n",
                self.salvaged_to
            ));
        }
        if let Some(parent) = &self.parent_id {
            out.push_str(&format!("Salvaged from: {parent}\n"));
        }
        out.push_str("\nNote: ");
        out.push_str(&self.measurement_note);
        out.push('\n');
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn rec(p: Option<i64>, c: Option<i64>, cached: Option<i64>, est: usize) -> UsageRecord {
        UsageRecord {
            id: 1,
            session_id: "s".into(),
            route: "r".into(),
            model: "m".into(),
            prompt_tokens: p,
            completion_tokens: c,
            total_tokens: p.zip(c).map(|(a, b)| a + b),
            cached_tokens: cached,
            cache_creation_tokens: None,
            uncached_prompt_tokens: None,
            reported: p.is_some() || c.is_some(),
            raw_usage: None,
            prompt_estimate: est,
            context_chars: 400,
            created_at: 0.0,
        }
    }

    #[test]
    fn missing_cache_is_not_zero_hit_rate() {
        let s = summarize_usage(&[rec(Some(100), Some(10), None, 120)]);
        assert_eq!(s.cache_hit_rate, None);
        assert_eq!(s.responses_with_cache_hit_field, 0);
        assert_eq!(s.prompt_tokens_reported, 100);
        assert_eq!(s.cached_tokens_reported, 0);
    }

    #[test]
    fn cache_rate_uses_only_reporting_subset() {
        let s = summarize_usage(&[
            rec(Some(100), Some(10), Some(80), 120),
            rec(Some(200), Some(10), None, 220),
            rec(Some(100), Some(10), Some(0), 90),
        ]);
        assert_eq!(s.responses_with_cache_hit_field, 2);
        assert_eq!(s.cache_denominator_prompt_tokens, 200);
        assert_eq!(s.cached_tokens_reported, 80);
        assert_eq!(s.cache_hit_rate, Some(0.4));
        assert_eq!(s.responses_missing_prompt_tokens, 0);
    }

    #[test]
    fn missing_usage_is_counted_separately() {
        let s = summarize_usage(&[rec(None, None, None, 321)]);
        assert_eq!(s.responses_with_reported_usage, 0);
        assert_eq!(s.responses_missing_prompt_tokens, 1);
        assert_eq!(s.estimated_prompt_tokens_for_unreported, 321);
        assert_eq!(s.prompt_tokens_reported, 0);
        assert_eq!(s.peak_prompt_tokens_reported, None);
    }
}
