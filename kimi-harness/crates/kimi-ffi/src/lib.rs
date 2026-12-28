//! C ABI bridge exposing Kimi Harness (state capsule, prefix-cache-aware
//! append-only epochs, auto-compaction, SQLite FTS5 history, poison detection)
//! to Swift/iPadOS inside PocketLLM.
//!
//! Inference is supplied through an in-process callback (`KimiCompletionFn`),
//! so PocketLLM can invoke `LlamaBridge` (Metal + LCP KV cache reuse + Q4/Q8 KV)
//! or `MLXEngine` directly with zero HTTP overhead and real `cached_tokens`
//! accounting.

use std::cell::RefCell;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_void};
use std::path::Path;
use std::ptr;
use std::time::Instant;

thread_local! {
    static LAST_ERR: RefCell<CString> = RefCell::new(CString::default());
}

fn set_last_error(msg: impl Into<String>) {
    let clean = msg.into().replace('\0', " ");
    LAST_ERR.with(|cell| {
        *cell.borrow_mut() = CString::new(clean).unwrap_or_default();
    });
}

fn clear_last_error() {
    LAST_ERR.with(|cell| {
        *cell.borrow_mut() = CString::default();
    });
}

/// Returns the last error message recorded on this thread (e.g. when
/// `kimi_agent_create` returns NULL). Borrowed until the next FFI call.
#[no_mangle]
pub extern "C" fn kimi_agent_last_error() -> *const c_char {
    LAST_ERR.with(|cell| cell.borrow().as_ptr())
}

use kimi_core::prompt::{estimate_message_tokens, estimate_tokens};
use kimi_core::{
    ChatRequest, ChatResponse, Config, Event, HarnessConfig, RouteConfig, ToolCall, ToolSchema,
    Usage,
};
use kimi_engine::{Harness, LocalCompletionBackend, RunOptions};
use kimi_provider::{Attempt, Completion, ProviderError, ProviderEvent};
use kimi_tools::ToolOutcome;
use serde::Deserialize;
use serde_json::{json, Value};

/// Swift callback invoked once per model turn.
///
/// Must return a newly allocated NUL-terminated JSON string (freed by Rust via
/// `free_result_fn`, or copied immediately if `free_result_fn` is provided).
///
/// Input JSON (`request_json`):
/// ```json
/// {
///   "session_id": "...",
///   "run_id": "...",
///   "stream": true,
///   "temperature": 0.2,
///   "max_tokens": 2048,
///   "messages": [...],
///   "tools": [...]
/// }
/// ```
///
/// Output JSON returned by Swift:
/// ```json
/// {
///   "ok": true,
///   "content": "...",
///   "reasoning_content": null,
///   "tool_calls": [...],
///   "prompt_tokens": 1234,
///   "cached_tokens": 980,
///   "completion_tokens": 120,
///   "finish_reason": "stop",
///   "context_overflow": false,
///   "error": null
/// }
/// ```
pub type KimiCompletionFn = extern "C" fn(
    user_ctx: *mut c_void,
    request_json: *const c_char,
) -> *mut c_char;

/// Releases a string allocated by the Swift `KimiCompletionFn`.
pub type KimiFreeFn = extern "C" fn(ptr: *mut c_char);

/// Optional live event notification callback (invoked synchronously on the
/// runner thread with a serialized `Event` JSON string).
pub type KimiEventFn = extern "C" fn(user_ctx: *mut c_void, event_json: *const c_char);

/// Optional host tool execution callback (invoked synchronously on the runner
/// thread when the model calls any host-registered tool such as `run_shell`,
/// `run_code`, `web_search`, `read_url`, `http_request`, `calculate`, etc.).
///
/// # Safety contract
/// - `user_ctx` must remain valid for the lifetime of the `KimiAgentHandle` and
///   safe to access from the single-writer serialized agent runner queue.
/// - The returned pointer must either be null or point to a valid, NUL-terminated
///   UTF-8 JSON string (`{"content": "...", "is_error": false}`) allocated such
///   that `free_fn` can safely release it.
pub type KimiToolFn = extern "C" fn(
    user_ctx: *mut c_void,
    tool_name_utf8: *const c_char,
    args_json_utf8: *const c_char,
) -> *mut c_char;

#[derive(Deserialize)]
struct HostToolSpec {
    name: String,
    description: String,
    parameters: Value,
    #[serde(default)]
    side_effecting: bool,
}

#[derive(Deserialize)]
struct HostToolOutcomePayload {
    #[serde(default)]
    content: String,
    #[serde(default)]
    is_error: bool,
}

#[derive(Deserialize)]
struct CallbackResponse {
    #[serde(default = "default_true")]
    ok: bool,
    #[serde(default)]
    content: Option<String>,
    #[serde(default)]
    reasoning_content: Option<String>,
    #[serde(default)]
    tool_calls: Vec<ToolCall>,
    #[serde(default)]
    prompt_tokens: Option<u64>,
    #[serde(default)]
    cached_tokens: Option<u64>,
    #[serde(default)]
    completion_tokens: Option<u64>,
    #[serde(default)]
    finish_reason: Option<String>,
    #[serde(default)]
    context_overflow: bool,
    #[serde(default)]
    error: Option<String>,
}

fn default_true() -> bool {
    true
}

struct FfiBackend {
    route: RouteConfig,
    user_ctx: *mut c_void,
    completion_fn: KimiCompletionFn,
    free_fn: Option<KimiFreeFn>,
}

// Safety: Swift owns the context lifetime and serializes calls through the
// single-writer `KimiAgentHandle` queue.
unsafe impl Send for FfiBackend {}

impl LocalCompletionBackend for FfiBackend {
    fn complete(
        &mut self,
        request: &ChatRequest,
        stream: bool,
        run_id: &str,
        session_id: &str,
        on_event: &mut dyn FnMut(ProviderEvent),
    ) -> Result<Completion, ProviderError> {
        let started = Instant::now();
        let prompt_estimate = estimate_message_tokens(&request.messages, &request.tools);
        let mut context_chars = 0usize;
        for m in &request.messages {
            context_chars += serde_json::to_string(m).unwrap_or_default().chars().count();
        }
        for t in &request.tools {
            context_chars += serde_json::to_string(t).unwrap_or_default().chars().count();
        }

        on_event(ProviderEvent {
            kind: "route.selected".into(),
            route: self.route.name.clone(),
            data: json!({
                "model": self.route.model,
                "priority": self.route.priority,
                "stream": stream,
                "max_tokens": request.max_tokens.unwrap_or(self.route.max_output_tokens),
                "in_process": true,
            }),
        });

        let payload = json!({
            "session_id": session_id,
            "run_id": run_id,
            "stream": stream,
            "temperature": request.temperature,
            "max_tokens": request.max_tokens.unwrap_or(self.route.max_output_tokens),
            "messages": request.messages,
            "tools": request.tools,
        });
        let req_str = serde_json::to_string(&payload)
            .map_err(|e| ProviderError::Config(format!("failed to serialize request: {e}")))?;
        let c_req = CString::new(req_str)
            .map_err(|e| ProviderError::Config(format!("request contains NUL byte: {e}")))?;

        let raw_ptr = (self.completion_fn)(self.user_ctx, c_req.as_ptr());
        let duration_ms = started.elapsed().as_millis() as u64;
        if raw_ptr.is_null() {
            let attempt = Attempt {
                route: self.route.name.clone(),
                model: self.route.model.clone(),
                outcome: "provider_error".into(),
                http_status: None,
                error_type: Some("null_response".into()),
                error: Some("local engine returned null".into()),
                duration_ms,
            };
            return Err(ProviderError::AllFailed {
                message: "local engine returned null".into(),
                attempts: vec![attempt],
                http_status: None,
                error_type: Some("null_response".into()),
            });
        }

        let resp_str = unsafe { CStr::from_ptr(raw_ptr) }
            .to_string_lossy()
            .into_owned();
        if let Some(free) = self.free_fn {
            free(raw_ptr);
        }

        let parsed: CallbackResponse = serde_json::from_str(&resp_str).map_err(|e| {
            let attempt = Attempt {
                route: self.route.name.clone(),
                model: self.route.model.clone(),
                outcome: "protocol_error".into(),
                http_status: None,
                error_type: Some("invalid_callback_json".into()),
                error: Some(format!("invalid local engine JSON: {e}")),
                duration_ms,
            };
            ProviderError::AllFailed {
                message: format!("invalid local engine JSON: {e}"),
                attempts: vec![attempt],
                http_status: None,
                error_type: Some("invalid_callback_json".into()),
            }
        })?;

        if parsed.context_overflow {
            let msg = parsed
                .error
                .unwrap_or_else(|| "local context window exceeded".into());
            let attempt = Attempt {
                route: self.route.name.clone(),
                model: self.route.model.clone(),
                outcome: "provider_error".into(),
                http_status: Some(400),
                error_type: Some("context_length_exceeded".into()),
                error: Some(msg.clone()),
                duration_ms,
            };
            return Err(ProviderError::ContextLengthExceeded {
                message: msg,
                attempts: vec![attempt],
            });
        }

        if !parsed.ok {
            let msg = parsed
                .error
                .unwrap_or_else(|| "local engine generation failed".into());
            let attempt = Attempt {
                route: self.route.name.clone(),
                model: self.route.model.clone(),
                outcome: "provider_error".into(),
                http_status: None,
                error_type: Some("local_error".into()),
                error: Some(msg.clone()),
                duration_ms,
            };
            return Err(ProviderError::AllFailed {
                message: msg,
                attempts: vec![attempt],
                http_status: None,
                error_type: Some("local_error".into()),
            });
        }

        // Never fabricate missing provider fields; forward exactly what LlamaBridge
        // or MLXEngine measured (including LCP `cached_tokens`).
        let total_tokens = match (parsed.prompt_tokens, parsed.completion_tokens) {
            (Some(p), Some(c)) => Some(p.saturating_add(c)),
            _ => None,
        };
        let uncached_prompt_tokens = match (parsed.prompt_tokens, parsed.cached_tokens) {
            (Some(p), Some(c)) => Some(p.saturating_sub(c)),
            _ => None,
        };
        let usage = Usage {
            prompt_tokens: parsed.prompt_tokens,
            completion_tokens: parsed.completion_tokens,
            total_tokens,
            cached_tokens: parsed.cached_tokens,
            cache_creation_tokens: None,
            uncached_prompt_tokens,
        };
        let raw_usage = Some(json!({
            "prompt_tokens": parsed.prompt_tokens,
            "completion_tokens": parsed.completion_tokens,
            "cached_tokens": parsed.cached_tokens,
            "uncached_prompt_tokens": uncached_prompt_tokens,
            "local_estimate": prompt_estimate,
            "response_estimate": parsed.content.as_deref().map(estimate_tokens).unwrap_or(0),
        }));

        let attempt = Attempt {
            route: self.route.name.clone(),
            model: self.route.model.clone(),
            outcome: "success".into(),
            http_status: None,
            error_type: None,
            error: None,
            duration_ms,
        };

        Ok(Completion {
            response: ChatResponse {
                content: parsed.content,
                reasoning_content: parsed.reasoning_content,
                tool_calls: parsed.tool_calls,
                finish_reason: parsed.finish_reason,
                model: Some(self.route.model.clone()),
                usage,
                raw_usage,
            },
            route: self.route.clone(),
            attempts: vec![attempt],
            prompt_estimate,
            context_chars,
        })
    }
}

pub struct KimiAgentHandle {
    harness: Harness,
    user_ctx: *mut c_void,
    free_fn: Option<KimiFreeFn>,
}

fn ok_json(value: Value) -> *mut c_char {
    to_c_string(json!({ "ok": true, "data": value }).to_string())
}

fn err_json(msg: impl Into<String>) -> *mut c_char {
    to_c_string(json!({ "ok": false, "error": msg.into() }).to_string())
}

fn to_c_string(s: String) -> *mut c_char {
    CString::new(s.replace('\0', ""))
        .unwrap_or_else(|_| CString::new("{\"ok\":false,\"error\":\"c_string\"}").unwrap())
        .into_raw()
}

unsafe fn read_opt_str(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    let s = CStr::from_ptr(ptr).to_string_lossy().into_owned();
    if s.is_empty() {
        None
    } else {
        Some(s)
    }
}

fn make_local_config(
    model_name: &str,
    max_context_tokens: usize,
    reserve_output_tokens: usize,
    max_tool_result_chars: usize,
    recent_turns: usize,
    auto_compact_pct: u8,
) -> Config {
    let ctx = max_context_tokens.max(1024);
    let unlimited = reserve_output_tokens == 0;
    let reserve = if unlimited {
        256
    } else {
        reserve_output_tokens.clamp(256, ctx / 2)
    };
    let max_out = if unlimited {
        ctx.min(u32::MAX as usize) as u32
    } else {
        reserve as u32
    };
    let route = RouteConfig {
        name: "on-device".into(),
        base_url: "local://pocketllm".into(),
        model: model_name.to_string(),
        api_key_env: None,
        api_key: None,
        enabled: true,
        priority: 1,
        context_window: ctx,
        max_output_tokens: max_out,
        headers: Default::default(),
        quota: Default::default(),
        extra_body: Default::default(),
    };
    Config {
        harness: HarnessConfig {
            workspace: ".".into(),
            data_dir: ".kimi".into(),
            max_turns: 12,
            max_context_tokens: ctx,
            reserve_output_tokens: reserve,
            max_output_tokens: max_out,
            max_tool_result_chars: max_tool_result_chars.clamp(512, 16_000),
            max_history_excerpt_chars: 1_000,
            recent_turns: recent_turns.clamp(1, 12),
            max_working_items: 12,
            allow_shell: false,
            shell_timeout_secs: 30,
            tool_timeout_secs: 30,
            stream: true,
            auto_compact_pct: auto_compact_pct.clamp(40, 95),
            auto_salvage: true,
            poison_loop_threshold: 3,
            temperature: Some(0.2),
        },
        verification: Default::default(),
        routes: vec![route],
        mcp_servers: Default::default(),
    }
}

/// Create an embedded Kimi Harness handle wired to PocketLLM's in-process engine.
#[no_mangle]
pub unsafe extern "C" fn kimi_agent_create(
    workspace_path: *const c_char,
    data_dir_path: *const c_char,
    model_name: *const c_char,
    max_context_tokens: u32,
    reserve_output_tokens: u32,
    max_tool_result_chars: u32,
    recent_turns: u32,
    auto_compact_pct: u8,
    user_ctx: *mut c_void,
    completion_fn: KimiCompletionFn,
    free_fn: Option<KimiFreeFn>,
    event_fn: Option<KimiEventFn>,
) -> *mut KimiAgentHandle {
    clear_last_error();
    let Some(workspace) = read_opt_str(workspace_path) else {
        set_last_error("workspace_path is null or empty");
        return ptr::null_mut();
    };
    let data_dir = read_opt_str(data_dir_path).unwrap_or_else(|| format!("{workspace}/.kimi"));
    let model = read_opt_str(model_name).unwrap_or_else(|| "local-model".into());

    let mut cfg = make_local_config(
        &model,
        max_context_tokens as usize,
        reserve_output_tokens as usize,
        max_tool_result_chars as usize,
        recent_turns as usize,
        auto_compact_pct,
    );
    cfg.harness.data_dir = data_dir;
    let route = cfg.routes[0].clone();

    let mut harness = match Harness::from_config(cfg, Path::new(&workspace), None) {
        Ok(h) => h,
        Err(e) => {
            set_last_error(format!("Harness::from_config failed: {e}"));
            return ptr::null_mut();
        }
    };
    harness.set_local_backend(Some(Box::new(FfiBackend {
        route,
        user_ctx,
        completion_fn,
        free_fn,
    })));
    if let Some(cb) = event_fn {
        struct SendCtx(*mut c_void);
        unsafe impl Send for SendCtx {}
        let ctx_wrap = SendCtx(user_ctx);
        harness.set_event_sink(Box::new(move |ev: Event| {
            let _ = &ctx_wrap;
            if let Ok(s) = serde_json::to_string(&ev) {
                if let Ok(cs) = CString::new(s.replace('\0', "")) {
                    cb(ctx_wrap.0, cs.as_ptr());
                }
            }
        }));
    }

    Box::into_raw(Box::new(KimiAgentHandle {
        harness,
        user_ctx,
        free_fn,
    }))
}

/// Register (or replace) host-implemented tools on this agent handle.
///
/// `tools_json_utf8` is a JSON array of objects:
/// `[{"name": "...", "description": "...", "parameters": {...}, "side_effecting": true}]`
/// `disabled_builtins_json_utf8` (nullable) is a JSON array of built-in tool
/// names to hide from the model (e.g. when toggled off in the UI).
#[no_mangle]
pub unsafe extern "C" fn kimi_agent_register_host_tools(
    handle: *mut KimiAgentHandle,
    tools_json_utf8: *const c_char,
    disabled_builtins_json_utf8: *const c_char,
    tool_fn: Option<KimiToolFn>,
) -> *mut c_char {
    let Some(h) = handle.as_mut() else {
        return err_json("null handle");
    };
    let tools_str = read_opt_str(tools_json_utf8).unwrap_or_else(|| "[]".into());
    let specs: Vec<HostToolSpec> = match serde_json::from_str(&tools_str) {
        Ok(v) => v,
        Err(e) => return err_json(format!("invalid host tools JSON: {e}")),
    };
    let disabled: Vec<String> = match read_opt_str(disabled_builtins_json_utf8) {
        Some(s) => match serde_json::from_str(&s) {
            Ok(v) => v,
            Err(e) => return err_json(format!("invalid disabled_builtins JSON: {e}")),
        },
        None => Vec::new(),
    };

    h.harness.tools.clear_host_tools();
    for name in &disabled {
        h.harness.tools.unregister_tool(name);
    }

    let mut registered: Vec<String> = Vec::new();
    for spec in specs {
        let name = spec.name.clone();
        if name.is_empty() || name == "update_state" {
            continue;
        }
        let schema = ToolSchema::new(spec.name, spec.description, spec.parameters);
        h.harness
            .tools
            .register_host_tool(schema, spec.side_effecting);
        registered.push(name);
    }

    if let Some(cb) = tool_fn {
        // Safety: The caller guarantees `user_ctx` outlives `KimiAgentHandle`
        // and all calls are serialized on the host's single-writer agent queue
        // (same ownership contract as `FfiBackend`).
        struct SendCtx(*mut c_void);
        unsafe impl Send for SendCtx {}
        let ctx_wrap = SendCtx(h.user_ctx);
        let free_fn = h.free_fn;
        h.harness
            .tools
            .set_host_tool_executor(Some(Box::new(move |name: &str, args_json: &str| {
                let _ = &ctx_wrap;
                let Ok(c_name) = CString::new(name.replace('\0', "")) else {
                    return ToolOutcome::error("invalid tool name");
                };
                let Ok(c_args) = CString::new(args_json.replace('\0', "")) else {
                    return ToolOutcome::error("invalid tool args");
                };
                let raw = cb(ctx_wrap.0, c_name.as_ptr(), c_args.as_ptr());
                if raw.is_null() {
                    return ToolOutcome::error(format!("host tool '{name}' returned null"));
                }
                // Safety: `KimiToolFn` contract requires a NUL-terminated C string.
                let text = unsafe { CStr::from_ptr(raw) }.to_string_lossy().into_owned();
                if let Some(free) = free_fn {
                    free(raw);
                }
                match serde_json::from_str::<HostToolOutcomePayload>(&text) {
                    Ok(payload) => ToolOutcome {
                        content: payload.content,
                        is_error: payload.is_error,
                    },
                    Err(_) => ToolOutcome::success(text),
                }
            })));
    } else {
        h.harness.tools.set_host_tool_executor(None);
    }

    ok_json(json!({
        "registered": registered,
        "all_tools": h.harness.tools.tool_names(),
    }))
}

/// Update the active model label or context budget on an existing handle.
#[no_mangle]
pub unsafe extern "C" fn kimi_agent_update_limits(
    handle: *mut KimiAgentHandle,
    max_context_tokens: u32,
    reserve_output_tokens: u32,
    auto_compact_pct: u8,
) -> *mut c_char {
    let Some(h) = handle.as_mut() else {
        return err_json("null handle");
    };
    let ctx = (max_context_tokens as usize).max(1024);
    let unlimited = reserve_output_tokens == 0;
    let reserve = if unlimited {
        256
    } else {
        (reserve_output_tokens as usize).clamp(256, ctx / 2)
    };
    let max_out = if unlimited {
        ctx.min(u32::MAX as usize) as u32
    } else {
        reserve as u32
    };
    h.harness.config.harness.max_context_tokens = ctx;
    h.harness.config.harness.reserve_output_tokens = reserve;
    h.harness.config.harness.max_output_tokens = max_out;
    h.harness.config.harness.auto_compact_pct = auto_compact_pct.clamp(40, 95);
    if let Some(route) = h.harness.config.routes.first_mut() {
        route.context_window = ctx;
        route.max_output_tokens = max_out;
    }
    ok_json(json!({
        "max_context_tokens": ctx,
        "reserve_output_tokens": reserve,
        "auto_compact_pct": h.harness.config.harness.auto_compact_pct,
    }))
}

/// Create a new session and run `task`.
#[no_mangle]
pub unsafe extern "C" fn kimi_agent_run_task(
    handle: *mut KimiAgentHandle,
    task_utf8: *const c_char,
    max_turns: u32,
) -> *mut c_char {
    let Some(h) = handle.as_mut() else {
        return err_json("null handle");
    };
    let Some(task) = read_opt_str(task_utf8) else {
        return err_json("task must not be empty");
    };
    let opts = RunOptions {
        max_turns: if max_turns > 0 { Some(max_turns) } else { None },
        route: Some("on-device".into()),
        stream: Some(true),
        auto_salvage: true,
    };
    match h.harness.run(None, Some(&task), &opts) {
        Ok(outcome) => ok_json(serde_json::to_value(outcome).unwrap_or(Value::Null)),
        Err(e) => err_json(e.to_string()),
    }
}

/// Resume an existing session (optionally appending a follow-up prompt).
#[no_mangle]
pub unsafe extern "C" fn kimi_agent_resume(
    handle: *mut KimiAgentHandle,
    session_id_utf8: *const c_char,
    prompt_utf8: *const c_char,
    max_turns: u32,
) -> *mut c_char {
    let Some(h) = handle.as_mut() else {
        return err_json("null handle");
    };
    let Some(sid) = read_opt_str(session_id_utf8) else {
        return err_json("session_id must not be empty");
    };
    let prompt = read_opt_str(prompt_utf8);
    let opts = RunOptions {
        max_turns: if max_turns > 0 { Some(max_turns) } else { None },
        route: Some("on-device".into()),
        stream: Some(true),
        auto_salvage: true,
    };
    match h.harness.run(Some(&sid), prompt.as_deref(), &opts) {
        Ok(outcome) => ok_json(serde_json::to_value(outcome).unwrap_or(Value::Null)),
        Err(e) => err_json(e.to_string()),
    }
}

/// Force an immediate epoch rollover (e.g. manual Compact Now or iOS memory warning).
#[no_mangle]
pub unsafe extern "C" fn kimi_agent_compact_now(
    handle: *mut KimiAgentHandle,
    session_id_utf8: *const c_char,
    reason_utf8: *const c_char,
) -> *mut c_char {
    let Some(h) = handle.as_mut() else {
        return err_json("null handle");
    };
    let Some(sid) = read_opt_str(session_id_utf8) else {
        return err_json("session_id must not be empty");
    };
    let reason = read_opt_str(reason_utf8).unwrap_or_else(|| "manual".into());
    match h.harness.compact_session(&sid, &reason) {
        Ok(epoch) => ok_json(json!({ "session_id": sid, "epoch": epoch, "reason": reason })),
        Err(e) => err_json(e.to_string()),
    }
}

/// Return live capsule, epoch, estimate, and honest KV cache hit metrics.
#[no_mangle]
pub unsafe extern "C" fn kimi_agent_get_status(
    handle: *mut KimiAgentHandle,
    session_id_utf8: *const c_char,
) -> *mut c_char {
    let Some(h) = handle.as_ref() else {
        return err_json("null handle");
    };
    let Some(sid) = read_opt_str(session_id_utf8) else {
        return err_json("session_id must not be empty");
    };
    match h.harness.cache_summary(&sid) {
        Ok(summary) => ok_json(summary),
        Err(e) => err_json(e.to_string()),
    }
}

/// List recent sessions in the embedded SQLite store.
#[no_mangle]
pub unsafe extern "C" fn kimi_agent_list_sessions(handle: *mut KimiAgentHandle) -> *mut c_char {
    let Some(h) = handle.as_ref() else {
        return err_json("null handle");
    };
    match h.harness.store.list_sessions(50) {
        Ok(sessions) => {
            let items: Vec<Value> = sessions
                .into_iter()
                .map(|s| {
                    json!({
                        "id": s.id,
                        "title": s.title,
                        "status": s.status.as_str(),
                        "epoch": s.epoch,
                        "capsule_revision": s.capsule_revision,
                        "updated_at": s.updated_at,
                    })
                })
                .collect();
            ok_json(Value::Array(items))
        }
        Err(e) => err_json(e.to_string()),
    }
}

/// Bounded full-text history search (SQLite FTS5 with LIKE fallback).
#[no_mangle]
pub unsafe extern "C" fn kimi_agent_search_history(
    handle: *mut KimiAgentHandle,
    session_id_utf8: *const c_char,
    query_utf8: *const c_char,
    limit: u32,
) -> *mut c_char {
    let Some(h) = handle.as_ref() else {
        return err_json("null handle");
    };
    let Some(sid) = read_opt_str(session_id_utf8) else {
        return err_json("session_id must not be empty");
    };
    let Some(query) = read_opt_str(query_utf8) else {
        return err_json("query must not be empty");
    };
    let lim = (limit as usize).clamp(1, 20);
    match h.harness.store.search_history(&sid, &query, lim, 600) {
        Ok(hits) => ok_json(serde_json::to_value(hits).unwrap_or(Value::Null)),
        Err(e) => err_json(e.to_string()),
    }
}

#[no_mangle]
pub unsafe extern "C" fn kimi_agent_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

#[no_mangle]
pub unsafe extern "C" fn kimi_agent_destroy(handle: *mut KimiAgentHandle) {
    if !handle.is_null() {
        let _ = Box::from_raw(handle);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    static CALLS: AtomicUsize = AtomicUsize::new(0);

    extern "C" fn fake_complete(
        _ctx: *mut c_void,
        req_json: *const c_char,
    ) -> *mut c_char {
        let n = CALLS.fetch_add(1, Ordering::SeqCst);
        let req: Value = serde_json::from_str(
            unsafe { CStr::from_ptr(req_json) }.to_str().unwrap_or("{}"),
        )
        .unwrap();
        let has_tools = req
            .get("tools")
            .and_then(|v| v.as_array())
            .map(|a| !a.is_empty())
            .unwrap_or(false);
        assert!(has_tools);
        let reply = if n == 0 {
            json!({
                "ok": true,
                "content": null,
                "tool_calls": [{
                    "id": "call_1",
                    "type": "function",
                    "function": {
                        "name": "update_state",
                        "arguments": "{\"progress\":\"1/1\",\"current_step\":\"done\",\"next_step\":\"reply\"}"
                    }
                }],
                "prompt_tokens": 500,
                "cached_tokens": 0,
                "completion_tokens": 40,
                "finish_reason": "tool_calls"
            })
        } else {
            json!({
                "ok": true,
                "content": "All set on iPad!",
                "tool_calls": [],
                "prompt_tokens": 580,
                "cached_tokens": 480,
                "completion_tokens": 12,
                "finish_reason": "stop"
            })
        };
        CString::new(reply.to_string()).unwrap().into_raw()
    }

    extern "C" fn fake_free(ptr: *mut c_char) {
        if !ptr.is_null() {
            unsafe {
                let _ = CString::from_raw(ptr);
            }
        }
    }

    #[test]
    fn ffi_round_trip_tracks_cache_and_compacts() {
        CALLS.store(0, Ordering::SeqCst);
        let dir = std::env::temp_dir().join(format!("kimi_ffi_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let data = dir.join(".kimi");
        let c_ws = CString::new(dir.to_string_lossy().as_ref()).unwrap();
        let c_data = CString::new(data.to_string_lossy().as_ref()).unwrap();
        let c_model = CString::new("Qwen4-35B-A3B").unwrap();
        let c_task = CString::new("Test cache-aware loop").unwrap();

        unsafe {
            let h = kimi_agent_create(
                c_ws.as_ptr(),
                c_data.as_ptr(),
                c_model.as_ptr(),
                49152,
                2048,
                3000,
                4,
                75,
                ptr::null_mut(),
                fake_complete,
                Some(fake_free),
                None,
            );
            assert!(!h.is_null());

            let raw_run = kimi_agent_run_task(h, c_task.as_ptr(), 4);
            let run_val: Value =
                serde_json::from_str(&CStr::from_ptr(raw_run).to_string_lossy()).unwrap();
            kimi_agent_free_string(raw_run);
            assert_eq!(run_val["ok"], true, "{run_val}");
            assert_eq!(run_val["data"]["status"], "completed");
            let sid = run_val["data"]["session_id"].as_str().unwrap();
            let c_sid = CString::new(sid).unwrap();

            let raw_status = kimi_agent_get_status(h, c_sid.as_ptr());
            let status_val: Value =
                serde_json::from_str(&CStr::from_ptr(raw_status).to_string_lossy()).unwrap();
            kimi_agent_free_string(raw_status);
            assert_eq!(status_val["ok"], true);
            assert_eq!(status_val["data"]["epoch"], 1);
            assert_eq!(status_val["data"]["usage"]["cached_tokens"], 480);
            assert_eq!(status_val["data"]["usage"]["prompt_tokens"], 1080);

            let c_reason = CString::new("memory_warning").unwrap();
            let raw_compact = kimi_agent_compact_now(h, c_sid.as_ptr(), c_reason.as_ptr());
            let compact_val: Value =
                serde_json::from_str(&CStr::from_ptr(raw_compact).to_string_lossy()).unwrap();
            kimi_agent_free_string(raw_compact);
            assert_eq!(compact_val["ok"], true);
            assert_eq!(compact_val["data"]["epoch"], 2);

            kimi_agent_destroy(h);
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    extern "C" fn fake_host_tool(
        _ctx: *mut c_void,
        name_ptr: *const c_char,
        args_ptr: *const c_char,
    ) -> *mut c_char {
        let name = unsafe { CStr::from_ptr(name_ptr) }.to_string_lossy();
        let args = unsafe { CStr::from_ptr(args_ptr) }.to_string_lossy();
        let out = json!({
            "content": format!("ran {name} with {args}"),
            "is_error": false
        });
        CString::new(out.to_string()).unwrap().into_raw()
    }

    #[test]
    fn ffi_registers_and_executes_host_tools() {
        let dir = std::env::temp_dir().join(format!("kimi_ffi_host_tools_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let data = dir.join(".kimi");
        let c_ws = CString::new(dir.to_string_lossy().as_ref()).unwrap();
        let c_data = CString::new(data.to_string_lossy().as_ref()).unwrap();
        let c_model = CString::new("Qwen4-35B-A3B").unwrap();
        let tools_json = json!([
            {
                "name": "run_shell",
                "description": "Kernarium Linux / POSIX shell",
                "parameters": {
                    "type": "object",
                    "properties": {"command": {"type": "string"}},
                    "required": ["command"],
                    "additionalProperties": false
                },
                "side_effecting": true
            },
            {
                "name": "web_search",
                "description": "Search the web",
                "parameters": {
                    "type": "object",
                    "properties": {"query": {"type": "string"}},
                    "required": ["query"],
                    "additionalProperties": false
                },
                "side_effecting": false
            }
        ])
        .to_string();
        let c_tools = CString::new(tools_json).unwrap();

        unsafe {
            let h = kimi_agent_create(
                c_ws.as_ptr(),
                c_data.as_ptr(),
                c_model.as_ptr(),
                16384,
                0,
                3000,
                4,
                75,
                ptr::null_mut(),
                fake_complete,
                Some(fake_free),
                None,
            );
            assert!(!h.is_null());

            let raw = kimi_agent_register_host_tools(
                h,
                c_tools.as_ptr(),
                ptr::null(),
                Some(fake_host_tool),
            );
            let reg_val: Value =
                serde_json::from_str(&CStr::from_ptr(raw).to_string_lossy()).unwrap();
            kimi_agent_free_string(raw);
            assert_eq!(reg_val["ok"], true, "{reg_val}");

            let outcome = (*h)
                .harness
                .tools
                .execute("run_shell", "{\"command\":\"uname -a\"}", "s1");
            assert!(!outcome.is_error);
            assert!(outcome.content.contains("ran run_shell"));

            kimi_agent_destroy(h);
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}
