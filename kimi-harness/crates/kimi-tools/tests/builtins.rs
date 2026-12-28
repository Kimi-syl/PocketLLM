//! Black-box tests for the public ToolRegistry API and every built-in tool.

use std::fs;
use std::path::PathBuf;
use std::time::Instant;

use kimi_core::{Capsule, Config, Store};
use kimi_tools::{ToolOutcome, ToolRegistry};
use serde_json::{json, Value};
use tempfile::TempDir;

struct Fixture {
    _tmp: TempDir,
    root: PathBuf,
    workspace: PathBuf,
    data_dir: PathBuf,
    store: Store,
    config: Config,
}

/// Cargo's per-target temporary directory lives inside the workspace target
/// directory. Some sandboxed test runners deny writes to the OS temp directory,
/// so tests create their tempdirs under `target/tmp` instead.
fn test_tempdir() -> TempDir {
    let base = PathBuf::from(env!("CARGO_TARGET_TMPDIR"));
    fs::create_dir_all(&base).expect("create cargo target tmp dir");
    tempfile::Builder::new()
        .prefix("kimi-tools-builtins-")
        .tempdir_in(&base)
        .expect("create temp dir under cargo target tmp")
}

impl Fixture {
    fn new() -> Self {
        let tmp = test_tempdir();
        let root = tmp.path().to_path_buf();
        let workspace = root.join("ws");
        fs::create_dir_all(&workspace).unwrap();
        let data_dir = workspace.join(".kimi");
        Self {
            _tmp: tmp,
            root,
            workspace,
            data_dir,
            store: Store::open_in_memory().unwrap(),
            config: Config::default(),
        }
    }

    fn registry(&self) -> ToolRegistry {
        self.registry_with(&self.config)
    }

    fn registry_with(&self, config: &Config) -> ToolRegistry {
        ToolRegistry::new(config, &self.workspace, &self.data_dir, self.store.clone())
            .expect("registry construction should succeed")
    }

    fn call(&self, reg: &mut ToolRegistry, name: &str, args: Value) -> ToolOutcome {
        reg.execute(name, &args.to_string(), "test-session")
    }

    fn write(&self, rel: &str, content: &str) -> PathBuf {
        let path = self.workspace.join(rel);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        fs::write(&path, content).unwrap();
        path
    }

    fn write_bytes(&self, rel: &str, bytes: &[u8]) -> PathBuf {
        let path = self.workspace.join(rel);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        fs::write(&path, bytes).unwrap();
        path
    }

    fn read(&self, rel: &str) -> String {
        fs::read_to_string(self.workspace.join(rel)).unwrap()
    }
}

fn next_start_line(content: &str) -> Option<usize> {
    let idx = content.rfind("next_start_line=")?;
    let rest = &content[idx + "next_start_line=".len()..];
    let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
    digits.parse().ok()
}

fn next_offset(content: &str) -> Option<usize> {
    let idx = content.rfind("next offset=")?;
    let rest = &content[idx + "next offset=".len()..];
    let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
    digits.parse().ok()
}

fn is_error(outcome: &ToolOutcome, needle: &str) {
    assert!(
        outcome.is_error,
        "expected an error outcome containing {needle:?}, got success: {}",
        outcome.content
    );
    assert!(
        outcome
            .content
            .to_lowercase()
            .contains(&needle.to_lowercase()),
        "error content {:?} did not contain {:?}",
        outcome.content,
        needle
    );
}

fn is_ok(outcome: &ToolOutcome) -> &str {
    assert!(
        !outcome.is_error,
        "expected success, got error: {}",
        outcome.content
    );
    &outcome.content
}

// ------------------------------------------------------- registry and schema

#[test]
fn schemas_metadata_and_argument_errors() {
    let fx = Fixture::new();
    let mut reg = fx.registry();

    let expected = vec![
        "delete_file",
        "edit_file",
        "glob_files",
        "history_read",
        "history_search",
        "list_dir",
        "make_dir",
        "move_file",
        "read_file",
        "run_shell",
        "search_files",
        "update_state",
        "write_file",
    ];
    assert_eq!(reg.tool_names(), expected);
    assert_eq!(reg.schemas(), reg.schemas(), "schemas must be stable");
    let schema_names: Vec<String> = reg
        .schemas()
        .iter()
        .map(|s| s.function.name.clone())
        .collect();
    let mut sorted = schema_names.clone();
    sorted.sort();
    assert_eq!(schema_names, sorted, "schemas must be sorted by name");
    assert_eq!(schema_names, expected);
    for schema in reg.schemas() {
        assert_eq!(schema.kind, "function");
        assert!(
            !schema.function.description.is_empty(),
            "{} needs a description",
            schema.function.name
        );
        assert_eq!(
            schema
                .function
                .parameters
                .get("type")
                .and_then(Value::as_str),
            Some("object")
        );
        assert_eq!(
            schema
                .function
                .parameters
                .get("additionalProperties")
                .and_then(Value::as_bool),
            Some(false),
            "{} schema should reject unknown arguments",
            schema.function.name
        );
    }
    let update = reg
        .schemas()
        .into_iter()
        .find(|s| s.function.name == "update_state")
        .unwrap();
    let props = update.function.parameters["properties"]
        .as_object()
        .unwrap();
    let mut keys: Vec<&str> = props.keys().map(String::as_str).collect();
    keys.sort();
    assert_eq!(
        keys,
        vec![
            "add_constraints",
            "add_decisions",
            "blockers",
            "current_step",
            "goal",
            "next_step",
            "progress"
        ]
    );
    assert!(update
        .function
        .description
        .to_lowercase()
        .contains("milestone"));
    assert_eq!(props["add_decisions"]["type"], "array");
    assert_eq!(props["blockers"]["type"], "array");

    assert!(reg.is_known("read_file"));
    assert!(!reg.is_known("no_such_tool"));
    for name in ["write_file", "edit_file", "run_shell"] {
        assert!(reg.side_effecting(name), "{name} must be side-effecting");
    }
    for name in [
        "read_file",
        "list_dir",
        "search_files",
        "history_search",
        "history_read",
        "update_state",
    ] {
        assert!(
            !reg.side_effecting(name),
            "{name} should not be marked side-effecting"
        );
    }
    assert!(!reg.side_effecting("no_such_tool"));

    // update_state is only a schema here; the runtime intercepts it.
    let out = reg.execute("update_state", r#"{"progress":"halfway"}"#, "s");
    assert!(out.is_error);
    assert!(
        out.content.contains("handled by the runtime"),
        "{}",
        out.content
    );
    // Even malformed args for update_state get the runtime message.
    let out = reg.execute("update_state", "not json", "s");
    assert!(out.is_error);
    assert!(out.content.contains("handled by the runtime"));

    is_error(&reg.execute("no_such_tool", "{}", "s"), "unknown tool");
    is_error(
        &reg.execute("read_file", "{not json", "s"),
        "not valid JSON",
    );
    is_error(
        &reg.execute("read_file", "[]", "s"),
        "must be a JSON object",
    );
    is_error(
        &reg.execute("read_file", r#"{"path":"a","bogus":1}"#, "s"),
        "unexpected argument `bogus`",
    );
    is_error(&reg.execute("read_file", "{}", "s"), "`path`");
    is_error(
        &reg.execute("read_file", "null", "s"),
        "must be a JSON object",
    );
    is_error(
        &reg.execute("read_file", r#"{"path":7}"#, "s"),
        "must be a string",
    );
    is_error(&reg.execute("list_dir", r#"{"depth":0}"#, "s"), "depth");
    is_error(&reg.execute("list_dir", r#"{"depth":"2"}"#, "s"), "integer");
    is_error(&reg.execute("list_dir", r#"{"depth":1.5}"#, "s"), "integer");
    is_error(
        &reg.execute("read_file", r#"{"path":"x","max_chars":0}"#, "s"),
        "max_chars",
    );

    reg.close();
    reg.close();
    assert_eq!(reg.tool_names(), expected);
}

// --------------------------------------------------------------- read_file

#[test]
fn read_file_numbering_ranges_and_truncation() {
    let fx = Fixture::new();
    let ten_lines: String = (1..=10).map(|i| format!("line {i:02} abc\n")).collect();
    fx.write("notes.txt", &ten_lines);
    let mut reg = fx.registry();

    let out = fx.call(&mut reg, "read_file", json!({"path": "notes.txt"}));
    let content = is_ok(&out);
    let lines: Vec<&str> = content.lines().collect();
    assert_eq!(lines[0], "notes.txt: lines 1-10 of 10 (120 chars total)");
    for i in 1..=10 {
        assert_eq!(lines[i], format!("{i}: line {i:02} abc"));
    }
    assert!(!content.contains("truncated"));
    assert!(!content.contains("next_start_line"));

    let out = fx.call(
        &mut reg,
        "read_file",
        json!({"path": "notes.txt", "start_line": 2, "end_line": 4}),
    );
    let content = is_ok(&out);
    let lines: Vec<&str> = content.lines().collect();
    assert_eq!(lines[0], "notes.txt: lines 2-4 of 10 (120 chars total)");
    assert_eq!(lines[1], "2: line 02 abc");
    assert_eq!(lines[2], "3: line 03 abc");
    assert_eq!(lines[3], "4: line 04 abc");
    assert!(!content.contains("line 01"));
    assert!(!content.contains("line 05"));
    assert!(content.contains("next_start_line=5"), "{}", content);

    let out = fx.call(
        &mut reg,
        "read_file",
        json!({"path": "notes.txt", "start_line": 8, "end_line": 50}),
    );
    let content = is_ok(&out);
    assert!(content.contains("lines 8-10 of 10"));
    assert!(content.contains("10: line 10 abc"));
    assert!(!content.contains("next_start_line"));

    // Following next_start_line with a small budget must eventually read all
    // ten lines without losing any whole line.
    let mut seen = vec![false; 11];
    let mut start = 1usize;
    let mut iterations = 0;
    loop {
        iterations += 1;
        assert!(iterations < 20, "pagination did not make progress");
        let out = fx.call(
            &mut reg,
            "read_file",
            json!({"path": "notes.txt", "start_line": start, "max_chars": 60}),
        );
        let content = is_ok(&out);
        for line in content.lines() {
            if let Some((num, _)) = line.split_once(": line ") {
                if let Ok(n) = num.trim().parse::<usize>() {
                    if n >= start && n <= 10 {
                        seen[n] = true;
                    }
                }
            }
        }
        if content.contains("truncated") {
            let next = next_start_line(content).expect("truncation must report next_start_line");
            assert!(
                next > start,
                "next_start_line must advance: {next} <= {start}"
            );
            start = next;
        } else {
            break;
        }
    }
    assert!(seen[1..=10].iter().all(|s| *s), "lost lines: {seen:?}");

    // A line larger than the entire budget is cut mid-line and resumes at the
    // next line, with the footer explaining what happened.
    let out = fx.call(
        &mut reg,
        "read_file",
        json!({"path": "notes.txt", "max_chars": 8}),
    );
    let content = is_ok(&out);
    assert!(content.contains("truncated"));
    assert!(content.contains("cut mid-line"), "{}", content);
    assert_eq!(next_start_line(content), Some(2));
    assert!(content.contains("1: line "), "{}", content);
    assert!(!content.contains("2: line 02"));

    // An empty file is valid and clearly reported, not an error.
    fx.write("empty.txt", "");
    let out = fx.call(&mut reg, "read_file", json!({"path": "empty.txt"}));
    assert!(is_ok(&out).contains("empty file"));
    let out = fx.call(
        &mut reg,
        "read_file",
        json!({"path": "empty.txt", "start_line": 2}),
    );
    is_error(&out, "invalid range");

    // Invalid ranges.
    is_error(
        &fx.call(
            &mut reg,
            "read_file",
            json!({"path": "notes.txt", "start_line": 0}),
        ),
        ">= 1",
    );
    is_error(
        &fx.call(
            &mut reg,
            "read_file",
            json!({"path": "notes.txt", "end_line": 0}),
        ),
        ">= 1",
    );
    is_error(
        &fx.call(
            &mut reg,
            "read_file",
            json!({"path": "notes.txt", "start_line": 5, "end_line": 3}),
        ),
        "invalid range",
    );
    is_error(
        &fx.call(
            &mut reg,
            "read_file",
            json!({"path": "notes.txt", "start_line": 11}),
        ),
        "invalid range",
    );
    is_error(
        &fx.call(
            &mut reg,
            "read_file",
            json!({"path": "notes.txt", "start_line": 11, "end_line": 12}),
        ),
        "invalid range",
    );

    // Dots are normalised, and absolute paths (normal and canonical `\\?\`)
    // inside the workspace are accepted.
    assert!(
        is_ok(&fx.call(&mut reg, "read_file", json!({"path": "./notes.txt"})))
            .contains("1: line 01 abc")
    );
    let abs_plain = fx.workspace.join("notes.txt").to_string_lossy().to_string();
    assert!(
        is_ok(&fx.call(&mut reg, "read_file", json!({"path": abs_plain})))
            .contains("10: line 10 abc")
    );
    let abs_canon = fs::canonicalize(fx.workspace.join("notes.txt")).unwrap();
    let out = fx.call(
        &mut reg,
        "read_file",
        json!({"path": abs_canon.to_string_lossy()}),
    );
    assert!(is_ok(&out).contains("1: line 01 abc"));
}

#[test]
fn read_file_rejects_directories_binary_and_non_utf8() {
    let fx = Fixture::new();
    fx.write("dir/file.txt", "ok\n");
    fx.write_bytes("binary.bin", b"abc\0def\n");
    fx.write_bytes("latin1.txt", &[0xff, 0xfe, 0x41, 0x0a]);
    let mut reg = fx.registry();

    is_error(
        &fx.call(&mut reg, "read_file", json!({"path": "dir"})),
        "directory",
    );
    is_error(
        &fx.call(&mut reg, "read_file", json!({"path": "."})),
        "directory",
    );
    is_error(
        &fx.call(&mut reg, "read_file", json!({"path": "binary.bin"})),
        "binary",
    );
    is_error(
        &fx.call(&mut reg, "read_file", json!({"path": "latin1.txt"})),
        "UTF-8",
    );
    is_error(
        &fx.call(&mut reg, "read_file", json!({"path": "missing.txt"})),
        "cannot access",
    );
}

#[test]
fn read_file_is_bounded_for_huge_files_and_config_caps_requested_chars() {
    let fx = Fixture::new();
    let huge = format!(
        "BEGIN\n{}\nEND\n",
        (1..=5_000)
            .map(|i| format!("row-{i:05} abcdefghijklmnopqrstuvwxyz"))
            .collect::<Vec<_>>()
            .join("\n")
    );
    fx.write("huge.txt", &huge);
    assert!(huge.len() > 100_000);

    // Default config: base budget = min(6000*2, 50000) = 12000.
    let mut reg = fx.registry();
    let out = fx.call(&mut reg, "read_file", json!({"path": "huge.txt"}));
    let content = is_ok(&out);
    assert!(content.contains("truncated"), "{}", content);
    let next = next_start_line(content).expect("huge read must report next_start_line");
    assert!(next > 1);
    assert!(!content.contains("END"));
    assert!(
        content.chars().count() < 12_500,
        "chars={}",
        content.chars().count()
    );
    assert!(
        content.contains(&format!("of 5002 ({} chars total)", huge.chars().count())),
        "{}",
        content.lines().next().unwrap()
    );
    let out = fx.call(
        &mut reg,
        "read_file",
        json!({"path": "huge.txt", "max_chars": 50000}),
    );
    let content = is_ok(&out);
    assert!(content.contains("truncated"));
    assert!(content.chars().count() < 12_500);
    let out = fx.call(
        &mut reg,
        "read_file",
        json!({"path": "huge.txt", "max_chars": 500}),
    );
    let content = is_ok(&out);
    assert!(content.contains("truncated"));
    assert!(
        content.chars().count() < 900,
        "chars={}",
        content.chars().count()
    );

    // Config max_tool_result_chars=100 => base budget 200 even when the
    // request asks for the schema maximum.
    let mut small_cfg = Config::default();
    small_cfg.harness.max_tool_result_chars = 100;
    let mut small = fx.registry_with(&small_cfg);
    let out = fx.call(
        &mut small,
        "read_file",
        json!({"path": "huge.txt", "max_chars": 50000}),
    );
    let content = is_ok(&out);
    assert!(content.contains("truncated"));
    assert!(content.contains("max_chars=200"), "{}", content);
    assert!(
        content.chars().count() < 800,
        "chars={}",
        content.chars().count()
    );

    // Resuming from the reported next line eventually reaches END without ever
    // returning the whole file in one result.
    let mut start = 1usize;
    let mut rounds = 0;
    let mut previous = 0usize;
    let mut reached_end = false;
    loop {
        rounds += 1;
        assert!(rounds < 3000, "pagination stalled");
        let out = fx.call(
            &mut small,
            "read_file",
            json!({"path": "huge.txt", "start_line": start, "max_chars": 50000}),
        );
        let content = is_ok(&out);
        assert!(content.chars().count() < 800);
        if content.contains("END") {
            reached_end = true;
            break;
        }
        let next = next_start_line(content).expect("truncation must provide next_start_line");
        assert!(next > previous && next > start.saturating_sub(1));
        previous = start;
        start = next;
    }
    assert!(
        reached_end,
        "never reached END by following next_start_line"
    );
}

// -------------------------------------------------------------- path safety

#[test]
fn path_traversal_is_blocked_for_read_write_and_edit() {
    let fx = Fixture::new();
    fx.write("inside.txt", "inside\n");
    fx.write("../outside.txt", "secret outside\n");
    fs::create_dir_all(fx.root.join("outside_dir")).unwrap();
    fs::write(fx.root.join("outside_dir/secret.txt"), "dir secret\n").unwrap();
    let mut reg = fx.registry();
    let outside = fx.root.join("outside.txt");
    let outside_str = outside.to_string_lossy().to_string();
    let outside_dir_str = fx.root.join("outside_dir").to_string_lossy().to_string();

    // read_file: relative traversal, absolute outside, dot-dot in the middle.
    for path in [
        "../outside.txt".to_string(),
        outside_str.clone(),
        "sub/../../outside.txt".to_string(),
        "a/b/../../../outside.txt".to_string(),
    ] {
        let out = fx.call(&mut reg, "read_file", json!({"path": path}));
        is_error(&out, "path escapes workspace");
    }
    // Nonexistent outside paths still report the workspace escape clearly.
    is_error(
        &fx.call(
            &mut reg,
            "read_file",
            json!({"path": "../does-not-exist.txt"}),
        ),
        "path escapes workspace",
    );

    // Other read-only tools are confined too.
    is_error(
        &fx.call(&mut reg, "list_dir", json!({"path": ".."})),
        "path escapes workspace",
    );
    is_error(
        &fx.call(&mut reg, "list_dir", json!({"path": outside_dir_str})),
        "path escapes workspace",
    );
    is_error(
        &fx.call(
            &mut reg,
            "search_files",
            json!({"query": "secret", "path": ".."}),
        ),
        "path escapes workspace",
    );
    is_error(
        &fx.call(
            &mut reg,
            "search_files",
            json!({"query": "secret", "path": outside_dir_str}),
        ),
        "path escapes workspace",
    );
    is_error(
        &fx.call(
            &mut reg,
            "search_files",
            json!({"query": "secret", "path": outside_str}),
        ),
        "path escapes workspace",
    );

    // write_file / edit_file cannot escape, and outside files are untouched.
    for (tool, args) in [
        (
            "write_file",
            json!({"path": "../escaped.txt", "content": "x"}),
        ),
        (
            "write_file",
            json!({"path": "../outside.txt", "content": "pwned"}),
        ),
        (
            "write_file",
            json!({"path": fx.root.join("escaped2.txt").to_string_lossy(), "content": "x"}),
        ),
        (
            "write_file",
            json!({"path": "sub/../../escaped3.txt", "content": "x"}),
        ),
        (
            "edit_file",
            json!({"path": "../outside.txt", "old_text": "secret", "new_text": "pwned"}),
        ),
        (
            "edit_file",
            json!({"path": outside_str.clone(), "old_text": "secret", "new_text": "pwned"}),
        ),
    ] {
        let out = fx.call(&mut reg, tool, args);
        is_error(&out, "path escapes workspace");
    }
    assert!(!fx.root.join("escaped.txt").exists());
    assert!(!fx.root.join("escaped2.txt").exists());
    assert!(!fx.root.join("escaped3.txt").exists());
    assert_eq!(fs::read_to_string(&outside).unwrap(), "secret outside\n");

    // In-workspace paths with harmless `.`/`..` segments work.
    let out = fx.call(&mut reg, "read_file", json!({"path": "sub/../inside.txt"}));
    assert!(is_ok(&out).contains("inside"));
    let out = fx.call(
        &mut reg,
        "write_file",
        json!({"path": "new/nested/deep/file.txt", "content": "created\n"}),
    );
    is_ok(&out);
    assert_eq!(fx.read("new/nested/deep/file.txt"), "created\n");

    // Absolute paths inside the workspace are accepted in both plain and
    // canonicalised (`\\?\`) form.
    let plain_abs = fx.workspace.join("abs_plain.txt");
    let out = fx.call(
        &mut reg,
        "write_file",
        json!({"path": plain_abs.to_string_lossy(), "content": "plain\n"}),
    );
    is_ok(&out);
    assert_eq!(fs::read_to_string(&plain_abs).unwrap(), "plain\n");
    let canon_abs = fs::canonicalize(&fx.workspace)
        .unwrap()
        .join("abs_canon.txt");
    let out = fx.call(
        &mut reg,
        "write_file",
        json!({"path": canon_abs.to_string_lossy(), "content": "canon\n"}),
    );
    is_ok(&out);
    assert_eq!(fs::read_to_string(&canon_abs).unwrap(), "canon\n");

    // Symlink escape (skipped automatically if the OS denies symlink creation).
    let link = fx.workspace.join("link_out.txt");
    #[cfg(windows)]
    let link_result = std::os::windows::fs::symlink_file(&outside, &link);
    #[cfg(unix)]
    let link_result = std::os::unix::fs::symlink(&outside, &link);
    if link_result.is_ok() {
        let out = fx.call(&mut reg, "read_file", json!({"path": "link_out.txt"}));
        is_error(&out, "path escapes workspace");
        let out = fx.call(
            &mut reg,
            "write_file",
            json!({"path": "link_out.txt", "content": "pwned through symlink"}),
        );
        is_error(&out, "path escapes workspace");
        assert_eq!(fs::read_to_string(&outside).unwrap(), "secret outside\n");
        let out = fx.call(
            &mut reg,
            "edit_file",
            json!({"path": "link_out.txt", "old_text": "secret", "new_text": "pwned"}),
        );
        is_error(&out, "path escapes workspace");
        assert_eq!(fs::read_to_string(&outside).unwrap(), "secret outside\n");
    }

    // Symlinked directory escape.
    let dir_link = fx.workspace.join("link_out_dir");
    #[cfg(windows)]
    let dir_link_result = std::os::windows::fs::symlink_dir(fx.root.join("outside_dir"), &dir_link);
    #[cfg(unix)]
    let dir_link_result = std::os::unix::fs::symlink(fx.root.join("outside_dir"), &dir_link);
    if dir_link_result.is_ok() {
        let out = fx.call(
            &mut reg,
            "read_file",
            json!({"path": "link_out_dir/secret.txt"}),
        );
        is_error(&out, "path escapes workspace");
        let out = fx.call(
            &mut reg,
            "write_file",
            json!({"path": "link_out_dir/new/deep.txt", "content": "x"}),
        );
        is_error(&out, "path escapes workspace");
        assert!(!fx.root.join("outside_dir/new/deep.txt").exists());
        // list_dir/search_files must not follow the escaping symlink.
        let out = fx.call(&mut reg, "list_dir", json!({"path": "link_out_dir"}));
        is_error(&out, "path escapes workspace");
        let out = fx.call(
            &mut reg,
            "search_files",
            json!({"query": "secret", "path": "link_out_dir"}),
        );
        is_error(&out, "path escapes workspace");
    }
}

#[test]
fn writes_and_edits_inside_data_dir_are_blocked() {
    let fx = Fixture::new();
    // Pre-create some data-dir content through the filesystem (not the tools).
    fx.write(".kimi/existing.txt", "keep me\n");
    let mut reg = fx.registry();

    let attempts: Vec<(&str, Value)> = vec![
        (
            "write_file",
            json!({"path": ".kimi/evil.txt", "content": "x"}),
        ),
        (
            "write_file",
            json!({"path": ".kimi/new/sub/evil.txt", "content": "x"}),
        ),
        (
            "write_file",
            json!({"path": fx.data_dir.join("evil_abs.txt").to_string_lossy(), "content": "x"}),
        ),
        (
            "write_file",
            json!({"path": "sub/../.kimi/evil_dotdot.txt", "content": "x"}),
        ),
        (
            "edit_file",
            json!({"path": ".kimi/existing.txt", "old_text": "keep", "new_text": "pwn"}),
        ),
    ];
    for (tool, args) in attempts {
        let out = fx.call(&mut reg, tool, args);
        is_error(&out, "data directory");
    }
    assert!(!fx.workspace.join(".kimi/evil.txt").exists());
    assert!(!fx.workspace.join(".kimi/new/sub/evil.txt").exists());
    assert!(!fx.data_dir.join("evil_abs.txt").exists());
    assert!(!fx.workspace.join(".kimi/evil_dotdot.txt").exists());
    assert_eq!(fx.read(".kimi/existing.txt"), "keep me\n");

    // Windows paths are case-insensitive even when the data directory does
    // not exist yet: `.KIMI` must not bypass a configured `.kimi` block.
    #[cfg(windows)]
    {
        let fresh = Fixture::new();
        let mut fresh_reg = fresh.registry();
        let out = fresh.call(
            &mut fresh_reg,
            "write_file",
            json!({"path": ".KIMI/evil_case.txt", "content": "x"}),
        );
        is_error(&out, "data directory");
        assert!(!fresh.workspace.join(".kimi/evil_case.txt").exists());
        let out = fresh.call(
            &mut fresh_reg,
            "edit_file",
            json!({"path": ".KIMI/existing_case.txt", "old_text": "a", "new_text": "b"}),
        );
        is_error(&out, "data directory");
    }

    // A symlink inside the workspace pointing into the data dir is also
    // blocked for writes (and for reads it is still inside the workspace, so
    // read_file may access it, but list/search skip it).
    let link = fx.workspace.join("data_link.txt");
    #[cfg(windows)]
    let link_result = std::os::windows::fs::symlink_file(fx.data_dir.join("existing.txt"), &link);
    #[cfg(unix)]
    let link_result = std::os::unix::fs::symlink(fx.data_dir.join("existing.txt"), &link);
    if link_result.is_ok() {
        let out = fx.call(
            &mut reg,
            "write_file",
            json!({"path": "data_link.txt", "content": "pwn"}),
        );
        is_error(&out, "data directory");
        assert_eq!(fx.read(".kimi/existing.txt"), "keep me\n");
    }
}

// ----------------------------------------------------------------- write_file

#[test]
fn write_file_returns_compact_status_and_diff_not_full_content() {
    let fx = Fixture::new();
    let mut reg = fx.registry();

    // Creation is a diff against an empty file.
    let out = fx.call(
        &mut reg,
        "write_file",
        json!({"path": "a.txt", "content": "hello\nworld\n"}),
    );
    let content = is_ok(&out);
    assert!(content.starts_with("created a.txt"), "{}", content);
    assert!(content.contains("--- a/a.txt"), "{}", content);
    assert!(content.contains("+++ b/a.txt"), "{}", content);
    assert!(content.contains("+hello\n+world"), "{}", content);
    assert!(
        !content.contains("\nhello\nworld\n"),
        "raw content must not be echoed outside the diff: {}",
        content
    );
    assert_eq!(fx.read("a.txt"), "hello\nworld\n");

    // Overwrite: only the changed line appears in the diff, not the full file.
    fx.write("note.txt", "keep me\nchange me\n");
    let out = fx.call(
        &mut reg,
        "write_file",
        json!({"path": "note.txt", "content": "keep me\nchanged!\n"}),
    );
    let content = is_ok(&out);
    assert!(content.starts_with("wrote note.txt"), "{}", content);
    assert!(content.contains("-change me"), "{}", content);
    assert!(content.contains("+changed!"), "{}", content);
    assert!(content.contains(" keep me"), "{}", content);
    assert!(!content.contains("+keep me"), "{}", content);
    assert!(
        !content.contains("keep me\nchanged!"),
        "full new content must not be echoed: {}",
        content
    );
    assert_eq!(fx.read("note.txt"), "keep me\nchanged!\n");

    // Byte-identical rewrite reports unchanged and emits no diff.
    let out = fx.call(
        &mut reg,
        "write_file",
        json!({"path": "note.txt", "content": "keep me\nchanged!\n"}),
    );
    let content = is_ok(&out);
    assert!(content.starts_with("unchanged: note.txt"), "{}", content);
    assert!(!content.contains("---"));
    assert!(!content.contains("@@"));
    assert!(!content.contains("changed!"));

    // Parent directories are created inside the workspace.
    let out = fx.call(
        &mut reg,
        "write_file",
        json!({"path": "deep/dir/new.txt", "content": "nested\n"}),
    );
    let content = is_ok(&out);
    assert!(content.starts_with("created deep/dir/new.txt"));
    assert_eq!(fx.read("deep/dir/new.txt"), "nested\n");

    // Creating an empty file works, and emptying an existing file shows
    // deletions in the diff.
    let out = fx.call(
        &mut reg,
        "write_file",
        json!({"path": "empty.txt", "content": ""}),
    );
    let content = is_ok(&out);
    assert!(content.starts_with("created empty.txt"), "{}", content);
    assert_eq!(fx.read("empty.txt"), "");
    let out = fx.call(
        &mut reg,
        "write_file",
        json!({"path": "empty.txt", "content": "gone\n"}),
    );
    is_ok(&out);
    let out = fx.call(
        &mut reg,
        "write_file",
        json!({"path": "empty.txt", "content": ""}),
    );
    let content = is_ok(&out);
    assert!(content.contains("-gone"), "{}", content);
    assert_eq!(fx.read("empty.txt"), "");

    // Errors: directory target, binary/non-UTF-8 existing content, missing args.
    is_error(
        &fx.call(
            &mut reg,
            "write_file",
            json!({"path": "deep", "content": "x"}),
        ),
        "directory",
    );
    fx.write_bytes("bin.dat", &[0u8, 1, 2, 3]);
    is_error(
        &fx.call(
            &mut reg,
            "write_file",
            json!({"path": "bin.dat", "content": "text"}),
        ),
        "binary",
    );
    assert_eq!(
        fs::read(fx.workspace.join("bin.dat")).unwrap(),
        vec![0u8, 1, 2, 3]
    );
    fx.write_bytes("latin1.txt", &[0xE9, 0x41]);
    is_error(
        &fx.call(
            &mut reg,
            "write_file",
            json!({"path": "latin1.txt", "content": "text"}),
        ),
        "UTF-8",
    );
    assert_eq!(
        fs::read(fx.workspace.join("latin1.txt")).unwrap(),
        vec![0xE9, 0x41]
    );
    is_error(
        &fx.call(&mut reg, "write_file", json!({"path": "a.txt"})),
        "content",
    );
}

// ------------------------------------------------------------------ edit_file

#[test]
fn edit_file_unique_ambiguous_replace_all_and_diff_only() {
    let fx = Fixture::new();
    let mut reg = fx.registry();
    fx.write("doc.txt", "alpha one\nalpha two\nbeta\n");

    // Unique replacement: diff only, file updated.
    let out = fx.call(
        &mut reg,
        "edit_file",
        json!({"path": "doc.txt", "old_text": "beta", "new_text": "BETA"}),
    );
    let content = is_ok(&out);
    assert!(content.starts_with("edited doc.txt"), "{}", content);
    assert!(content.contains("--- a/doc.txt"), "{}", content);
    assert!(content.contains("@@"), "{}", content);
    assert!(content.contains("-beta"), "{}", content);
    assert!(content.contains("+BETA"), "{}", content);
    assert!(
        !content.contains("alpha one\nalpha two\nBETA"),
        "edit_file must not echo the whole new file: {}",
        content
    );
    assert_eq!(fx.read("doc.txt"), "alpha one\nalpha two\nBETA\n");

    // Ambiguous match without replace_all: error with count, file untouched.
    let out = fx.call(
        &mut reg,
        "edit_file",
        json!({"path": "doc.txt", "old_text": "alpha", "new_text": "ALPHA"}),
    );
    is_error(&out, "2 times");
    is_error(&out, "replace_all");
    assert_eq!(fx.read("doc.txt"), "alpha one\nalpha two\nBETA\n");

    // replace_all=true replaces every occurrence.
    let out = fx.call(
        &mut reg,
        "edit_file",
        json!({"path": "doc.txt", "old_text": "alpha", "new_text": "ALPHA", "replace_all": true}),
    );
    let content = is_ok(&out);
    assert!(content.contains("2 occurrence(s) replaced"), "{}", content);
    assert!(content.contains("+ALPHA one"), "{}", content);
    assert!(content.contains("+ALPHA two"), "{}", content);
    assert_eq!(fx.read("doc.txt"), "ALPHA one\nALPHA two\nBETA\n");

    // Not found, empty old_text, no-op replacement.
    let out = fx.call(
        &mut reg,
        "edit_file",
        json!({"path": "doc.txt", "old_text": "does-not-exist", "new_text": "x"}),
    );
    is_error(&out, "not found");
    assert_eq!(fx.read("doc.txt"), "ALPHA one\nALPHA two\nBETA\n");
    let out = fx.call(
        &mut reg,
        "edit_file",
        json!({"path": "doc.txt", "old_text": "", "new_text": "x"}),
    );
    is_error(&out, "must not be empty");
    let out = fx.call(
        &mut reg,
        "edit_file",
        json!({"path": "doc.txt", "old_text": "BETA", "new_text": "BETA"}),
    );
    let content = is_ok(&out);
    assert!(content.starts_with("unchanged"), "{}", content);
    assert!(!content.contains("---"));

    // Deletion via empty new_text; multiline and Unicode exact matches.
    let out = fx.call(
        &mut reg,
        "edit_file",
        json!({"path": "doc.txt", "old_text": "BETA\n", "new_text": ""}),
    );
    is_ok(&out);
    assert_eq!(fx.read("doc.txt"), "ALPHA one\nALPHA two\n");

    fx.write("uni.txt", "héllo\nwörld\n");
    let out = fx.call(
        &mut reg,
        "edit_file",
        json!({"path": "uni.txt", "old_text": "héllo\nwörld", "new_text": "héllo\n🌍"}),
    );
    let content = is_ok(&out);
    assert!(content.contains("+🌍"), "{}", content);
    assert!(content.contains("-wörld"), "{}", content);
    assert_eq!(fx.read("uni.txt"), "héllo\n🌍\n");

    // replace_all=false (explicit) still requires uniqueness.
    fx.write("dupe.txt", "x x x\n");
    let out = fx.call(
        &mut reg,
        "edit_file",
        json!({"path": "dupe.txt", "old_text": "x", "new_text": "y", "replace_all": false}),
    );
    is_error(&out, "3 times");
    assert_eq!(fx.read("dupe.txt"), "x x x\n");

    // Missing file, directory, binary and wrong argument types.
    is_error(
        &fx.call(
            &mut reg,
            "edit_file",
            json!({"path": "nope.txt", "old_text": "a", "new_text": "b"}),
        ),
        "not found",
    );
    fs::create_dir_all(fx.workspace.join("adir")).unwrap();
    is_error(
        &fx.call(
            &mut reg,
            "edit_file",
            json!({"path": "adir", "old_text": "a", "new_text": "b"}),
        ),
        "directory",
    );
    fx.write_bytes("bin.dat", &[0u8, 0x41]);
    is_error(
        &fx.call(
            &mut reg,
            "edit_file",
            json!({"path": "bin.dat", "old_text": "A", "new_text": "B"}),
        ),
        "binary",
    );
    fx.write_bytes("latin1.txt", &[0xE9, 0x41]);
    is_error(
        &fx.call(
            &mut reg,
            "edit_file",
            json!({"path": "latin1.txt", "old_text": "A", "new_text": "B"}),
        ),
        "UTF-8",
    );
    is_error(
        &fx.call(
            &mut reg,
            "edit_file",
            json!({"path": "doc.txt", "old_text": "ALPHA", "new_text": "X", "replace_all": "yes"}),
        ),
        "boolean",
    );
    is_error(
        &fx.call(
            &mut reg,
            "edit_file",
            json!({"path": "doc.txt", "old_text": "ALPHA"}),
        ),
        "new_text",
    );
}

// ------------------------------------------------------------------- list_dir

#[test]
fn list_dir_is_sorted_skips_noise_and_is_bounded() {
    let fx = Fixture::new();
    fx.write("a.txt", "a");
    fx.write("b.txt", "b");
    fx.write("adir/nested/deep.txt", "d");
    fx.write("adir/a2.txt", "a2");
    fx.write("zdir/zfile.txt", "z");
    fx.write(".git/config", "x");
    fx.write("target/t.txt", "x");
    fx.write("node_modules/m.js", "x");
    fx.write(".kimi/db.txt", "x");
    let mut reg = fx.registry();

    let out = fx.call(&mut reg, "list_dir", json!({}));
    let content = is_ok(&out);
    let lines: Vec<&str> = content.lines().collect();
    assert_eq!(lines[0], "entries in . (depth 1, max 200):");
    assert_eq!(
        &lines[1..],
        &["  adir/", "  zdir/", "  a.txt", "  b.txt"],
        "directories first then files, each sorted: {}",
        content
    );
    for hidden in [".git", "target", "node_modules", ".kimi"] {
        assert!(!content.contains(hidden), "list leaked {hidden}: {content}");
    }
    assert!(!content.contains("a2.txt"));
    assert!(!content.contains("zfile.txt"));
    assert!(!content.contains("deep.txt"));
    assert!(!content.contains("truncated"));

    // depth=2 shows one level inside each directory but not the third level.
    let out = fx.call(&mut reg, "list_dir", json!({"depth": 2}));
    let content = is_ok(&out);
    assert_eq!(
        content.lines().collect::<Vec<_>>(),
        vec![
            "entries in . (depth 2, max 200):",
            "  adir/",
            "    nested/",
            "    a2.txt",
            "  zdir/",
            "    zfile.txt",
            "  a.txt",
            "  b.txt",
        ],
        "{}",
        content
    );

    // depth=3 reaches deep.txt; larger requests are clamped to depth 3.
    for depth in [3, 99] {
        let out = fx.call(&mut reg, "list_dir", json!({"depth": depth}));
        let content = is_ok(&out);
        assert!(
            content.contains("entries in . (depth 3, max 200):"),
            "{}",
            content
        );
        assert!(content.contains("      deep.txt"), "{}", content);
        assert!(content.contains("    nested/"), "{}", content);
        assert!(content.contains("  zdir/"));
        assert!(!content.contains(".git"));
    }

    // max_entries caps the number of entries and reports truncation.
    let out = fx.call(&mut reg, "list_dir", json!({"max_entries": 2}));
    let content = is_ok(&out);
    let entry_lines = content
        .lines()
        .filter(|l| !l.starts_with("entries in ") && !l.starts_with('['))
        .count();
    assert_eq!(entry_lines, 2, "{}", content);
    assert!(content.contains("  adir/"));
    assert!(content.contains("  zdir/"));
    assert!(!content.contains("  a.txt"));
    assert!(
        content.contains("truncated at max_entries=2"),
        "{}",
        content
    );
    // Exactly matching the count is not truncation.
    let out = fx.call(&mut reg, "list_dir", json!({"max_entries": 4}));
    let content = is_ok(&out);
    assert!(!content.contains("truncated"), "{}", content);
    // High values are clamped, not rejected.
    let out = fx.call(&mut reg, "list_dir", json!({"max_entries": 10_000}));
    is_ok(&out).contains("max 500");

    // Subdirectory listing, absolute path inside workspace.
    let out = fx.call(&mut reg, "list_dir", json!({"path": "adir", "depth": 1}));
    let content = is_ok(&out);
    assert!(content.contains("entries in adir (depth 1, max 200):"));
    assert!(content.contains("  nested/"));
    assert!(content.contains("  a2.txt"));
    let abs = fx.workspace.join("adir").to_string_lossy().to_string();
    let out = fx.call(&mut reg, "list_dir", json!({"path": abs}));
    assert!(is_ok(&out).contains("entries in adir"));
    // Empty directory.
    fs::create_dir_all(fx.workspace.join("emptydir")).unwrap();
    let out = fx.call(&mut reg, "list_dir", json!({"path": "emptydir"}));
    let content = is_ok(&out);
    assert!(content.contains("entries in emptydir"));
    assert!(content.contains("(none)"));

    // Errors.
    is_error(&fx.call(&mut reg, "list_dir", json!({"depth": 0})), "depth");
    is_error(
        &fx.call(&mut reg, "list_dir", json!({"max_entries": 0})),
        "max_entries",
    );
    is_error(
        &fx.call(&mut reg, "list_dir", json!({"path": "a.txt"})),
        "not a directory",
    );
    is_error(
        &fx.call(&mut reg, "list_dir", json!({"path": "missing-dir"})),
        "cannot access",
    );
    is_error(
        &fx.call(&mut reg, "list_dir", json!({"path": ".kimi"})),
        "data directory",
    );
}

// --------------------------------------------------------------- search_files

#[test]
fn search_files_skips_binary_big_and_excluded_dirs_and_is_bounded() {
    let fx = Fixture::new();
    fx.write("src/a.txt", "Needle here\nnothing\nneedle again\n");
    fx.write("src/b.rs", "fn nothing() {}\n");
    fx.write("src/nested/c.md", "a NeEdLe inside\n");
    fx.write("target/needle.txt", "needle in target\n");
    fx.write("node_modules/needle.js", "needle\n");
    fx.write(".git/needle", "needle\n");
    fx.write(".kimi/history.txt", "needle in data dir\n");
    fx.write_bytes("src/binary.bin", b"needle\0binary\n");
    fx.write_bytes("src/latin1.txt", b"needle\xE9\n");
    fx.write(
        "src/big.txt",
        &format!("needle big\n{}", "x".repeat(1_048_600)),
    );
    let mut reg = fx.registry();

    let out = fx.call(&mut reg, "search_files", json!({"query": "needle"}));
    let content = is_ok(&out);
    assert_eq!(
        content.lines().collect::<Vec<_>>(),
        vec![
            "src/a.txt:1: Needle here",
            "src/a.txt:3: needle again",
            "src/nested/c.md:1: a NeEdLe inside",
        ],
        "unexpected result set: {}",
        content
    );
    for bad in [
        "target",
        "node_modules",
        ".git",
        ".kimi",
        "binary.bin",
        "latin1.txt",
        "big.txt",
        "b.rs",
    ] {
        assert!(!content.contains(bad), "search leaked {bad}: {content}");
    }
    // Case sensitivity.
    let out = fx.call(
        &mut reg,
        "search_files",
        json!({"query": "needle", "case_sensitive": true}),
    );
    assert_eq!(
        is_ok(&out).lines().collect::<Vec<_>>(),
        vec!["src/a.txt:3: needle again"]
    );
    let out = fx.call(
        &mut reg,
        "search_files",
        json!({"query": "Needle", "case_sensitive": true}),
    );
    assert_eq!(
        is_ok(&out).lines().collect::<Vec<_>>(),
        vec!["src/a.txt:1: Needle here"]
    );

    // Restricting to a file or subdirectory still reports workspace-relative paths.
    let out = fx.call(
        &mut reg,
        "search_files",
        json!({"query": "needle", "path": "src/a.txt"}),
    );
    assert_eq!(
        is_ok(&out).lines().collect::<Vec<_>>(),
        vec!["src/a.txt:1: Needle here", "src/a.txt:3: needle again"]
    );
    let out = fx.call(
        &mut reg,
        "search_files",
        json!({"query": "needle", "path": "src/nested"}),
    );
    assert_eq!(
        is_ok(&out).lines().collect::<Vec<_>>(),
        vec!["src/nested/c.md:1: a NeEdLe inside"]
    );

    // max_results cap with an explicit truncation footer.
    let out = fx.call(
        &mut reg,
        "search_files",
        json!({"query": "needle", "max_results": 1}),
    );
    let content = is_ok(&out);
    let lines: Vec<&str> = content.lines().collect();
    assert_eq!(lines[0], "src/a.txt:1: Needle here");
    assert!(lines[1].starts_with("[truncated:"), "{}", content);
    assert!(content.contains("max_results=1"), "{}", content);
    assert!(!content.contains("src/a.txt:3"));
    assert!(!content.contains("c.md"));
    // Values above 100 are clamped to the schema maximum, not rejected.
    let out = fx.call(
        &mut reg,
        "search_files",
        json!({"query": "needle", "max_results": 10000}),
    );
    assert_eq!(is_ok(&out).lines().count(), 3);

    // No matches is a successful, explicit message.
    let out = fx.call(
        &mut reg,
        "search_files",
        json!({"query": "zzzz-not-present"}),
    );
    let content = is_ok(&out);
    assert!(content.to_lowercase().contains("no matches"), "{}", content);
    assert!(content.contains("zzzz-not-present"));

    // Argument and path errors.
    is_error(
        &fx.call(&mut reg, "search_files", json!({"query": ""})),
        "must not be empty",
    );
    is_error(&fx.call(&mut reg, "search_files", json!({})), "query");
    is_error(
        &fx.call(
            &mut reg,
            "search_files",
            json!({"query": "needle", "max_results": 0}),
        ),
        "max_results",
    );
    is_error(
        &fx.call(
            &mut reg,
            "search_files",
            json!({"query": "needle", "case_sensitive": "no"}),
        ),
        "boolean",
    );
    is_error(
        &fx.call(
            &mut reg,
            "search_files",
            json!({"query": "needle", "path": "missing"}),
        ),
        "cannot access",
    );
    is_error(
        &fx.call(
            &mut reg,
            "search_files",
            json!({"query": "needle", "path": ".kimi"}),
        ),
        "data directory",
    );
}

#[test]
fn search_files_char_budget_is_enforced_and_reported() {
    let fx = Fixture::new();
    let many: String = (1..=100)
        .map(|i| format!("needle line {i:03} padding padding\n"))
        .collect();
    fx.write("many.txt", &many);
    let mut small_cfg = Config::default();
    small_cfg.harness.max_tool_result_chars = 50; // budget = 100 chars
    let mut reg = fx.registry_with(&small_cfg);

    let out = fx.call(&mut reg, "search_files", json!({"query": "needle"}));
    let content = is_ok(&out);
    assert!(content.contains("truncated"), "{}", content);
    assert!(content.contains("budget"), "{}", content);
    assert!(
        content.contains("many.txt:1: needle line 001"),
        "{}",
        content
    );
    assert!(!content.contains("needle line 100"), "{}", content);
    let result_lines = content
        .lines()
        .filter(|l| l.starts_with("many.txt:"))
        .count();
    assert!(result_lines >= 1 && result_lines <= 3, "{}", content);
    let body_chars: usize = content
        .lines()
        .filter(|l| l.starts_with("many.txt:"))
        .map(|l| l.chars().count())
        .sum::<usize>()
        + result_lines.saturating_sub(1);
    assert!(body_chars <= 100, "body_chars={body_chars}: {content}");
    assert!(content.chars().count() < 500, "{}", content);

    // A tiny budget still yields a bounded, informative result with a footer.
    let mut tiny_cfg = Config::default();
    tiny_cfg.harness.max_tool_result_chars = 1; // budget = 2 chars
    let mut tiny = fx.registry_with(&tiny_cfg);
    let out = fx.call(&mut tiny, "search_files", json!({"query": "needle"}));
    let content = is_ok(&out);
    assert!(content.contains("truncated"), "{}", content);
    assert!(content.contains("budget (2)"), "{}", content);
    assert!(content.chars().count() < 400, "{}", content);
}

// ------------------------------------------------------------------ run_shell

#[test]
fn shell_disabled_then_enabled_exit_codes_streams_and_cwd() {
    let fx = Fixture::new();
    let mut reg = fx.registry();
    let out = fx.call(&mut reg, "run_shell", json!({"command": "echo nope"}));
    is_error(
        &out,
        "Shell tool is disabled. Set harness.allow_shell = true",
    );
    reg.close();

    let mut cfg = fx.config.clone();
    cfg.harness.allow_shell = true;
    cfg.harness.shell_timeout_secs = 15;
    let mut reg = fx.registry_with(&cfg);

    #[cfg(windows)]
    let (ok_cmd, bad_cmd, both_cmd, cwd_cmd, env_cmd) = (
        "echo hello-shell",
        "exit 7",
        "echo out-line & echo err-line 1>&2",
        "echo marker> cwd_marker.txt",
        "echo inherited-%KIMI_TOOLS_INHERIT_TEST%",
    );
    #[cfg(unix)]
    let (ok_cmd, bad_cmd, both_cmd, cwd_cmd, env_cmd) = (
        "echo hello-shell",
        "exit 7",
        "printf 'out-line\\n'; printf 'err-line\\n' >&2",
        "printf marker > cwd_marker.txt",
        "printf 'inherited-%s\\n' \"$KIMI_TOOLS_INHERIT_TEST\"",
    );

    let out = fx.call(&mut reg, "run_shell", json!({"command": ok_cmd}));
    let content = is_ok(&out);
    assert!(content.contains("exit_code: 0"), "{}", content);
    assert!(content.contains("hello-shell"), "{}", content);
    assert!(content.contains("stdout:"), "{}", content);

    let out = fx.call(&mut reg, "run_shell", json!({"command": bad_cmd}));
    assert!(
        out.is_error,
        "non-zero exit must be an error: {}",
        out.content
    );
    assert!(out.content.contains("exit_code: 7"), "{}", out.content);

    let out = fx.call(&mut reg, "run_shell", json!({"command": both_cmd}));
    let content = is_ok(&out);
    assert!(content.contains("out-line"), "{}", content);
    assert!(content.contains("stderr:"), "{}", content);
    assert!(content.contains("err-line"), "{}", content);
    assert!(content.contains("exit_code: 0"), "{}", content);

    let out = fx.call(&mut reg, "run_shell", json!({"command": cwd_cmd}));
    is_ok(&out);
    assert!(
        fx.workspace.join("cwd_marker.txt").exists(),
        "command did not run in the workspace root"
    );

    // Environment inheritance.
    #[allow(unused_unsafe)]
    unsafe {
        std::env::set_var("KIMI_TOOLS_INHERIT_TEST", "env-value-42");
    }
    let out = fx.call(&mut reg, "run_shell", json!({"command": env_cmd}));
    #[allow(unused_unsafe)]
    unsafe {
        std::env::remove_var("KIMI_TOOLS_INHERIT_TEST");
    }
    let content = is_ok(&out);
    assert!(content.contains("inherited-env-value-42"), "{}", content);

    // Invalid arguments.
    is_error(&fx.call(&mut reg, "run_shell", json!({})), "command");
    is_error(
        &fx.call(
            &mut reg,
            "run_shell",
            json!({"command": "echo x", "timeout_secs": 0}),
        ),
        "timeout_secs",
    );
    is_error(
        &fx.call(
            &mut reg,
            "run_shell",
            json!({"command": "echo x", "timeout_secs": "fast"}),
        ),
        "integer",
    );
}

#[test]
fn shell_timeout_kills_the_process_tree_and_returns_promptly() {
    let fx = Fixture::new();
    let mut cfg = fx.config.clone();
    cfg.harness.allow_shell = true;
    cfg.harness.shell_timeout_secs = 1;
    let mut reg = fx.registry_with(&cfg);

    #[cfg(windows)]
    let slow = "ping -n 12 127.0.0.1";
    #[cfg(unix)]
    let slow = "sleep 10";

    // Request a longer timeout than configured: the configured minimum wins.
    let start = Instant::now();
    let out = fx.call(
        &mut reg,
        "run_shell",
        json!({"command": slow, "timeout_secs": 60}),
    );
    let elapsed = start.elapsed();
    assert!(out.is_error, "timeout must be an error: {}", out.content);
    assert!(out.content.contains("timed out"), "{}", out.content);
    assert!(out.content.contains("timeout_secs=1"), "{}", out.content);
    assert!(
        elapsed.as_secs() < 6,
        "timeout was not enforced promptly (took {elapsed:?}); process tree may still hold pipes"
    );
    // The registry still works after a timed-out command.
    let out = fx.call(
        &mut reg,
        "run_shell",
        json!({"command": "echo after-timeout"}),
    );
    assert!(is_ok(&out).contains("after-timeout"));
}

#[cfg(not(target_os = "macos"))]
#[test]
fn shell_output_is_bounded_with_marker() {
    let fx = Fixture::new();
    let mut cfg = fx.config.clone();
    cfg.harness.allow_shell = true;
    cfg.harness.shell_timeout_secs = 30;
    let mut reg = fx.registry_with(&cfg);

    #[cfg(windows)]
    let noisy = "for /L %i in (1,1,4500) do @echo 01234567890123456789012345678901234567890123456789012345678901234567890123456789";
    #[cfg(unix)]
    let noisy = "i=0; while [ $i -lt 4500 ]; do echo 01234567890123456789012345678901234567890123456789012345678901234567890123456789; i=$((i+1)); done";

    let out = fx.call(&mut reg, "run_shell", json!({"command": noisy}));
    let content = is_ok(&out);
    assert!(
        content.contains("exit_code: 0"),
        "{}",
        &content[..content.len().min(200)]
    );
    assert!(content.contains("output truncated"), "marker missing");
    assert!(content.contains("0123456789"));
    let chars = content.chars().count();
    assert!(
        chars > 250_000 && chars < 270_000,
        "bounded output should retain roughly 256K chars, got {chars}"
    );
}

// ------------------------------------------------------------- history tools

#[test]
fn history_search_and_read_use_the_store_with_bounds() {
    let fx = Fixture::new();
    let mut reg = fx.registry();
    let session = fx
        .store
        .create_session(
            &fx.workspace.to_string_lossy(),
            "history test",
            &Capsule::new("test history tools"),
            None,
        )
        .unwrap();
    let sid = session.id.clone();
    let needle1 = fx
        .store
        .append_history(
            &sid,
            "message",
            Some("user"),
            None,
            "the needle appears in this early line",
            &json!({}),
        )
        .unwrap();
    let long_content = format!(
        "START-MARKER {} needle MIDDLE {} END-MARKER",
        "a".repeat(900),
        "b".repeat(900)
    );
    assert!(long_content.chars().count() > 1_800);
    let needle2 = fx
        .store
        .append_history(
            &sid,
            "message",
            Some("assistant"),
            Some("kimi"),
            &long_content,
            &json!({}),
        )
        .unwrap();
    let _plain = fx
        .store
        .append_history(
            &sid,
            "tool",
            Some("tool"),
            Some("read_file"),
            "no relevant thing here",
            &json!({}),
        )
        .unwrap();
    for i in 0..6 {
        fx.store
            .append_history(
                &sid,
                "note",
                None,
                None,
                &format!("needle extra note {i}"),
                &json!({}),
            )
            .unwrap();
    }
    let call = |reg: &mut ToolRegistry, args: Value| {
        reg.execute("history_search", &args.to_string(), &sid)
    };

    // Default limit is 5 and every line uses the documented prefix format.
    let out = call(&mut reg, json!({"query": "needle"}));
    let content = is_ok(&out);
    assert_eq!(content.matches("[history #").count(), 5, "{}", content);
    assert!(content
        .lines()
        .all(|l| l.starts_with("[history #") && l.contains(" | ") && l.contains("] ")));

    // Explicit limit, role/name formatting (missing => '-').
    let out = call(&mut reg, json!({"query": "needle", "limit": 20}));
    let content = is_ok(&out);
    assert_eq!(content.matches("[history #").count(), 8, "{}", content);
    assert!(
        content.contains(&format!("[history #{} | message/user/-] ", needle1.seq)),
        "{}",
        content
    );
    assert!(
        content.contains(&format!(
            "[history #{} | message/assistant/kimi] ",
            needle2.seq
        )),
        "{}",
        content
    );
    assert!(
        content.contains("note/-/-] needle extra note 0"),
        "{}",
        content
    );

    // limit=1; limit above 20 clamps; max_chars is clamped to 200..=4000.
    let out = call(&mut reg, json!({"query": "needle", "limit": 1}));
    assert_eq!(is_ok(&out).matches("[history #").count(), 1);
    let out = call(&mut reg, json!({"query": "needle", "limit": 100}));
    assert_eq!(is_ok(&out).matches("[history #").count(), 8);
    let out = call(
        &mut reg,
        json!({"query": "needle", "limit": 20, "max_chars": 5}),
    );
    let content = is_ok(&out);
    let line = content
        .lines()
        .find(|l| l.contains("message/assistant/kimi"))
        .unwrap();
    // prefix is about 35 chars, clamped excerpt is 200 chars plus ellipses.
    assert!(
        line.chars().count() <= 260 && line.chars().count() >= 200,
        "clamped excerpt length {} in {}",
        line.chars().count(),
        line
    );
    let out = call(
        &mut reg,
        json!({"query": "needle", "limit": 20, "max_chars": 999_999}),
    );
    let content = is_ok(&out);
    let line = content
        .lines()
        .find(|l| l.contains("message/assistant/kimi"))
        .unwrap();
    assert!(line.chars().count() <= 4100, "{}", line.chars().count());

    // No matches is explicit and successful; empty query behaves the same.
    let out = call(&mut reg, json!({"query": "no-such-term-xyz"}));
    let content = is_ok(&out);
    assert!(content.to_lowercase().contains("no matches"), "{}", content);
    assert!(content.contains("no-such-term-xyz"));
    let out = call(&mut reg, json!({"query": ""}));
    is_ok(&out).to_lowercase().contains("no matches");

    // history_search argument errors.
    is_error(
        &call(&mut reg, json!({"query": "needle", "limit": 0})),
        "limit",
    );
    is_error(
        &call(&mut reg, json!({"query": "needle", "limit": -2})),
        "limit",
    );
    is_error(
        &call(&mut reg, json!({"query": "needle", "bogus": 1})),
        "unexpected argument",
    );
    is_error(&call(&mut reg, json!({})), "query");

    // --- history_read ---
    let read =
        |reg: &mut ToolRegistry, args: Value| reg.execute("history_read", &args.to_string(), &sid);

    let short = "the needle appears in this early line";
    let out = read(&mut reg, json!({"seq": needle1.seq}));
    let content = is_ok(&out);
    assert!(
        content.starts_with(&format!(
            "[history #{} | message/user/- | {} chars total]\n",
            needle1.seq,
            short.chars().count()
        )),
        "{}",
        content
    );
    assert!(content.ends_with(short), "{}", content);
    assert!(!content.contains("truncated"));

    // Default max_chars (1200 here) slices the long record and reports remaining.
    let total = long_content.chars().count();
    let out = read(&mut reg, json!({"seq": needle2.seq}));
    let content = is_ok(&out);
    assert!(content.starts_with(&format!(
        "[history #{} | message/assistant/kimi | {total} chars total]\n",
        needle2.seq
    )));
    assert!(content.contains("START-MARKER"));
    assert!(!content.contains("END-MARKER"));
    assert!(content.contains("chars remaining"), "{}", content);
    assert_eq!(next_offset(&content), Some(1200));

    // Continue from the reported offset with a larger max_chars.
    let out = read(
        &mut reg,
        json!({"seq": needle2.seq, "offset": 1200, "max_chars": 4000}),
    );
    let content = is_ok(&out);
    assert!(content.contains("END-MARKER"), "{}", content);
    assert!(!content.contains("START-MARKER"), "{}", content);
    assert!(!content.contains("chars remaining"), "{}", content);

    // Unicode-character slicing (not byte slicing), offset handling.
    let uni = "αβγδεζηθικ"; // 10 characters, 20 bytes
    let uni_entry = fx
        .store
        .append_history(&sid, "note", None, None, uni, &json!({}))
        .unwrap();
    let out = read(&mut reg, json!({"seq": uni_entry.seq, "offset": 2}));
    let content = is_ok(&out);
    assert!(content.starts_with(&format!(
        "[history #{} | note/-/- | 10 chars total]\n",
        uni_entry.seq
    )));
    assert!(content.contains("γδεζηθικ"), "{}", content);
    assert!(!content.contains("αβ"));
    let out = read(&mut reg, json!({"seq": uni_entry.seq, "offset": 9}));
    assert!(is_ok(&out).contains("κ"));

    // max_chars is clamped up to 200 for Unicode text: 300 'é' => 200 shown, 100 remaining.
    let big = "é".repeat(300);
    let big_entry = fx
        .store
        .append_history(&sid, "note", None, None, &big, &json!({}))
        .unwrap();
    let out = read(&mut reg, json!({"seq": big_entry.seq, "max_chars": 1}));
    let content = is_ok(&out);
    assert_eq!(content.matches('é').count(), 200, "{}", content);
    assert!(content.contains("100 chars remaining"), "{}", content);
    assert_eq!(next_offset(&content), Some(200));
    let out = read(
        &mut reg,
        json!({"seq": big_entry.seq, "offset": 250, "max_chars": 200}),
    );
    let content = is_ok(&out);
    assert_eq!(content.matches('é').count(), 50, "{}", content);
    assert!(!content.contains("chars remaining"), "{}", content);

    // Offset at or beyond total is handled explicitly, not by panicking.
    for offset in [300usize, 500] {
        let out = read(&mut reg, json!({"seq": big_entry.seq, "offset": offset}));
        let content = is_ok(&out);
        assert!(content.contains("at or beyond the end"), "{}", content);
        assert!(!content.contains('é'));
    }

    // Missing record is an error.
    is_error(&read(&mut reg, json!({"seq": 999_999})), "not found");
    is_error(&read(&mut reg, json!({"seq": -1})), ">= 0");
    is_error(&read(&mut reg, json!({"seq": "abc"})), "integer");
    is_error(&read(&mut reg, json!({})), "seq");
    is_error(
        &read(&mut reg, json!({"seq": needle1.seq, "offset": -1})),
        "offset",
    );
    is_error(
        &read(&mut reg, json!({"seq": needle1.seq, "bogus": 1})),
        "unexpected argument",
    );

    // Config default clamping: tiny value clamps up to 200, huge value clamps
    // down to 8000; explicit values are clamped the same way.
    let long_x = "x".repeat(8_500);
    let x_entry = fx
        .store
        .append_history(&sid, "note", None, None, &long_x, &json!({}))
        .unwrap();
    let mut high_cfg = Config::default();
    high_cfg.harness.max_history_excerpt_chars = 99_999;
    let mut high = fx.registry_with(&high_cfg);
    // Count only the body between the header line and an optional footer.
    let body_x_count = |content: &str| -> usize {
        content
            .split_once('\n')
            .map(|(_, rest)| {
                rest.lines()
                    .take_while(|l| !l.starts_with('['))
                    .map(|l| l.matches('x').count())
                    .sum()
            })
            .unwrap_or(0)
    };
    let out = high.execute(
        "history_read",
        &json!({"seq": x_entry.seq}).to_string(),
        &sid,
    );
    let content = is_ok(&out);
    assert_eq!(body_x_count(content), 8_000, "high clamp to 8000 failed");
    assert!(content.contains("500 chars remaining"), "{}", content);
    let out = high.execute(
        "history_read",
        &json!({"seq": x_entry.seq, "max_chars": 99_999}).to_string(),
        &sid,
    );
    let content = is_ok(&out);
    assert_eq!(body_x_count(content), 8_000);

    let mut low_cfg = Config::default();
    low_cfg.harness.max_history_excerpt_chars = 10;
    let mut low = fx.registry_with(&low_cfg);
    let out = low.execute(
        "history_read",
        &json!({"seq": big_entry.seq}).to_string(),
        &sid,
    );
    let content = is_ok(&out);
    assert_eq!(content.matches('é').count(), 200, "low clamp to 200 failed");
    assert!(content.contains("100 chars remaining"), "{}", content);
}

#[test]
fn filesystem_extended_and_host_tools() {
    let fx = Fixture::new();
    let mut reg = fx.registry();

    // make_dir + write_file + glob_files + move_file + delete_file
    let mk = fx.call(&mut reg, "make_dir", json!({"path": "nested/sub"}));
    assert!(is_ok(&mk).contains("created directory nested/sub"));

    fx.write("nested/sub/alpha.rs", "fn main() {}");
    fx.write("nested/beta.txt", "hello");

    let gl = fx.call(&mut reg, "glob_files", json!({"pattern": "**/*.rs"}));
    assert_eq!(is_ok(&gl).trim(), "nested/sub/alpha.rs");

    let mv = fx.call(
        &mut reg,
        "move_file",
        json!({"source": "nested/sub/alpha.rs", "destination": "moved/alpha.rs"}),
    );
    assert!(is_ok(&mv).contains("moved nested/sub/alpha.rs -> moved/alpha.rs"));
    assert_eq!(fx.read("moved/alpha.rs"), "fn main() {}");

    // Refuses deleting workspace root or non-empty dir without recursive=true
    let bad_root = fx.call(&mut reg, "delete_file", json!({"path": "."}));
    is_error(&bad_root, "workspace root");

    let bad_dir = fx.call(&mut reg, "delete_file", json!({"path": "moved"}));
    is_error(&bad_dir, "recursive=true");

    let ok_dir = fx.call(
        &mut reg,
        "delete_file",
        json!({"path": "moved", "recursive": true}),
    );
    assert!(is_ok(&ok_dir).contains("deleted directory moved"));

    // Dynamic host tool registration + override
    reg.register_host_tool(
        kimi_core::ToolSchema::new(
            "calculate",
            "Evaluate math",
            json!({"type": "object", "properties": {"expression": {"type": "string"}}, "required": ["expression"], "additionalProperties": false}),
        ),
        false,
    );
    reg.set_host_tool_executor(Some(Box::new(|name, args| {
        ToolOutcome::success(format!("host:{name}:{args}"))
    })));
    let out = fx.call(&mut reg, "calculate", json!({"expression": "2+2"}));
    assert_eq!(is_ok(&out), "host:calculate:{\"expression\":\"2+2\"}");

    reg.clear_host_tools();
    assert!(!reg.is_known("calculate"));
    assert!(reg.is_known("run_shell"));
}
