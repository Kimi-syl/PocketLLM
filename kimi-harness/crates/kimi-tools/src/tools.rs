//! Built-in tool schemas and implementations.
//!
//! `execute_builtin` is pure with respect to the registry: it receives the
//! parsed argument object, the canonical path policy and the shared store.
//! Argument validation is explicit so error messages tell the model exactly
//! what was wrong. No handler ever echoes a whole file by accident.

use std::collections::HashSet;
use std::fs;
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use kimi_core::{Config, Store, ToolSchema};
use serde_json::{json, Map, Value};
use wait_timeout::ChildExt;

use crate::paths::PathPolicy;
use crate::{ToolDef, ToolError, ToolKind, ToolOutcome};

#[derive(Clone, Copy, Debug)]
pub(crate) enum Builtin {
    UpdateState,
    ReadFile,
    WriteFile,
    EditFile,
    DeleteFile,
    MoveFile,
    MakeDir,
    ListDir,
    SearchFiles,
    GlobFiles,
    RunShell,
    HistorySearch,
    HistoryRead,
}

type Args = Map<String, Value>;

const READ_HARD_CAP: usize = 50_000;
const SEARCH_HARD_CAP: usize = 50_000;
const SEARCH_MAX_FILE_BYTES: u64 = 1_048_576;
const MAX_SHELL_CHARS: usize = 256 * 1024;
const MAX_SHELL_CAPTURE_BYTES: usize = 256 * 1024;
const LIST_DEFAULT_MAX_ENTRIES: usize = 200;
const SEARCH_DEFAULT_MAX_RESULTS: usize = 50;

fn def(
    name: &str,
    description: impl Into<String>,
    parameters: Value,
    kind: Builtin,
    side_effecting: bool,
) -> ToolDef {
    ToolDef {
        schema: ToolSchema::new(name, description, parameters),
        kind: ToolKind::Builtin(kind),
        side_effecting,
    }
}

pub(crate) fn builtin_defs(config: &Config) -> Vec<ToolDef> {
    let harness = &config.harness;
    let read_base = harness
        .max_tool_result_chars
        .saturating_mul(2)
        .min(READ_HARD_CAP)
        .max(1);
    let history_search_default = harness.max_history_excerpt_chars.clamp(200, 4_000);
    let history_read_default = harness.max_history_excerpt_chars.clamp(200, 8_000);

    vec![
        def(
            "update_state",
            "Update the compact state capsule at meaningful milestones: after forming a plan, before a long tool sequence, when the current step changes, when a decision or constraint is learned, when a blocker appears or is resolved, and before finishing. Send only the fields that changed. Keep entries short and concrete. Put durable technical choices in add_decisions; put user/environment limits in add_constraints; blockers replaces the whole list of currently unresolved blockers (use [] to clear it). Do not store secrets or large file contents. This tool is handled by the runtime and is not executed as a normal tool.",
            json!({
                "type": "object",
                "properties": {
                    "goal": {"type": "string", "description": "Updated concise goal statement."},
                    "progress": {"type": "string", "description": "Concise summary of progress so far."},
                    "current_step": {"type": "string", "description": "What is being worked on right now."},
                    "add_decisions": {
                        "type": "array",
                        "items": {"type": "string"},
                        "description": "New durable technical decisions to append to the capsule."
                    },
                    "add_constraints": {
                        "type": "array",
                        "items": {"type": "string"},
                        "description": "New user or environment constraints to append to the capsule."
                    },
                    "blockers": {
                        "type": "array",
                        "items": {"type": "string"},
                        "description": "Complete replacement list of currently unresolved blockers; [] clears resolved blockers."
                    },
                    "next_step": {"type": "string", "description": "The next concrete step a fresh model should take."}
                },
                "additionalProperties": false
            }),
            Builtin::UpdateState,
            false,
        ),
        def(
            "read_file",
            "Read a UTF-8 text file inside the workspace as a line-numbered excerpt. Use start_line/end_line for a specific inclusive line range, and max_chars to reduce the output. The excerpt is bounded (never the whole huge file); when it is truncated the footer reports next_start_line so you can continue. Rejects directories, binary files (NUL bytes), non-UTF-8 files, invalid ranges and paths outside the workspace.",
            json!({
                "type": "object",
                "properties": {
                    "path": {"type": "string", "description": "File path relative to the workspace root, or an absolute path inside the workspace."},
                    "start_line": {"type": "integer", "minimum": 1, "default": 1, "description": "First 1-based line to include (default 1)."},
                    "end_line": {"type": "integer", "minimum": 1, "description": "Last 1-based line to include (inclusive). Omit to read to the end of the file."},
                    "max_chars": {"type": "integer", "minimum": 1, "maximum": READ_HARD_CAP, "default": read_base, "description": "Maximum characters of numbered excerpt to return. Also capped by the harness result limit."}
                },
                "required": ["path"],
                "additionalProperties": false
            }),
            Builtin::ReadFile,
            false,
        ),
        def(
            "write_file",
            "Create or overwrite a UTF-8 text file inside the workspace. Missing parent directories are created. Returns a compact status plus a unified diff against the previous content (a new file is shown as a diff against an empty file); the full content is never echoed as a separate field. If the bytes are unchanged it reports unchanged. Fails for directories, existing binary/non-UTF-8 files, paths outside the workspace and paths inside the harness data directory.",
            json!({
                "type": "object",
                "properties": {
                    "path": {"type": "string", "description": "File path relative to the workspace root, or an absolute path inside the workspace."},
                    "content": {"type": "string", "description": "Complete new UTF-8 text content of the file."}
                },
                "required": ["path", "content"],
                "additionalProperties": false
            }),
            Builtin::WriteFile,
            true,
        ),
        def(
            "edit_file",
            "Edit an existing UTF-8 text file inside the workspace by exact text replacement. old_text must not be empty and must occur exactly once unless replace_all is true; include enough surrounding text to make it unique. Read the file first. Returns only a unified diff of the change (not the whole file). Fails for missing files, ambiguous matches and paths outside the workspace or inside the harness data directory.",
            json!({
                "type": "object",
                "properties": {
                    "path": {"type": "string", "description": "File path relative to the workspace root, or an absolute path inside the workspace."},
                    "old_text": {"type": "string", "description": "Exact existing text to replace; must be non-empty. Include surrounding context to make it unique."},
                    "new_text": {"type": "string", "description": "Replacement text (may be empty to delete old_text)."},
                    "replace_all": {"type": "boolean", "default": false, "description": "Replace every occurrence instead of requiring old_text to be unique (default false)."}
                },
                "required": ["path", "old_text", "new_text"],
                "additionalProperties": false
            }),
            Builtin::EditFile,
            true,
        ),
        def(
            "delete_file",
            "Delete a file or directory inside the workspace. Refuses to delete the workspace root or anything inside the harness data directory. Set recursive=true to delete a non-empty directory.",
            json!({
                "type": "object",
                "properties": {
                    "path": {"type": "string", "description": "File or directory path relative to the workspace root (or absolute inside it)."},
                    "recursive": {"type": "boolean", "default": false, "description": "When true, recursively delete a directory and all its contents (default false)."}
                },
                "required": ["path"],
                "additionalProperties": false
            }),
            Builtin::DeleteFile,
            true,
        ),
        def(
            "move_file",
            "Move or rename a file or directory inside the workspace. Missing parent directories for destination are created automatically. Fails if source does not exist, or if either path escapes the workspace or touches the harness data directory.",
            json!({
                "type": "object",
                "properties": {
                    "source": {"type": "string", "description": "Existing file or directory path inside the workspace."},
                    "destination": {"type": "string", "description": "New path inside the workspace."}
                },
                "required": ["source", "destination"],
                "additionalProperties": false
            }),
            Builtin::MoveFile,
            true,
        ),
        def(
            "make_dir",
            "Create a directory (and any missing parent directories) inside the workspace. Succeeds cleanly if the directory already exists.",
            json!({
                "type": "object",
                "properties": {
                    "path": {"type": "string", "description": "Directory path relative to the workspace root (or absolute inside it)."}
                },
                "required": ["path"],
                "additionalProperties": false
            }),
            Builtin::MakeDir,
            true,
        ),
        def(
            "glob_files",
            "Find files and directories inside the workspace matching a glob pattern such as '**/*.swift', 'src/*.rs', or '*.json'. Skips .git, target, node_modules and the harness data directory. Returns deterministic sorted workspace-relative paths capped at max_results.",
            json!({
                "type": "object",
                "properties": {
                    "pattern": {"type": "string", "description": "Glob pattern supporting '*', '**', and '?' against forward-slash relative paths."},
                    "path": {"type": "string", "default": ".", "description": "Subdirectory relative to workspace root to search inside (default '.')."},
                    "max_results": {"type": "integer", "minimum": 1, "maximum": 500, "default": 200, "description": "Maximum matching paths to return (default 200, capped at 500)."}
                },
                "required": ["pattern"],
                "additionalProperties": false
            }),
            Builtin::GlobFiles,
            false,
        ),
        def(
            "list_dir",
            "List files and directories inside the workspace in deterministic sorted order (directories first, then files, each sorted by name). depth=1 lists direct children only; deeper values show a tree up to depth 3. Skips .git, target, node_modules and the harness data directory. Output is capped at max_entries; a footer reports when it was truncated.",
            json!({
                "type": "object",
                "properties": {
                    "path": {"type": "string", "default": ".", "description": "Directory relative to the workspace root (or absolute inside it). Defaults to the workspace root."},
                    "depth": {"type": "integer", "minimum": 1, "maximum": 3, "default": 1, "description": "How many directory levels to show (1-3, default 1)."},
                    "max_entries": {"type": "integer", "minimum": 1, "maximum": 500, "default": LIST_DEFAULT_MAX_ENTRIES, "description": "Maximum number of entries to show (default 200, capped at 500)."}
                },
                "required": [],
                "additionalProperties": false
            }),
            Builtin::ListDir,
            false,
        ),
        def(
            "search_files",
            "Search UTF-8 text files under a workspace path for a plain substring (not a regex; case-insensitive unless case_sensitive is true). Recursively skips .git, target, node_modules, the harness data directory, binary files and files larger than 1 MiB. Returns at most max_results matching lines as 'relative/path:line: text', bounded by a character budget. A footer reports when output was capped by max_results or the budget; no matches is reported explicitly.",
            json!({
                "type": "object",
                "properties": {
                    "query": {"type": "string", "description": "Plain substring to search for (non-empty)."},
                    "path": {"type": "string", "default": ".", "description": "Directory or file to search, relative to the workspace root. Defaults to the workspace root."},
                    "max_results": {"type": "integer", "minimum": 1, "maximum": 100, "default": SEARCH_DEFAULT_MAX_RESULTS, "description": "Maximum matching lines to return (default 50, capped at 100)."},
                    "case_sensitive": {"type": "boolean", "default": false, "description": "Match case exactly when true (default false)."}
                },
                "required": ["query"],
                "additionalProperties": false
            }),
            Builtin::SearchFiles,
            false,
        ),
        def(
            "run_shell",
            "Run a shell command in the workspace root and return its exit code plus captured stdout/stderr (bounded). On Windows commands run via 'cmd /C'; elsewhere via 'sh -c'. Only available when harness.allow_shell = true; otherwise returns a disabled error. A non-zero exit code or a timeout is reported with is_error=true. The command and its child process tree are killed when the timeout expires.",
            json!({
                "type": "object",
                "properties": {
                    "command": {"type": "string", "description": "Command line to run through cmd /C (Windows) or sh -c (elsewhere)."},
                    "timeout_secs": {"type": "integer", "minimum": 1, "default": harness.shell_timeout_secs, "description": "Requested timeout in seconds; effective timeout is min(requested, harness.shell_timeout_secs)."}
                },
                "required": ["command"],
                "additionalProperties": false
            }),
            Builtin::RunShell,
            true,
        ),
        def(
            "history_search",
            "Search this session's full local history (including older messages omitted from the live context) for matching records. Returns up to limit excerpts, newest first, each formatted as '[history #seq | kind/role/name] excerpt' (missing role/name is shown as '-'). Use history_read with a returned seq to read more of a record. Reports explicitly when there are no matches.",
            json!({
                "type": "object",
                "properties": {
                    "query": {"type": "string", "description": "Plain text to search for in local history."},
                    "limit": {"type": "integer", "minimum": 1, "maximum": 20, "default": 5, "description": "Maximum number of hits (default 5, capped at 20)."},
                    "max_chars": {"type": "integer", "minimum": 200, "maximum": 4000, "default": history_search_default, "description": "Maximum excerpt characters per hit; defaults to harness.max_history_excerpt_chars and is clamped to 200..=4000."}
                },
                "required": ["query"],
                "additionalProperties": false
            }),
            Builtin::HistorySearch,
            false,
        ),
        def(
            "history_read",
            "Read a bounded excerpt of one local history record by its sequence number (for example a #seq returned by history_search). Output starts with a header containing seq, kind/role/name and the total record length, followed by text from offset for at most max_chars Unicode characters. A footer notes remaining characters and the next offset to continue from. Missing records are errors.",
            json!({
                "type": "object",
                "properties": {
                    "seq": {"type": "integer", "minimum": 0, "description": "History sequence number shown as #seq in history_search results."},
                    "offset": {"type": "integer", "minimum": 0, "default": 0, "description": "Unicode character offset to start from (default 0)."},
                    "max_chars": {"type": "integer", "minimum": 200, "maximum": 8000, "default": history_read_default, "description": "Maximum Unicode characters to return; defaults to harness.max_history_excerpt_chars and is clamped to 200..=8000."}
                },
                "required": ["seq"],
                "additionalProperties": false
            }),
            Builtin::HistoryRead,
            false,
        ),
    ]
}

// ----------------------------------------------------------------- arguments

fn kind_name(v: &Value) -> &'static str {
    match v {
        Value::Null => "null",
        Value::Bool(_) => "boolean",
        Value::Number(_) => "number",
        Value::String(_) => "string",
        Value::Array(_) => "array",
        Value::Object(_) => "object",
    }
}

fn check_allowed(tool: &str, args: &Args, allowed: &[&str]) -> Result<(), ToolError> {
    for key in args.keys() {
        if !allowed.contains(&key.as_str()) {
            return Err(ToolError::InvalidArgs(format!(
                "{tool}: unexpected argument `{key}` (allowed: {})",
                allowed.join(", ")
            )));
        }
    }
    Ok(())
}

fn required_str(tool: &str, args: &Args, key: &str) -> Result<String, ToolError> {
    match args.get(key) {
        Some(Value::String(s)) => Ok(s.clone()),
        Some(Value::Null) | None => Err(ToolError::InvalidArgs(format!(
            "{tool}: missing required string argument `{key}`"
        ))),
        Some(other) => Err(ToolError::InvalidArgs(format!(
            "{tool}: argument `{key}` must be a string, got {}",
            kind_name(other)
        ))),
    }
}

fn optional_str(tool: &str, args: &Args, key: &str) -> Result<Option<String>, ToolError> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.clone())),
        Some(other) => Err(ToolError::InvalidArgs(format!(
            "{tool}: argument `{key}` must be a string, got {}",
            kind_name(other)
        ))),
    }
}

fn optional_bool(tool: &str, args: &Args, key: &str) -> Result<Option<bool>, ToolError> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Bool(b)) => Ok(Some(*b)),
        Some(other) => Err(ToolError::InvalidArgs(format!(
            "{tool}: argument `{key}` must be a boolean, got {}",
            kind_name(other)
        ))),
    }
}

/// Optional non-negative integer with a minimum. Upper bounds are clamped by
/// the caller so the tools stay bounded even if a model asks for too much.
fn optional_u64(
    tool: &str,
    args: &Args,
    key: &str,
    minimum: u64,
) -> Result<Option<u64>, ToolError> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(value) => match value.as_u64() {
            Some(n) if n >= minimum => Ok(Some(n)),
            Some(n) => Err(ToolError::InvalidArgs(format!(
                "{tool}: `{key}` must be >= {minimum}, got {n}"
            ))),
            None => Err(ToolError::InvalidArgs(format!(
                "{tool}: `{key}` must be an integer >= {minimum}, got {value}"
            ))),
        },
    }
}

fn as_usize(tool: &str, key: &str, value: u64) -> Result<usize, ToolError> {
    usize::try_from(value)
        .map_err(|_| ToolError::InvalidArgs(format!("{tool}: `{key}` is too large")))
}

fn take_chars(text: &str, max_chars: usize) -> String {
    text.chars().take(max_chars).collect()
}

fn char_count(text: &str) -> usize {
    text.chars().count()
}

// ---------------------------------------------------------------- execution

pub(crate) fn execute_builtin(
    kind: &Builtin,
    config: &Config,
    paths: &PathPolicy,
    store: &Store,
    args: &Args,
    session_id: &str,
) -> Result<ToolOutcome, ToolError> {
    match kind {
        Builtin::UpdateState => Err(ToolError::Other(
            "tool 'update_state' is handled by the runtime, not by ToolRegistry::execute".into(),
        )),
        Builtin::ReadFile => read_file(config, paths, args),
        Builtin::WriteFile => write_file(paths, args),
        Builtin::EditFile => edit_file(paths, args),
        Builtin::DeleteFile => delete_file(paths, args),
        Builtin::MoveFile => move_file(paths, args),
        Builtin::MakeDir => make_dir(paths, args),
        Builtin::ListDir => list_dir(paths, args),
        Builtin::SearchFiles => search_files(config, paths, args),
        Builtin::GlobFiles => glob_files(paths, args),
        Builtin::RunShell => run_shell(config, paths, args),
        Builtin::HistorySearch => history_search(config, store, args, session_id),
        Builtin::HistoryRead => history_read(config, store, args, session_id),
    }
}

// ----------------------------------------------------------------- read_file

fn read_file(config: &Config, paths: &PathPolicy, args: &Args) -> Result<ToolOutcome, ToolError> {
    let tool = "read_file";
    check_allowed(tool, args, &["path", "start_line", "end_line", "max_chars"])?;
    let path_arg = required_str(tool, args, "path")?;
    let start_req = optional_u64(tool, args, "start_line", 1)?.unwrap_or(1);
    let end_req = optional_u64(tool, args, "end_line", 1)?;
    let max_req = optional_u64(tool, args, "max_chars", 1)?;
    let start_line = as_usize(tool, "start_line", start_req)?;
    let end_line = match end_req {
        Some(n) => Some(as_usize(tool, "end_line", n)?),
        None => None,
    };
    let base = config
        .harness
        .max_tool_result_chars
        .saturating_mul(2)
        .min(READ_HARD_CAP)
        .max(1);
    let max_chars = match max_req {
        Some(n) => as_usize(tool, "max_chars", n)?.min(base).max(1),
        None => base,
    };

    let canon = paths.resolve_read(&path_arg)?;
    let display = paths.relative_display(&canon);
    let meta = fs::metadata(&canon)
        .map_err(|e| ToolError::Other(format!("{tool}: cannot read {display}: {e}")))?;
    if meta.is_dir() {
        return Err(ToolError::Other(format!(
            "{tool}: {display} is a directory, not a file"
        )));
    }
    if !meta.is_file() {
        return Err(ToolError::Other(format!(
            "{tool}: {display} is not a regular file"
        )));
    }
    let bytes = fs::read(&canon)
        .map_err(|e| ToolError::Other(format!("{tool}: cannot read {display}: {e}")))?;
    if bytes.contains(&0) {
        return Err(ToolError::Other(format!(
            "{tool}: {display} appears to be a binary file (contains NUL bytes); only UTF-8 text can be read"
        )));
    }
    let content = String::from_utf8(bytes).map_err(|_| {
        ToolError::Other(format!(
            "{tool}: {display} is not valid UTF-8 text; refusing to read it as text"
        ))
    })?;

    if let Some(end) = end_line {
        if end < start_line {
            return Err(ToolError::InvalidArgs(format!(
                "{tool}: invalid range: end_line ({end}) is less than start_line ({start_line})"
            )));
        }
    }
    let total_chars = char_count(&content);
    let lines: Vec<&str> = content.lines().collect();
    let total_lines = lines.len();
    if total_lines == 0 {
        if start_line > 1 {
            return Err(ToolError::Other(format!(
                "{tool}: invalid range: start_line {start_line} is beyond the end of {display} (0 lines)"
            )));
        }
        return Ok(ToolOutcome::success(format!(
            "{display}: empty file (0 lines, 0 chars)"
        )));
    }
    if start_line > total_lines {
        return Err(ToolError::Other(format!(
            "{tool}: invalid range: start_line {start_line} is beyond the end of {display} ({total_lines} lines)"
        )));
    }
    let last_line = match end_line {
        Some(end) => end.min(total_lines),
        None => total_lines,
    };

    let mut body = String::new();
    let mut body_chars = 0usize;
    let mut budget_hit = false;
    let mut partial_line: Option<usize> = None;
    let mut next_start: Option<usize> = None;

    for idx in (start_line - 1)..last_line {
        let line = lines[idx];
        let ln = idx + 1;
        let prefix = format!("{ln}: ");
        let prefix_chars = char_count(&prefix);
        let line_chars = char_count(line);
        let sep = if body.is_empty() { 0 } else { 1 };
        let needed = prefix_chars + line_chars + sep;
        let remaining = max_chars.saturating_sub(body_chars);
        if needed <= remaining {
            if sep == 1 {
                body.push('\n');
                body_chars += 1;
            }
            body.push_str(&prefix);
            body.push_str(line);
            body_chars += prefix_chars + line_chars;
        } else if body.is_empty() {
            // Even the first line of this request is larger than the budget:
            // show as much of it as fits, then continue from the next line.
            let mut room = remaining;
            let take_prefix = prefix_chars.min(room);
            let prefix_part: String = prefix.chars().take(take_prefix).collect();
            body.push_str(&prefix_part);
            room -= take_prefix;
            let line_part = take_chars(line, room);
            let shown_line_chars = char_count(&line_part);
            body.push_str(&line_part);
            budget_hit = true;
            if ln < total_lines {
                next_start = Some(ln + 1);
            }
            if take_prefix < prefix_chars || shown_line_chars < line_chars {
                partial_line = Some(ln);
            }
            break;
        } else {
            budget_hit = true;
            next_start = Some(ln);
            break;
        }
    }
    if !budget_hit && last_line < total_lines {
        next_start = Some(last_line + 1);
    }

    let mut out = format!(
        "{display}: lines {start_line}-{last_line} of {total_lines} ({total_chars} chars total)\n{body}"
    );
    if budget_hit {
        out.push('\n');
        match (partial_line, next_start) {
            (Some(ln), Some(next)) => out.push_str(&format!(
                "[truncated at max_chars={max_chars}: line {ln} was cut mid-line; next_start_line={next}]"
            )),
            (Some(ln), None) => out.push_str(&format!(
                "[truncated at max_chars={max_chars}: final line {ln} was cut mid-line; no further lines remain]"
            )),
            (None, Some(next)) => out.push_str(&format!(
                "[truncated at max_chars={max_chars}; next_start_line={next}]"
            )),
            (None, None) => out.push_str(&format!("[truncated at max_chars={max_chars}]")),
        }
    } else if let Some(next) = next_start {
        out.push_str(&format!("\n[more lines remain; next_start_line={next}]"));
    }
    Ok(ToolOutcome::success(out))
}

// ---------------------------------------------------------------- diff utils

fn unified_diff(display: &str, old: &str, new: &str) -> (String, usize, usize) {
    let diff = similar::TextDiff::from_lines(old, new);
    let added = diff
        .iter_all_changes()
        .filter(|c| c.tag() == similar::ChangeTag::Insert)
        .count();
    let removed = diff
        .iter_all_changes()
        .filter(|c| c.tag() == similar::ChangeTag::Delete)
        .count();
    let mut unified = diff.unified_diff();
    unified.context_radius(3);
    unified.header(&format!("a/{display}"), &format!("b/{display}"));
    (unified.to_string(), added, removed)
}

/// Read an existing file that a text tool is about to rewrite. Binary and
/// non-UTF-8 files are rejected instead of silently corrupted.
fn read_existing_text(canon: &Path, display: &str) -> Result<String, ToolError> {
    let bytes = fs::read(canon)
        .map_err(|e| ToolError::Other(format!("cannot read existing {display}: {e}")))?;
    if bytes.contains(&0) {
        return Err(ToolError::Other(format!(
            "{display} appears to be a binary file (contains NUL bytes); refusing to overwrite it with a text tool"
        )));
    }
    String::from_utf8(bytes).map_err(|_| {
        ToolError::Other(format!(
            "{display} is not valid UTF-8 text; refusing to overwrite it with a text tool"
        ))
    })
}

// ---------------------------------------------------------------- write_file

fn write_file(paths: &PathPolicy, args: &Args) -> Result<ToolOutcome, ToolError> {
    let tool = "write_file";
    check_allowed(tool, args, &["path", "content"])?;
    let path_arg = required_str(tool, args, "path")?;
    let content = required_str(tool, args, "content")?;

    let canon = paths.resolve_write(&path_arg)?;
    let display = paths.relative_display(&canon);
    let existing = match fs::metadata(&canon) {
        Ok(meta) => Some(meta),
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(e) => {
            return Err(ToolError::Other(format!(
                "{tool}: cannot access {display}: {e}"
            )))
        }
    };
    let existed = existing.is_some();
    let previous = if let Some(meta) = &existing {
        if meta.is_dir() {
            return Err(ToolError::Other(format!(
                "{tool}: {display} is a directory; cannot overwrite it with a file"
            )));
        }
        if !meta.is_file() {
            return Err(ToolError::Other(format!(
                "{tool}: {display} is not a regular file"
            )));
        }
        read_existing_text(&canon, &display)?
    } else {
        String::new()
    };

    let old_bytes = previous.len();
    let new_bytes = content.len();
    if existed && previous.as_bytes() == content.as_bytes() {
        return Ok(ToolOutcome::success(format!(
            "unchanged: {display} ({new_bytes} bytes)"
        )));
    }

    if let Some(parent) = canon.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| {
                ToolError::Other(format!(
                    "{tool}: cannot create parent directories for {display}: {e}"
                ))
            })?;
        }
    }
    fs::write(&canon, content.as_bytes())
        .map_err(|e| ToolError::Other(format!("{tool}: cannot write {display}: {e}")))?;

    let (diff, added, removed) = unified_diff(&display, &previous, &content);
    let status = if existed {
        format!("wrote {display} ({old_bytes} -> {new_bytes} bytes, +{added} -{removed} lines)")
    } else {
        format!("created {display} ({new_bytes} bytes, +{added} lines)")
    };
    let out = if diff.trim().is_empty() {
        status
    } else {
        format!("{status}\n{diff}")
    };
    Ok(ToolOutcome::success(out))
}

// ----------------------------------------------------------------- edit_file

fn edit_file(paths: &PathPolicy, args: &Args) -> Result<ToolOutcome, ToolError> {
    let tool = "edit_file";
    check_allowed(tool, args, &["path", "old_text", "new_text", "replace_all"])?;
    let path_arg = required_str(tool, args, "path")?;
    let old_text = required_str(tool, args, "old_text")?;
    let new_text = required_str(tool, args, "new_text")?;
    let replace_all = optional_bool(tool, args, "replace_all")?.unwrap_or(false);
    if old_text.is_empty() {
        return Err(ToolError::InvalidArgs(format!(
            "{tool}: old_text must not be empty"
        )));
    }

    let canon = paths.resolve_write(&path_arg)?;
    let display = paths.relative_display(&canon);
    let meta = fs::metadata(&canon).map_err(|e| {
        if e.kind() == io::ErrorKind::NotFound {
            ToolError::Other(format!("{tool}: file not found: {display}"))
        } else {
            ToolError::Other(format!("{tool}: cannot access {display}: {e}"))
        }
    })?;
    if meta.is_dir() {
        return Err(ToolError::Other(format!(
            "{tool}: {display} is a directory, not a file"
        )));
    }
    if !meta.is_file() {
        return Err(ToolError::Other(format!(
            "{tool}: {display} is not a regular file"
        )));
    }
    let content = read_existing_text(&canon, &display)?;
    let count = content.matches(old_text.as_str()).count();
    if count == 0 {
        return Err(ToolError::Other(format!(
            "{tool}: old_text was not found in {display}; read the file again with read_file and copy the exact text (including whitespace)"
        )));
    }
    if count > 1 && !replace_all {
        return Err(ToolError::Other(format!(
            "{tool}: old_text is ambiguous: it occurs {count} times in {display}; include more surrounding text to make it unique, or pass replace_all=true to replace every occurrence"
        )));
    }
    let replaced = if replace_all { count } else { 1 };
    let new_content = if replace_all {
        content.replace(old_text.as_str(), new_text.as_str())
    } else {
        content.replacen(old_text.as_str(), new_text.as_str(), 1)
    };
    if new_content == content {
        return Ok(ToolOutcome::success(format!(
            "unchanged: {display} ({replaced} occurrence(s) matched; replacement produced identical content)"
        )));
    }
    fs::write(&canon, new_content.as_bytes())
        .map_err(|e| ToolError::Other(format!("{tool}: cannot write {display}: {e}")))?;
    let (diff, added, removed) = unified_diff(&display, &content, &new_content);
    let status = format!(
        "edited {display} ({replaced} occurrence(s) replaced; {} -> {} bytes, +{added} -{removed} lines)",
        content.len(),
        new_content.len()
    );
    let out = if diff.trim().is_empty() {
        status
    } else {
        format!("{status}\n{diff}")
    };
    Ok(ToolOutcome::success(out))
}

// ------------------------------------------------ delete_file / move_file / make_dir / glob_files

fn delete_file(paths: &PathPolicy, args: &Args) -> Result<ToolOutcome, ToolError> {
    let tool = "delete_file";
    check_allowed(tool, args, &["path", "recursive"])?;
    let path_arg = required_str(tool, args, "path")?;
    let recursive = optional_bool(tool, args, "recursive")?.unwrap_or(false);

    let canon = paths.resolve_write(&path_arg)?;
    if canon == paths.workspace() {
        return Err(ToolError::Other(format!(
            "{tool}: refusing to delete the workspace root"
        )));
    }
    let display = paths.relative_display(&canon);
    let meta = fs::symlink_metadata(&canon).map_err(|e| {
        if e.kind() == io::ErrorKind::NotFound {
            ToolError::Other(format!("{tool}: path not found: {display}"))
        } else {
            ToolError::Other(format!("{tool}: cannot access {display}: {e}"))
        }
    })?;
    if meta.is_dir() {
        if recursive {
            fs::remove_dir_all(&canon)
                .map_err(|e| ToolError::Other(format!("{tool}: cannot remove {display}: {e}")))?;
            Ok(ToolOutcome::success(format!("deleted directory {display} (recursive)")))
        } else {
            fs::remove_dir(&canon).map_err(|e| {
                ToolError::Other(format!(
                    "{tool}: cannot remove directory {display} ({e}); pass recursive=true for non-empty directories"
                ))
            })?;
            Ok(ToolOutcome::success(format!("deleted empty directory {display}")))
        }
    } else {
        fs::remove_file(&canon)
            .map_err(|e| ToolError::Other(format!("{tool}: cannot remove {display}: {e}")))?;
        Ok(ToolOutcome::success(format!("deleted file {display}")))
    }
}

fn move_file(paths: &PathPolicy, args: &Args) -> Result<ToolOutcome, ToolError> {
    let tool = "move_file";
    check_allowed(tool, args, &["source", "destination"])?;
    let src_arg = required_str(tool, args, "source")?;
    let dst_arg = required_str(tool, args, "destination")?;

    let src = paths.resolve_write(&src_arg)?;
    let dst = paths.resolve_write(&dst_arg)?;
    if src == paths.workspace() || dst == paths.workspace() {
        return Err(ToolError::Other(format!(
            "{tool}: refusing to move the workspace root"
        )));
    }
    let src_display = paths.relative_display(&src);
    let dst_display = paths.relative_display(&dst);
    if !src.exists() {
        return Err(ToolError::Other(format!(
            "{tool}: source not found: {src_display}"
        )));
    }
    if src == dst {
        return Ok(ToolOutcome::success(format!("unchanged: {src_display}")));
    }
    if dst.starts_with(&src) {
        return Err(ToolError::Other(format!(
            "{tool}: cannot move {src_display} into itself ({dst_display})"
        )));
    }
    if let Some(parent) = dst.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| {
                ToolError::Other(format!(
                    "{tool}: cannot create parent directories for {dst_display}: {e}"
                ))
            })?;
        }
    }
    if let Err(rename_err) = fs::rename(&src, &dst) {
        // Cross-device fallback (EXDEV): copy then remove when moving across mount points.
        let is_cross_device = rename_err.raw_os_error() == Some(18) // POSIX EXDEV
            || rename_err.raw_os_error() == Some(17); // Windows ERROR_NOT_SAME_DEVICE
        if is_cross_device {
            copy_recursive(&src, &dst).map_err(|e| {
                ToolError::Other(format!(
                    "{tool}: cross-device copy {src_display} -> {dst_display} failed: {e}"
                ))
            })?;
            let rm_res = if src.is_dir() {
                fs::remove_dir_all(&src)
            } else {
                fs::remove_file(&src)
            };
            rm_res.map_err(|e| {
                ToolError::Other(format!(
                    "{tool}: copied to {dst_display} but failed to remove source {src_display}: {e}"
                ))
            })?;
        } else {
            return Err(ToolError::Other(format!(
                "{tool}: cannot move {src_display} -> {dst_display}: {rename_err}"
            )));
        }
    }
    Ok(ToolOutcome::success(format!(
        "moved {src_display} -> {dst_display}"
    )))
}

fn copy_recursive(src: &Path, dst: &Path) -> io::Result<()> {
    let meta = fs::metadata(src)?;
    if meta.is_dir() {
        fs::create_dir_all(dst)?;
        for entry in fs::read_dir(src)? {
            let entry = entry?;
            copy_recursive(&entry.path(), &dst.join(entry.file_name()))?;
        }
        Ok(())
    } else {
        fs::copy(src, dst)?;
        Ok(())
    }
}

fn make_dir(paths: &PathPolicy, args: &Args) -> Result<ToolOutcome, ToolError> {
    let tool = "make_dir";
    check_allowed(tool, args, &["path"])?;
    let path_arg = required_str(tool, args, "path")?;
    let canon = paths.resolve_write(&path_arg)?;
    let display = paths.relative_display(&canon);
    if let Ok(meta) = fs::metadata(&canon) {
        if meta.is_dir() {
            return Ok(ToolOutcome::success(format!("directory exists: {display}")));
        }
        return Err(ToolError::Other(format!(
            "{tool}: {display} already exists and is not a directory"
        )));
    }
    fs::create_dir_all(&canon)
        .map_err(|e| ToolError::Other(format!("{tool}: cannot create {display}: {e}")))?;
    Ok(ToolOutcome::success(format!("created directory {display}")))
}

fn glob_match(pattern: &str, text: &str) -> bool {
    let pat_segs: Vec<&str> = pattern.split('/').filter(|s| !s.is_empty()).collect();
    let txt_segs: Vec<&str> = text.split('/').filter(|s| !s.is_empty()).collect();
    glob_match_segs(&pat_segs, &txt_segs)
}

fn glob_match_segs(pat: &[&str], txt: &[&str]) -> bool {
    if pat.is_empty() {
        return txt.is_empty();
    }
    if pat[0] == "**" {
        if glob_match_segs(&pat[1..], txt) {
            return true;
        }
        if !txt.is_empty() {
            return glob_match_segs(pat, &txt[1..]);
        }
        return false;
    }
    if txt.is_empty() {
        return false;
    }
    if wildcard_match(pat[0], txt[0]) {
        glob_match_segs(&pat[1..], &txt[1..])
    } else {
        false
    }
}

fn wildcard_match(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = text.chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    let (mut star_pi, mut star_ti) = (None, 0usize);
    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star_pi = Some(pi);
            star_ti = ti;
            pi += 1;
        } else if let Some(sp) = star_pi {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

fn glob_files(paths: &PathPolicy, args: &Args) -> Result<ToolOutcome, ToolError> {
    let tool = "glob_files";
    check_allowed(tool, args, &["pattern", "path", "max_results"])?;
    let raw_pattern = required_str(tool, args, "pattern")?;
    let pattern = raw_pattern.trim().replace('\\', "/");
    if pattern.is_empty() {
        return Err(ToolError::InvalidArgs(format!(
            "{tool}: `pattern` must not be empty"
        )));
    }
    let path_arg = optional_str(tool, args, "path")?.unwrap_or_else(|| ".".to_string());
    let max_results = match optional_u64(tool, args, "max_results", 1)? {
        Some(n) => as_usize(tool, "max_results", n.min(500))?,
        None => 200,
    };

    let root = paths.resolve_read(&path_arg)?;
    let display = paths.relative_display(&root);
    let root_meta = fs::metadata(&root)
        .map_err(|e| ToolError::Other(format!("{tool}: cannot access {display}: {e}")))?;
    if !root_meta.is_dir() {
        return Err(ToolError::Other(format!(
            "{tool}: {display} is not a directory"
        )));
    }
    if paths.in_data_dir(&root) {
        return Err(ToolError::Other(format!(
            "{tool}: {display} is inside the harness data directory"
        )));
    }

    const GLOB_MAX_COLLECT: usize = 5_000;
    let collect_cap = max_results.saturating_mul(10).clamp(max_results, GLOB_MAX_COLLECT);
    let match_basename = !pattern.contains('/');
    let mut visited = HashSet::new();
    let mut matches: Vec<String> = Vec::new();
    let mut truncated = false;
    visited.insert(root.clone());

    fn walk_glob(
        dir: &Path,
        root: &Path,
        paths: &PathPolicy,
        pattern: &str,
        match_basename: bool,
        collect_cap: usize,
        visited: &mut HashSet<PathBuf>,
        matches: &mut Vec<String>,
        truncated: &mut bool,
    ) {
        if *truncated {
            return;
        }
        let Ok(children) = read_sorted_children(dir, paths) else {
            return;
        };
        for child in children {
            if *truncated {
                return;
            }
            let rel_to_root = child
                .canon
                .strip_prefix(root)
                .ok()
                .map(|p| {
                    p.components()
                        .filter_map(|c| match c {
                            std::path::Component::Normal(s) => {
                                Some(s.to_string_lossy().into_owned())
                            }
                            _ => None,
                        })
                        .collect::<Vec<_>>()
                        .join("/")
                })
                .unwrap_or_else(|| child.name.clone());
            let hit = if match_basename {
                wildcard_match(pattern, &child.name)
            } else {
                glob_match(pattern, &rel_to_root)
            };
            if hit {
                if matches.len() >= collect_cap {
                    *truncated = true;
                    return;
                }
                let mut shown = paths.relative_display(&child.canon);
                if child.is_dir {
                    shown.push('/');
                }
                matches.push(shown);
            }
            if child.is_dir && visited.insert(child.canon.clone()) {
                walk_glob(
                    &child.canon,
                    root,
                    paths,
                    pattern,
                    match_basename,
                    collect_cap,
                    visited,
                    matches,
                    truncated,
                );
            }
        }
    }

    walk_glob(
        &root,
        &root,
        paths,
        &pattern,
        match_basename,
        collect_cap,
        &mut visited,
        &mut matches,
        &mut truncated,
    );

    matches.sort();
    if matches.len() > max_results {
        matches.truncate(max_results);
        truncated = true;
    }

    if matches.is_empty() {
        return Ok(ToolOutcome::success(format!(
            "No files matched pattern \"{pattern}\" under {display}."
        )));
    }
    let mut out = matches.join("\n");
    if truncated {
        out.push_str(&format!(
            "\n[truncated at max_results={max_results}; refine the pattern or path]"
        ));
    }
    Ok(ToolOutcome::success(out))
}

// ------------------------------------------------------------------ list_dir

struct ListEntry {
    name: String,
    canon: PathBuf,
    is_dir: bool,
}

fn read_sorted_children(dir: &Path, paths: &PathPolicy) -> io::Result<Vec<ListEntry>> {
    let mut entries: Vec<ListEntry> = Vec::new();
    for entry in fs::read_dir(dir)? {
        let entry = match entry {
            Ok(e) => e,
            Err(_) => continue,
        };
        let name = entry.file_name().to_string_lossy().into_owned();
        if matches!(name.as_str(), ".git" | "target" | "node_modules") {
            continue;
        }
        // Follow symlinks only after checking the canonical target: symlinks
        // that escape the workspace (or point at the data directory) are
        // silently skipped, including broken links.
        let canon = match fs::canonicalize(entry.path()) {
            Ok(c) => c,
            Err(_) => continue,
        };
        if !canon.starts_with(paths.workspace()) || paths.in_data_dir(&canon) {
            continue;
        }
        let meta = match fs::metadata(&canon) {
            Ok(m) => m,
            Err(_) => continue,
        };
        let is_dir = meta.is_dir();
        if !is_dir && !meta.is_file() {
            continue;
        }
        entries.push(ListEntry {
            name,
            canon,
            is_dir,
        });
    }
    entries.sort_by(|a, b| {
        (!a.is_dir)
            .cmp(&!b.is_dir)
            .then_with(|| a.name.cmp(&b.name))
    });
    Ok(entries)
}

fn list_dir(paths: &PathPolicy, args: &Args) -> Result<ToolOutcome, ToolError> {
    let tool = "list_dir";
    check_allowed(tool, args, &["path", "depth", "max_entries"])?;
    let path_arg = optional_str(tool, args, "path")?.unwrap_or_else(|| ".".to_string());
    let depth = match optional_u64(tool, args, "depth", 1)? {
        Some(n) => as_usize(tool, "depth", n.min(3))?,
        None => 1,
    };
    let max_entries = match optional_u64(tool, args, "max_entries", 1)? {
        Some(n) => as_usize(tool, "max_entries", n.min(500))?,
        None => LIST_DEFAULT_MAX_ENTRIES,
    };

    let root = paths.resolve_read(&path_arg)?;
    let display = paths.relative_display(&root);
    let root_meta = fs::metadata(&root)
        .map_err(|e| ToolError::Other(format!("{tool}: cannot access {display}: {e}")))?;
    if !root_meta.is_dir() {
        return Err(ToolError::Other(format!(
            "{tool}: {display} is not a directory"
        )));
    }
    if paths.in_data_dir(&root) {
        return Err(ToolError::Other(format!(
            "{tool}: {display} is inside the harness data directory, which is excluded from listings"
        )));
    }
    let root_children = read_sorted_children(&root, paths)
        .map_err(|e| ToolError::Other(format!("{tool}: cannot list {display}: {e}")))?;

    let mut lines: Vec<String> = Vec::new();
    let mut shown = 0usize;
    let mut truncated = false;
    walk_list(
        root_children,
        depth,
        1,
        paths,
        max_entries,
        &mut shown,
        &mut lines,
        &mut truncated,
    );

    let mut out = format!("entries in {display} (depth {depth}, max {max_entries}):");
    if lines.is_empty() {
        out.push_str("\n(none)");
    } else {
        for line in &lines {
            out.push('\n');
            out.push_str(line);
        }
    }
    if truncated {
        out.push_str(&format!(
            "\n[truncated at max_entries={max_entries}; more entries exist — narrow the path or reduce depth]"
        ));
    }
    Ok(ToolOutcome::success(out))
}

#[allow(clippy::too_many_arguments)]
fn walk_list(
    children: Vec<ListEntry>,
    depth_left: usize,
    indent: usize,
    paths: &PathPolicy,
    max_entries: usize,
    shown: &mut usize,
    lines: &mut Vec<String>,
    truncated: &mut bool,
) -> bool {
    for child in children {
        if *shown >= max_entries {
            *truncated = true;
            return false;
        }
        let mut line = String::new();
        for _ in 0..indent {
            line.push_str("  ");
        }
        line.push_str(&child.name);
        if child.is_dir {
            line.push('/');
        }
        lines.push(line);
        *shown += 1;
        if child.is_dir && depth_left > 1 {
            if let Ok(grandchildren) = read_sorted_children(&child.canon, paths) {
                if !walk_list(
                    grandchildren,
                    depth_left - 1,
                    indent + 1,
                    paths,
                    max_entries,
                    shown,
                    lines,
                    truncated,
                ) {
                    return false;
                }
            }
        }
    }
    true
}

// --------------------------------------------------------------- search_files

struct SearchState<'a> {
    paths: &'a PathPolicy,
    needle: String,
    case_sensitive: bool,
    max_results: usize,
    budget: usize,
    used_chars: usize,
    hits: Vec<String>,
    capped_max: bool,
    capped_budget: bool,
    visited_dirs: HashSet<PathBuf>,
}

impl SearchState<'_> {
    fn stopped(&self) -> bool {
        self.capped_max || self.capped_budget
    }

    fn visit_dir(&mut self, dir: &Path) {
        if self.stopped() {
            return;
        }
        let read = match fs::read_dir(dir) {
            Ok(r) => r,
            Err(_) => return,
        };
        let mut entries: Vec<fs::DirEntry> = read.filter_map(|e| e.ok()).collect();
        entries.sort_by_key(|e| e.file_name());
        for entry in entries {
            if self.stopped() {
                return;
            }
            let name = entry.file_name().to_string_lossy().into_owned();
            if matches!(name.as_str(), ".git" | "target" | "node_modules") {
                continue;
            }
            let canon = match fs::canonicalize(entry.path()) {
                Ok(c) => c,
                Err(_) => continue,
            };
            if !canon.starts_with(self.paths.workspace()) || self.paths.in_data_dir(&canon) {
                continue;
            }
            let meta = match fs::metadata(&canon) {
                Ok(m) => m,
                Err(_) => continue,
            };
            if meta.is_dir() {
                if self.visited_dirs.insert(canon.clone()) {
                    self.visit_dir(&canon);
                }
            } else if meta.is_file() {
                self.search_file(&canon);
            }
        }
    }

    fn search_file(&mut self, path: &Path) {
        if self.stopped() {
            return;
        }
        let meta = match fs::metadata(path) {
            Ok(m) => m,
            Err(_) => return,
        };
        if meta.len() > SEARCH_MAX_FILE_BYTES {
            return;
        }
        let bytes = match fs::read(path) {
            Ok(b) => b,
            Err(_) => return,
        };
        if bytes.contains(&0) {
            return;
        }
        let text = match String::from_utf8(bytes) {
            Ok(s) => s,
            Err(_) => return,
        };
        let display = self.paths.relative_display(path);
        for (idx, line) in text.lines().enumerate() {
            if self.stopped() {
                return;
            }
            let matched = if self.case_sensitive {
                line.contains(&self.needle)
            } else {
                line.to_lowercase().contains(&self.needle)
            };
            if !matched {
                continue;
            }
            if self.hits.len() >= self.max_results {
                self.capped_max = true;
                return;
            }
            let rendered = format!("{display}:{}: {line}", idx + 1);
            let sep = if self.hits.is_empty() { 0 } else { 1 };
            let remaining = self.budget.saturating_sub(self.used_chars);
            let rendered_chars = char_count(&rendered);
            if rendered_chars + sep <= remaining {
                self.hits.push(rendered);
                self.used_chars += rendered_chars + sep;
            } else if self.hits.is_empty() {
                let partial = take_chars(&rendered, remaining.saturating_sub(sep));
                self.used_chars += char_count(&partial) + sep;
                if !partial.is_empty() {
                    self.hits.push(partial);
                }
                self.capped_budget = true;
                return;
            } else {
                self.capped_budget = true;
                return;
            }
        }
    }
}

fn search_files(
    config: &Config,
    paths: &PathPolicy,
    args: &Args,
) -> Result<ToolOutcome, ToolError> {
    let tool = "search_files";
    check_allowed(
        tool,
        args,
        &["query", "path", "max_results", "case_sensitive"],
    )?;
    let query = required_str(tool, args, "query")?;
    if query.is_empty() {
        return Err(ToolError::InvalidArgs(format!(
            "{tool}: `query` must not be empty"
        )));
    }
    let path_arg = optional_str(tool, args, "path")?.unwrap_or_else(|| ".".to_string());
    let max_results = match optional_u64(tool, args, "max_results", 1)? {
        Some(n) => as_usize(tool, "max_results", n.min(100))?,
        None => SEARCH_DEFAULT_MAX_RESULTS,
    };
    let case_sensitive = optional_bool(tool, args, "case_sensitive")?.unwrap_or(false);
    let root = paths.resolve_read(&path_arg)?;
    let display = paths.relative_display(&root);
    let root_meta = fs::metadata(&root)
        .map_err(|e| ToolError::Other(format!("{tool}: cannot access {display}: {e}")))?;
    if paths.in_data_dir(&root) {
        return Err(ToolError::Other(format!(
            "{tool}: {display} is inside the harness data directory, which is excluded from search"
        )));
    }
    let budget = config
        .harness
        .max_tool_result_chars
        .saturating_mul(2)
        .min(SEARCH_HARD_CAP)
        .max(1);
    let needle = if case_sensitive {
        query.clone()
    } else {
        query.to_lowercase()
    };
    let mut state = SearchState {
        paths,
        needle,
        case_sensitive,
        max_results,
        budget,
        used_chars: 0,
        hits: Vec::new(),
        capped_max: false,
        capped_budget: false,
        visited_dirs: HashSet::new(),
    };
    if root_meta.is_dir() {
        state.visited_dirs.insert(root.clone());
        state.visit_dir(&root);
    } else if root_meta.is_file() {
        state.search_file(&root);
    } else {
        return Err(ToolError::Other(format!(
            "{tool}: {display} is neither a regular file nor a directory"
        )));
    }

    if state.hits.is_empty() {
        return Ok(ToolOutcome::success(format!(
            "No matches found for \"{query}\" under {display}."
        )));
    }
    let mut out = state.hits.join("\n");
    if state.capped_max {
        out.push_str(&format!(
            "\n[truncated: reached max_results={max_results}; more matches may exist — refine the query or path]"
        ));
    }
    if state.capped_budget {
        out.push_str(&format!(
            "\n[truncated: output character budget ({budget}) reached; refine the query or path]"
        ));
    }
    Ok(ToolOutcome::success(out))
}

// ------------------------------------------------------------------ run_shell

#[derive(Default)]
struct ShellCapture {
    bytes: Vec<u8>,
    truncated: bool,
}

fn capture_reader<R: Read + Send + 'static>(
    mut reader: R,
    shared: Arc<Mutex<ShellCapture>>,
    done: Arc<AtomicBool>,
) {
    let mut buf = [0u8; 8192];
    loop {
        match reader.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                if let Ok(mut cap) = shared.lock() {
                    let room = MAX_SHELL_CAPTURE_BYTES.saturating_sub(cap.bytes.len());
                    if room > 0 {
                        let take = room.min(n);
                        cap.bytes.extend_from_slice(&buf[..take]);
                        if take < n {
                            cap.truncated = true;
                        }
                    } else {
                        cap.truncated = true;
                    }
                }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
    done.store(true, Ordering::SeqCst);
}

fn wait_for_readers(done: &[Arc<AtomicBool>], grace: Duration) {
    let deadline = Instant::now() + grace;
    loop {
        if done.iter().all(|d| d.load(Ordering::SeqCst)) {
            return;
        }
        if Instant::now() >= deadline {
            return;
        }
        thread::sleep(Duration::from_millis(5));
    }
}

fn snapshot_capture(shared: &Arc<Mutex<ShellCapture>>) -> (String, bool) {
    match shared.lock() {
        Ok(cap) => (
            String::from_utf8_lossy(&cap.bytes).into_owned(),
            cap.truncated,
        ),
        Err(poisoned) => {
            let cap = poisoned.into_inner();
            (
                String::from_utf8_lossy(&cap.bytes).into_owned(),
                cap.truncated,
            )
        }
    }
}

fn kill_process_tree(child: &mut Child, pid: u32) {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        // `cmd /C` starts the real command as a child; kill the whole tree so
        // grandchildren cannot keep the output pipes open.
        let _ = Command::new("taskkill")
            .arg("/PID")
            .arg(pid.to_string())
            .arg("/T")
            .arg("/F")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(0x0800_0000)
            .status();
    }
    #[cfg(unix)]
    {
        // The shell was started as its own process group (process_group(0)),
        // so its pid is the pgid. Kill the whole group.
        let _ = Command::new("kill")
            .arg("-KILL")
            .arg("--")
            .arg(format!("-{pid}"))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }
    let _ = child.kill();
    let _ = child.wait();
}

fn run_shell(config: &Config, paths: &PathPolicy, args: &Args) -> Result<ToolOutcome, ToolError> {
    #[cfg(target_os = "ios")]
    {
        let _ = (config, paths, args);
        return Ok(ToolOutcome::error(
            "run_shell is unavailable inside the iPadOS/iOS sandbox. Use workspace file tools or history tools instead.",
        ));
    }
    #[cfg(not(target_os = "ios"))]
    {
    // Disabled is the outermost gate: any call while disabled reports the
    // configuration error, regardless of what arguments were supplied.
    if !config.harness.allow_shell {
        return Ok(ToolOutcome::error(
            "Shell tool is disabled. Set harness.allow_shell = true in kimi.toml to enable run_shell.",
        ));
    }
    let tool = "run_shell";
    check_allowed(tool, args, &["command", "timeout_secs"])?;
    let command = required_str(tool, args, "command")?;
    let requested_timeout = optional_u64(tool, args, "timeout_secs", 1)?;
    if command.trim().is_empty() {
        return Err(ToolError::InvalidArgs(format!(
            "{tool}: `command` must not be empty"
        )));
    }
    let configured_timeout = config.harness.shell_timeout_secs;
    let effective_secs = requested_timeout
        .unwrap_or(configured_timeout)
        .min(configured_timeout)
        .max(1);
    let timeout = Duration::from_secs(effective_secs);

    let mut cmd = {
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            let mut c = Command::new("cmd");
            c.arg("/C").raw_arg(&command);
            // CREATE_NO_WINDOW: captured output, no flashing console window.
            c.creation_flags(0x0800_0000);
            c
        }
        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            let mut c = Command::new("sh");
            c.arg("-c").arg(&command);
            // Own process group, so a timeout can kill the whole tree.
            c.process_group(0);
            c
        }
    };
    // Command inherits the parent's environment by default (required).
    cmd.current_dir(paths.workspace())
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = cmd.spawn().map_err(|e| {
        ToolError::Other(format!(
            "{tool}: failed to start shell ('cmd /C' on Windows, 'sh -c' elsewhere): {e}"
        ))
    })?;
    let pid = child.id();
    let (Some(stdout), Some(stderr)) = (child.stdout.take(), child.stderr.take()) else {
        let _ = child.kill();
        let _ = child.wait();
        return Err(ToolError::Other(format!(
            "{tool}: failed to capture the shell's stdout/stderr pipes"
        )));
    };
    let out_capture = Arc::new(Mutex::new(ShellCapture::default()));
    let err_capture = Arc::new(Mutex::new(ShellCapture::default()));
    let out_done = Arc::new(AtomicBool::new(false));
    let err_done = Arc::new(AtomicBool::new(false));
    let _stdout_thread = thread::spawn({
        let shared = Arc::clone(&out_capture);
        let done = Arc::clone(&out_done);
        move || capture_reader(stdout, shared, done)
    });
    let _stderr_thread = thread::spawn({
        let shared = Arc::clone(&err_capture);
        let done = Arc::clone(&err_done);
        move || capture_reader(stderr, shared, done)
    });

    let waited = child.wait_timeout(timeout);
    let mut timed_out = false;
    let status = match waited {
        Ok(Some(status)) => Some(status),
        Ok(None) => {
            timed_out = true;
            kill_process_tree(&mut child, pid);
            None
        }
        Err(e) => {
            let _ = child.kill();
            let _ = child.wait();
            return Err(ToolError::Other(format!(
                "{tool}: failed while waiting for the command: {e}"
            )));
        }
    };

    let grace = if timed_out {
        Duration::from_millis(400)
    } else {
        Duration::from_millis(1_500)
    };
    wait_for_readers(&[Arc::clone(&out_done), Arc::clone(&err_done)], grace);
    let (stdout, _stdout_cut) = snapshot_capture(&out_capture);
    let (stderr, _stderr_cut) = snapshot_capture(&err_capture);

    let (is_error, exit_line) = if timed_out {
        (true, "exit_code: none (timed out)".to_string())
    } else {
        match status.and_then(|s| s.code()) {
            Some(0) => (false, "exit_code: 0".to_string()),
            Some(code) => (true, format!("exit_code: {code}")),
            None => (true, "exit_code: none (terminated by signal)".to_string()),
        }
    };
    let mut out = format!("{exit_line}\n");
    if timed_out {
        out.push_str(&format!(
            "command timed out after {effective_secs}s (timeout_secs={effective_secs}); the process was killed\n"
        ));
    }

    let mut section = String::new();
    if !stdout.is_empty() {
        section.push_str("stdout:\n");
        section.push_str(&stdout);
        if !stdout.ends_with('\n') {
            section.push('\n');
        }
    }
    if !stderr.is_empty() {
        section.push_str("stderr:\n");
        section.push_str(&stderr);
        if !stderr.ends_with('\n') {
            section.push('\n');
        }
    }
    if section.is_empty() {
        section.push_str("(no output)\n");
    }
    let room = MAX_SHELL_CHARS.saturating_sub(char_count(&out));
    if char_count(&section) > room {
        out.push_str(&take_chars(&section, room));
        out.push_str(&format!(
            "\n[output truncated: kept the first {MAX_SHELL_CHARS} characters of combined stdout/stderr; remaining output omitted]\n"
        ));
    } else {
        out.push_str(&section);
    }
    Ok(ToolOutcome {
        content: out,
        is_error,
    })
    }
}

// ------------------------------------------------- history_search/history_read

fn history_search(
    config: &Config,
    store: &Store,
    args: &Args,
    session_id: &str,
) -> Result<ToolOutcome, ToolError> {
    let tool = "history_search";
    check_allowed(tool, args, &["query", "limit", "max_chars"])?;
    let query = required_str(tool, args, "query")?;
    let limit = match optional_u64(tool, args, "limit", 1)? {
        Some(n) => as_usize(tool, "limit", n.min(20))?,
        None => 5,
    };
    let max_chars = match optional_u64(tool, args, "max_chars", 0)? {
        Some(n) => as_usize(tool, "max_chars", n.min(4_000))?.clamp(200, 4_000),
        None => config.harness.max_history_excerpt_chars.clamp(200, 4_000),
    };
    let hits = store.search_history(session_id, &query, limit, max_chars)?;
    if hits.is_empty() {
        return Ok(ToolOutcome::success(format!(
            "No matches found in history for \"{query}\"."
        )));
    }
    let lines = hits
        .iter()
        .map(|hit| {
            let role = hit.role.as_deref().filter(|s| !s.is_empty()).unwrap_or("-");
            let name = hit.name.as_deref().filter(|s| !s.is_empty()).unwrap_or("-");
            format!(
                "[history #{} | {}/{}/{}] {}",
                hit.seq, hit.kind, role, name, hit.excerpt
            )
        })
        .collect::<Vec<_>>();
    Ok(ToolOutcome::success(lines.join("\n")))
}

fn history_read(
    config: &Config,
    store: &Store,
    args: &Args,
    session_id: &str,
) -> Result<ToolOutcome, ToolError> {
    let tool = "history_read";
    check_allowed(tool, args, &["seq", "offset", "max_chars"])?;
    let seq = match args.get("seq") {
        Some(Value::Number(n)) => n.as_i64().ok_or_else(|| {
            ToolError::InvalidArgs(format!("{tool}: `seq` must be an integer, got {n}"))
        })?,
        Some(Value::Null) | None => {
            return Err(ToolError::InvalidArgs(format!(
                "{tool}: missing required integer argument `seq`"
            )))
        }
        Some(other) => {
            return Err(ToolError::InvalidArgs(format!(
                "{tool}: `seq` must be an integer, got {}",
                kind_name(other)
            )))
        }
    };
    if seq < 0 {
        return Err(ToolError::InvalidArgs(format!(
            "{tool}: `seq` must be >= 0, got {seq}"
        )));
    }
    let offset_req = optional_u64(tool, args, "offset", 0)?.unwrap_or(0);
    let offset = as_usize(tool, "offset", offset_req)?;
    let max_chars = match optional_u64(tool, args, "max_chars", 0)? {
        Some(n) => as_usize(tool, "max_chars", n.min(8_000))?.clamp(200, 8_000),
        None => config.harness.max_history_excerpt_chars.clamp(200, 8_000),
    };
    let entry = store.history_at(session_id, seq)?.ok_or_else(|| {
        ToolError::Other(format!(
            "{tool}: history record #{seq} was not found in this session"
        ))
    })?;
    let role = entry
        .role
        .as_deref()
        .filter(|s| !s.is_empty())
        .unwrap_or("-");
    let name = entry
        .name
        .as_deref()
        .filter(|s| !s.is_empty())
        .unwrap_or("-");
    let total = char_count(&entry.content);
    let header = format!(
        "[history #{} | {}/{}/{} | {total} chars total]",
        entry.seq, entry.kind, role, name
    );
    if offset >= total {
        return Ok(ToolOutcome::success(format!(
            "{header}\n[offset {offset} is at or beyond the end of this record ({total} chars); no content shown]"
        )));
    }
    let slice: String = entry.content.chars().skip(offset).take(max_chars).collect();
    let taken = char_count(&slice);
    let end = offset + taken;
    let remaining = total.saturating_sub(end);
    let mut out = format!("{header}\n{slice}");
    if remaining > 0 {
        out.push_str(&format!(
            "\n[truncated: {remaining} chars remaining; next offset={end}]"
        ));
    }
    Ok(ToolOutcome::success(out))
}
