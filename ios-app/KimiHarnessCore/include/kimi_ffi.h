#ifndef KIMI_FFI_H
#define KIMI_FFI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct KimiAgentHandle KimiAgentHandle;

typedef char *(*KimiCompletionFn)(void *user_ctx, const char *request_json);
typedef void (*KimiFreeFn)(char *ptr);
typedef void (*KimiEventFn)(void *user_ctx, const char *event_json);
typedef char *(*KimiToolFn)(void *user_ctx, const char *tool_name_utf8, const char *args_json_utf8);

KimiAgentHandle *kimi_agent_create(
    const char *workspace_path,
    const char *data_dir_path,
    const char *model_name,
    uint32_t max_context_tokens,
    uint32_t reserve_output_tokens,
    uint32_t max_tool_result_chars,
    uint32_t recent_turns,
    uint8_t auto_compact_pct,
    void *user_ctx,
    KimiCompletionFn completion_fn,
    KimiFreeFn free_fn,
    KimiEventFn event_fn
);

char *kimi_agent_register_host_tools(
    KimiAgentHandle *handle,
    const char *tools_json_utf8,
    const char *disabled_builtins_json_utf8,
    KimiToolFn tool_fn
);

char *kimi_agent_update_limits(
    KimiAgentHandle *handle,
    uint32_t max_context_tokens,
    uint32_t reserve_output_tokens,
    uint8_t auto_compact_pct
);

char *kimi_agent_run_task(
    KimiAgentHandle *handle,
    const char *task_utf8,
    uint32_t max_turns
);

char *kimi_agent_resume(
    KimiAgentHandle *handle,
    const char *session_id_utf8,
    const char *prompt_utf8,
    uint32_t max_turns
);

char *kimi_agent_compact_now(
    KimiAgentHandle *handle,
    const char *session_id_utf8,
    const char *reason_utf8
);

char *kimi_agent_get_status(
    KimiAgentHandle *handle,
    const char *session_id_utf8
);

char *kimi_agent_list_sessions(KimiAgentHandle *handle);

char *kimi_agent_search_history(
    KimiAgentHandle *handle,
    const char *session_id_utf8,
    const char *query_utf8,
    uint32_t limit
);

const char *kimi_agent_last_error(void);
void kimi_agent_free_string(char *ptr);
void kimi_agent_destroy(KimiAgentHandle *handle);

#ifdef __cplusplus
}
#endif

#endif /* KIMI_FFI_H */
