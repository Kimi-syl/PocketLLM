//! The compact state capsule: the only long-lived agent state sent every turn.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::model::{collapse_ws, CoreError, Result};

pub const CAPSULE_VERSION: u32 = 1;
const MAX_FIELD_CHARS: usize = 4_000;
const MAX_ITEMS: usize = 48;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Capsule {
    #[serde(default = "default_version")]
    pub version: u32,
    #[serde(default)]
    pub goal: String,
    #[serde(default)]
    pub progress: String,
    #[serde(default)]
    pub current_step: String,
    #[serde(default)]
    pub decisions: Vec<String>,
    #[serde(default)]
    pub constraints: Vec<String>,
    #[serde(default)]
    pub blockers: Vec<String>,
    #[serde(default)]
    pub next_step: String,
}

fn default_version() -> u32 {
    CAPSULE_VERSION
}

impl Default for Capsule {
    fn default() -> Self {
        Self {
            version: CAPSULE_VERSION,
            goal: String::new(),
            progress: String::new(),
            current_step: String::new(),
            decisions: Vec::new(),
            constraints: Vec::new(),
            blockers: Vec::new(),
            next_step: String::new(),
        }
    }
}

impl Capsule {
    pub fn new(goal: impl Into<String>) -> Self {
        Self {
            goal: collapse_ws(&goal.into()),
            progress: "not started".into(),
            current_step: "understand the task and plan the first concrete step".into(),
            constraints: vec![
                "Work only inside the session workspace unless explicitly authorized.".into(),
            ],
            next_step: "Inspect the workspace and record a decision before making changes.".into(),
            ..Default::default()
        }
        .normalized()
    }

    pub fn normalized(mut self) -> Self {
        self.version = CAPSULE_VERSION;
        self.goal = collapse_ws(&self.goal);
        self.progress = collapse_ws(&self.progress);
        self.current_step = collapse_ws(&self.current_step);
        self.next_step = collapse_ws(&self.next_step);
        self.decisions = normalize_list(&self.decisions);
        self.constraints = normalize_list(&self.constraints);
        self.blockers = normalize_list(&self.blockers);
        self
    }

    pub fn normalize(&mut self) {
        *self = self.clone().normalized();
    }

    pub fn validate(&self) -> Result<()> {
        if self.version != CAPSULE_VERSION {
            return Err(CoreError::Invalid(format!(
                "unsupported capsule version {}",
                self.version
            )));
        }
        for (name, value) in [
            ("goal", &self.goal),
            ("progress", &self.progress),
            ("current_step", &self.current_step),
            ("next_step", &self.next_step),
        ] {
            if value.chars().count() > MAX_FIELD_CHARS {
                return Err(CoreError::Invalid(format!(
                    "capsule field '{name}' exceeds {MAX_FIELD_CHARS} characters"
                )));
            }
            if value.contains('\0') {
                return Err(CoreError::Invalid(format!(
                    "capsule field '{name}' contains NUL"
                )));
            }
        }
        for (name, list) in [
            ("decisions", &self.decisions),
            ("constraints", &self.constraints),
            ("blockers", &self.blockers),
        ] {
            if list.len() > MAX_ITEMS {
                return Err(CoreError::Invalid(format!(
                    "capsule list '{name}' exceeds {MAX_ITEMS} entries"
                )));
            }
            for item in list {
                if item.chars().count() > MAX_FIELD_CHARS || item.contains('\0') {
                    return Err(CoreError::Invalid(format!(
                        "capsule list '{name}' contains an invalid entry"
                    )));
                }
            }
        }
        Ok(())
    }

    /// Apply a partial update from the `update_state` tool. Decisions and
    /// constraints are additive and de-duplicated; blockers are replaced (an
    /// empty list clears them); scalar fields change only when provided.
    pub fn apply_patch(&mut self, patch: &CapsulePatch) -> Result<bool> {
        let before = self.clone();
        if let Some(goal) = &patch.goal {
            self.goal = collapse_ws(goal);
        }
        if let Some(progress) = &patch.progress {
            self.progress = collapse_ws(progress);
        }
        if let Some(step) = &patch.current_step {
            self.current_step = collapse_ws(step);
        }
        if let Some(next) = &patch.next_step {
            self.next_step = collapse_ws(next);
        }
        for d in &patch.add_decisions {
            let d = collapse_ws(d);
            if !d.is_empty() && !self.decisions.contains(&d) {
                self.decisions.push(d);
            }
        }
        for c in &patch.add_constraints {
            let c = collapse_ws(c);
            if !c.is_empty() && !self.constraints.contains(&c) {
                self.constraints.push(c);
            }
        }
        if let Some(blockers) = &patch.blockers {
            self.blockers = normalize_list(blockers);
        }
        self.version = CAPSULE_VERSION;
        self.validate()?;
        Ok(*self != before)
    }

    /// Deterministic plain-text rendering. No timestamps, random ids or
    /// insertion-order-dependent map iteration are allowed here.
    pub fn render(&self) -> String {
        let norm = self.clone().normalized();
        let mut lines = vec!["<kimi_state version=\"1\">".to_string()];
        lines.push(format!("goal: {}", nonempty(&norm.goal)));
        lines.push(format!("progress: {}", nonempty(&norm.progress)));
        lines.push(format!("current_step: {}", nonempty(&norm.current_step)));
        lines.push("decisions:".into());
        push_list(&mut lines, &norm.decisions);
        lines.push("constraints:".into());
        push_list(&mut lines, &norm.constraints);
        lines.push("blockers:".into());
        push_list(&mut lines, &norm.blockers);
        lines.push(format!("next_step: {}", nonempty(&norm.next_step)));
        lines.push("</kimi_state>".into());
        lines.join("\n")
    }
}

fn nonempty(s: &str) -> &str {
    if s.is_empty() {
        "(not set)"
    } else {
        s
    }
}

fn push_list(lines: &mut Vec<String>, list: &[String]) {
    if list.is_empty() {
        lines.push("  - (none)".into());
    } else {
        for item in list {
            lines.push(format!("  - {item}"));
        }
    }
}

fn normalize_list(list: &[String]) -> Vec<String> {
    let mut out = Vec::new();
    for raw in list {
        let item = collapse_ws(raw);
        if !item.is_empty() && !out.contains(&item) {
            out.push(item);
        }
    }
    out
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(default, deny_unknown_fields)]
pub struct CapsulePatch {
    pub goal: Option<String>,
    pub progress: Option<String>,
    pub current_step: Option<String>,
    #[serde(default)]
    pub add_decisions: Vec<String>,
    #[serde(default)]
    pub add_constraints: Vec<String>,
    /// Replace the current blocker list. `[]` clears blockers.
    pub blockers: Option<Vec<String>>,
    pub next_step: Option<String>,
}

impl CapsulePatch {
    pub fn from_json(value: &Value) -> Result<Self> {
        let patch: CapsulePatch = serde_json::from_value(value.clone())
            .map_err(|e| CoreError::Invalid(format!("invalid update_state arguments: {e}")))?;
        if patch.goal.is_none()
            && patch.progress.is_none()
            && patch.current_step.is_none()
            && patch.add_decisions.is_empty()
            && patch.add_constraints.is_empty()
            && patch.blockers.is_none()
            && patch.next_step.is_none()
        {
            return Err(CoreError::Invalid(
                "update_state needs at least one field to change".into(),
            ));
        }
        Ok(patch)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn capsule_render_is_deterministic_and_stable() {
        let mut c = Capsule::new("  Build   the harness ");
        c.progress = "3/5".into();
        c.add_decisions_for_test("Use SQLite");
        let a = c.render();
        let b = c.clone().normalized().render();
        assert_eq!(a, b);
        assert!(a.starts_with("<kimi_state version=\"1\">\ngoal: Build the harness\n"));
        assert!(a.contains("decisions:\n  - Use SQLite"));
        assert_eq!(c.render(), c.render());
    }

    #[test]
    fn patch_is_additive_and_deduplicates() {
        let mut c = Capsule::new("task");
        let patch = CapsulePatch {
            add_decisions: vec!["Use SQLite".into(), "Use  SQLite".into()],
            blockers: Some(vec!["missing key".into()]),
            next_step: Some("run tests".into()),
            ..Default::default()
        };
        assert!(c.apply_patch(&patch).unwrap());
        assert_eq!(c.decisions, vec!["Use SQLite"]);
        assert!(!c.apply_patch(&patch).unwrap());
        let clear = CapsulePatch {
            blockers: Some(vec![]),
            ..Default::default()
        };
        assert!(c.apply_patch(&clear).unwrap());
        assert!(c.blockers.is_empty());
    }

    #[test]
    fn rejects_unknown_patch_fields() {
        let v = serde_json::json!({"goal": "x", "evil": true});
        assert!(CapsulePatch::from_json(&v).is_err());
    }

    trait TestExt {
        fn add_decisions_for_test(&mut self, s: &str);
    }
    impl TestExt for Capsule {
        fn add_decisions_for_test(&mut self, s: &str) {
            self.decisions.push(s.into());
        }
    }
}
