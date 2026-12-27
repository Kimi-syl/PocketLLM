// SPDX-License-Identifier: GPL-2.0-or-later
//
// Binary-compatible C ABI declarations for Kimi-syl/Kernarium's dynamically
// loaded Linux 6.18 UML runtime framework (`KRuntime_6_18_4K.framework`,
// Runtime API v65, entry symbol `kernarium_runtime_get_api_v28`).
//
// Loaded via dlopen() at runtime when KRuntime_6_18_4K.framework is embedded
// in the app bundle, keeping PocketLLM's base iOS 17 target decoupled from
// Kernarium's optional iOS 26 / Metal 4 runtime framework.

#ifndef POCKETLLM_KERNARIUM_RUNTIME_API_H
#define POCKETLLM_KERNARIUM_RUNTIME_API_H

#include <stddef.h>
#include <stdint.h>

#define POCKET_KERNARIUM_API_VERSION 65U

#ifdef __cplusplus
extern "C" {
#endif

enum {
    POCKET_KERNARIUM_GUEST_LINUX = 0,
    POCKET_KERNARIUM_GUEST_ANDROID = 1,
    POCKET_KERNARIUM_GUEST_LINUX_X86_64 = 2,
};

enum {
    POCKET_KERNARIUM_ENGINE_UNSTATED = 0,
    POCKET_KERNARIUM_ENGINE_JIT = 1,
    POCKET_KERNARIUM_ENGINE_GADGETS = 2,
};

typedef struct pocket_kernarium_boot {
    uint32_t struct_size;
    uint32_t width;
    uint32_t height;
    uint32_t dots_per_inch;
    uint32_t guest_memory_mib;
    uint32_t guest_processor_count;
    uint32_t android_boot_mode;
    uint32_t auto_resize_guest;
    const char *rootfs_path;
    const char *overlay_path;
    const char *android_data_disk_path;
    const char *android_release_path;
    uint32_t android_data_gib;
    uint32_t gpu_budget_application_mib;
    uint32_t gpu_budget_engine_mib;
    uint32_t gpu_budget_headroom_mib;
    const char *android_adb_public_key;
    const char *android_time_zone;
    const char *session_record_path;
    uint32_t use_jit;
    uint32_t android_host_features;
    uint32_t android_camera_mode;
    const char *android_camera_calibration_path;
    const char *android_serial_number;
    const char *android_ethernet_mac;
    uint32_t android_aot_disabled;
    uint32_t android_root;
    uint32_t android_safe_mode;
    const char *android_display_edges;
    uint32_t stylus;
    const char *image_path;
    const char *image_init;
    const char *data_disk_path;
    uint32_t data_gib;
    const char *seed_path;
    uint32_t data_layout;
} pocket_kernarium_boot;

typedef struct pocket_kernarium_settle {
    uint32_t struct_size;
    uint32_t reserved;
    uint32_t guest_storage;
    uint32_t guest_suspension;
} pocket_kernarium_settle;

typedef struct pocket_kernarium_statistics {
    uint32_t struct_size;
    uint32_t processor_count;
    uint32_t boot_index;
    int32_t display_active;
    uint64_t timestamp_ns;
    uint64_t processor_time_ns;
    uint64_t presented_frames;
    uint64_t offered_frames;
    uint64_t memory_bytes;
    uint64_t memory_held_bytes;
    uint64_t gpu_memory_refusals;
    uint64_t gpu_memory_budget_bytes;
    uint64_t gpu_memory_used_bytes;
    uint32_t display_refresh_hz;
    uint32_t reserved;
} pocket_kernarium_statistics;

typedef struct pocket_kernarium_guest_memory {
    uint32_t struct_size;
    uint32_t reserved;
    uint64_t total_bytes;
    uint64_t available_bytes;
} pocket_kernarium_guest_memory;

typedef void (*pocket_kernarium_console_cb)(
    void *context,
    const void *buffer,
    size_t length
);

typedef int (*pocket_kernarium_run_fn)(void *metal_view, const pocket_kernarium_boot *boot);
typedef void (*pocket_kernarium_stop_fn)(void);
typedef int (*pocket_kernarium_sync_fn)(pocket_kernarium_settle *settle);
typedef int (*pocket_kernarium_quiesce_fn)(pocket_kernarium_settle *settle);
typedef void (*pocket_kernarium_resume_fn)(void);
typedef void (*pocket_kernarium_set_console_cb_fn)(pocket_kernarium_console_cb cb, void *context);
typedef int (*pocket_kernarium_send_console_fn)(const void *buffer, size_t length);
typedef int (*pocket_kernarium_set_int_fn)(int value);
typedef int (*pocket_kernarium_read_stats_fn)(pocket_kernarium_statistics *stats);
typedef int (*pocket_kernarium_read_mem_fn)(pocket_kernarium_guest_memory *mem);

// Exact ABI v65 function table layout matching Kimi-syl/Kernarium
// `Kernarium/Runtime/KernariumRuntime.h`. Unused GUI/Android slots are typed
// as `void *` so struct offsets stay identical.
typedef struct pocket_kernarium_api {
    uint32_t abi_version;
    uint32_t struct_size;
    uint32_t guest_page_size;
    uint32_t guest_flavor;
    pocket_kernarium_run_fn run;
    pocket_kernarium_stop_fn request_stop;
    pocket_kernarium_sync_fn sync;
    pocket_kernarium_quiesce_fn quiesce;
    pocket_kernarium_resume_fn resume;
    void *send_touch;
    void *send_key;
    pocket_kernarium_set_console_cb_fn set_console_output_callback;
    pocket_kernarium_send_console_fn send_console_input;
    pocket_kernarium_set_int_fn set_gpu_hold;
    void *set_frame_sink;
    pocket_kernarium_set_int_fn set_background_throttle;
    pocket_kernarium_set_int_fn set_page_cache_trimming;
    void *set_microphone;
    void *set_restart_callback;
    void *guest_display_active;
    void *plan_gpu_budget;
    void *connect_vsock;
    pocket_kernarium_read_stats_fn read_statistics;
    pocket_kernarium_read_mem_fn read_guest_memory;
    void *cancel_touch;
    pocket_kernarium_quiesce_fn quiesce_resident;
    void *read_graphics_memory;
    void *prepare_jit;
    void *set_location_receiver_callback;
    void *report_location;
    void *set_input_connected;
    void *send_keyboard_usage;
    void *send_pointer;
    void *send_mouse;
    void *set_input_status_callback;
    void *wake_for_input;
    void *set_network_notice;
    void *set_camera_state_callback;
    void *set_camera_rotation;
    void *plan_camera_reserve;
    void *set_memory_pressure_callback;
    void *set_audio_activity_callback;
    void *set_audio_background;
    void *get_audio_activity;
    void *jit_matches_prepared;
    void *hold_gpu_when_idle;
    void *set_android_display_edges;
    void *set_background_qos;
    void *set_audio_media_paused;
    void *read_gpu_waiters;
    void *set_audio_cushion;
    void *audio_cushion_command;
    void *send_stylus;
    void (*set_memory_planning_limit)(uint64_t bytes);
    void *set_port_forwards;
    void *enable_port_forwarding;
    void *port_forward_states;
    void *check_port_forwards;
} pocket_kernarium_api;

typedef const pocket_kernarium_api *(*pocket_kernarium_get_api_fn)(void);

#ifdef __cplusplus
}
#endif

#endif /* POCKETLLM_KERNARIUM_RUNTIME_API_H */
