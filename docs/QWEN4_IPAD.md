# Running Qwen4-35B-A3B Locally on iPad with PocketLLM + Kimi Harness

This guide documents the iPadOS architecture added to PocketLLM to run **Qwen4-35B-A3B** (and other large GGUFs) fully locally alongside the embedded **Kimi Harness** cache-aware, auto-compacting agent runtime.

## Architecture

```text
PocketLLM (SwiftUI, iPadOS 17+)
 ├─ ChatView / KimiAgentView (NavigationSplitView + live KV/RAM telemetry)
 ├─ AgentBackgroundCoordinator (ActivityKit Live Activity + BGTask + expiration checkpoint)
 ├─ PocketLLMLiveActivity.appex (Lock Screen / Dynamic Island + pocketllm://agent deep link)
 ├─ LocalEngine.shared (Metal + LlamaBridge)
 │   ├─ llama.cpp @ 9835ebd0 (qwen4exp, LLAMA_LOAD_MODE_MMAP, LLAMA_LAZY_MODE_ON)
 │   ├─ per_layer_token_embd=CPU (lazy row reads on demand; avoids OOM on 11.5–20+ GB PLE)
 │   ├─ moe_cache_size (bounded expert cache, 1.5 GB default preset on 8 GB iPad)
 │   ├─ Flash Attention + Q4_0 / Q8_0 / F16 KV cache (Q4_0 ≈ 256 MB @ 50k context)
 │   └─ Longest-common-prefix KV reuse (llama_memory_seq_rm) + explicit overflow signal
 └─ KimiHarnessCore (Rust staticlib `libkimi_ffi.a` via C ABI)
     ├─ Immutable system prompt + sorted tool schemas (prefix-cache friendly)
     ├─ State capsule (<kimi_state>) + compact <kimi_state_update> deltas
     ├─ Append-only epochs with configurable auto-compact threshold (default 75%)
     ├─ SQLite FTS5 history_search / history_read (Documents/KimiHarnessData/kimi.db)
     └─ Sandboxed workspace file tools (Documents/AgentWorkspace)
```

## iPad Air M2 (8 GB) Recommended Settings

Tap **Apply Qwen4 8GB iPad Preset** in the **Agent** tab sidebar:

| Setting | Value | Why |
| :--- | :--- | :--- |
| **KV Cache** | `Q4_0` | Qwen4-35B-A3B has only 10 sparse attention layers (30 are Gated DeltaNet O(1) state): `F16` ≈ 1.02 GB @ 50k, `Q8_0` ≈ 512 MB, `Q4_0` ≈ **256 MB** |
| **Context Window** | `48k` (`49152`) | Fits comfortably with `Q4_0` KV |
| **Auto-Compact %** | `70%` | Triggers deliberate epoch rollover before Jetsam pressure hits |
| **Lazy mmap** | `ON` | `LLAMA_LAZY_MODE_ON` reads `per_layer_token_embd` rows on demand from flash |
| **PLE on CPU** | `ON` | Prevents Metal from attempting to allocate 11.5+ GB for the n-gram table |
| **MoE Expert Cache** | `1536 MB` | Leaves RAM headroom inside iPadOS's ~5–6 GB per-app limit |
| **Load MTP Head** | `OFF` | Saves ~2B parameters on 8 GB devices |

### Model Storage Guidance
- Keep model shards on **internal storage** (~1.5–1.6 GB/s on iPad Air M2; faster than USB-C 10 Gbps external SSDs at ~1.0 GB/s).
- Recommended GGUF tiers: `unsloth/Qwen4-35B-A3B-GGUF` (`UD-IQ1_S` / `UD-IQ2_XXS`) or expert-pruned `REAP` builds. Ensure **≥ 30–50 GB free space**.

### Realistic Speed Expectations on iPad Air M2
- **8 GB RAM / 1.55 GB/s internal NVMe** means MoE expert cache misses are **NVMe-bandwidth bound**.
- Stock `llama.cpp` lazy mmap + MoE cache gives full local correctness and safe memory behavior, typically **single-digit tok/s** on unpruned 35B MoE; higher sustained speeds (10–18 tok/s, bursts higher on code/JSON) require residency-biased routing + speculative decoding (`DFlash2`).
- Note: **30 tok/s comfortably at 50k context** is not achievable on stock 8 GB iPad Air M2 hardware alone; smaller 4B–8B dense models run off the 100 GB/s bus at 25–50+ tok/s.

## Live Activities & Background Survival (Important Apple Platform Reality)

**Live Activities (`ActivityKit`) do NOT by themselves prevent iPadOS from suspending or Jetsam-killing a background process.** PocketLLM combines all sanctioned mechanisms:

1. **Foreground lock prevention:** `UIApplication.shared.isIdleTimerDisabled = true` while generating on-screen.
2. **Background grace window + safe checkpointing:** `beginBackgroundTask(withName: "KimiAgentRun")` gives ~30s after switching apps; its expiration handler stops generation cleanly and calls `compactNow(reason: "bg_expiration")` so the capsule and SQLite journal are always consistent.
3. **Live Activity (`PocketLLMLiveActivity.appex`):** Displays status, model, `tok/s`, `KV hit %`, `epoch/rev`, and free RAM on the Lock Screen / Dynamic Island with a `pocketllm://agent?session=<id>` deep-link tap target.
4. **Memory-warning auto-compaction:** `UIApplication.didReceiveMemoryWarningNotification` triggers an immediate epoch rollover + `clearKVCache()` before Jetsam intervenes.
5. **Opt-in Silent Audio Keep-Alive:** Disabled by default. When toggled on in **Agent → Background & Live Activity**, a zero-volume looping audio session extends background execution — subject to iPadOS thermal and Jetsam limits.
6. **Idle maintenance:** `BGProcessingTaskScheduler` (`ai.pocketllm.kimi.maintenance`) runs safe compaction when eligible.
