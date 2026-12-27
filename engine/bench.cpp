// Standalone benchmark driver for Qwen4-35B-A3B under 100k context.
// Supports `code`, `text`, and multi-turn prefix-reusing `agent` workloads,
// plus optional DFlash / DFlash2 speculative decoding when built with llama-common.
#include "llama.h"
#include "ggml-backend.h"
#ifdef POCKET_HAS_DFLASH
#include "common.h"
#include "speculative.h"
#endif

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

using Clock = std::chrono::steady_clock;
static double elapsed(Clock::time_point start) {
    return std::chrono::duration<double>(Clock::now() - start).count();
}

// Capture only the real decode routes. Never enable this for timed runs:
// fetching intermediate tensors introduces a synchronization per layer.
struct Trace {
    std::ofstream out;
    int step = -1;
    int rows = 0;
    std::vector<int32_t> ids;
    static bool visit(ggml_tensor * t, bool ask, void * user) {
        Trace & trace = *static_cast<Trace *>(user);
        if (ask) {
            return trace.step >= 0 && std::strncmp(t->name, "ffn_moe_topk-", 13) == 0 &&
                   t->type == GGML_TYPE_I32 && t->ne[1] == 1 && t->nb[0] == sizeof(int32_t);
        }
        trace.ids.resize(t->ne[0]);
        ggml_backend_tensor_get(t, trace.ids.data(), 0, trace.ids.size() * sizeof(int32_t));
        trace.out << trace.step << ',' << (t->name + 13);
        for (int id : trace.ids) trace.out << ',' << id;
        trace.out << '\n';
        ++trace.rows;
        return true;
    }
};

static int number(const char * arg, int lo, int hi) {
    size_t end;
    int n = std::stoi(arg, &end);
    if (arg[end] || n < lo || n > hi) throw std::runtime_error("argument out of range");
    return n;
}

static llama_token argmax_logits(const float * logits, int n_vocab) {
    return (llama_token)(std::max_element(logits, logits + n_vocab) - logits);
}

static std::vector<llama_token> tokenize_exact(const llama_vocab * vocab, const std::string & text, int target_len) {
    std::vector<llama_token> seed(std::max<size_t>(256, text.size() + 32));
    int count = llama_tokenize(vocab, text.c_str(), (int)text.size(), seed.data(), (int)seed.size(), false, false);
    if (count < 0) {
        seed.resize((size_t)(-count));
        count = llama_tokenize(vocab, text.c_str(), (int)text.size(), seed.data(), (int)seed.size(), false, false);
    }
    if (count <= 0) throw std::runtime_error("tokenization failed");
    seed.resize((size_t)count);
    if (target_len <= 0) return seed;
    std::vector<llama_token> tokens((size_t)target_len);
    for (int i = 0; i < target_len; ++i) {
        tokens[i] = seed[(i + count - target_len % count) % count];
    }
    return tokens;
}

int main(int argc, char ** argv) try {
    // Positional: MODEL.gguf CONTEXT PROMPT_TOKENS DECODE_STEPS THREADS [code|text|agent] [routes.csv]
    // Optional flags anywhere after positional args: --draft PATH --draft-max N
    std::vector<std::string> pos;
    std::string draft_path;
    int draft_max = 15;
    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--draft" && i + 1 < argc) {
            draft_path = argv[++i];
        } else if (a == "--draft-max" && i + 1 < argc) {
            draft_max = number(argv[++i], 1, 31);
        } else {
            pos.push_back(a);
        }
    }
    if (pos.size() < 5 || pos.size() > 7) {
        std::cerr << "usage: bench MODEL.gguf CONTEXT PROMPT_TOKENS DECODE_STEPS THREADS [code|text|agent] [routes.csv] [--draft DFLASH.gguf] [--draft-max N]\n";
        return 2;
    }

    const int ctx = number(pos[1].c_str(), 256, 99999);
    const int prompt = number(pos[2].c_str(), 1, ctx - 64);
    const int steps = number(pos[3].c_str(), 1, ctx - prompt - 32);
    const int threads = number(pos[4].c_str(), 1, 128);
    const std::string workload = pos.size() > 5 ? pos[5] : "code";
    if (workload != "code" && workload != "text" && workload != "agent") {
        throw std::runtime_error("unknown workload (expected code, text, or agent)");
    }
    const std::string trace_path = pos.size() > 6 ? pos[6] : "";
    const bool use_draft = !draft_path.empty();
#ifndef POCKET_HAS_DFLASH
    if (use_draft) {
        throw std::runtime_error("this build does not include DFlash support (rebuild with POCKET_ENABLE_DFLASH=ON)");
    }
#endif

    Trace trace;
    llama_backend_init();
    auto mp = llama_model_default_params();
    mp.n_gpu_layers = 0;
    mp.load_mode = LLAMA_LOAD_MODE_MMAP;
    mp.lazy_mode = LLAMA_LAZY_MODE_ON;
    mp.load_mtp = false;
    using Model = std::unique_ptr<llama_model, decltype(&llama_model_free)>;
    using Context = std::unique_ptr<llama_context, decltype(&llama_free)>;
    Model model(llama_model_load_from_file(pos[0].c_str(), mp), llama_model_free);
    if (!model) throw std::runtime_error("model load failed");
    if (ctx > llama_model_n_ctx_train(model.get())) throw std::runtime_error("context exceeds training limit");

    auto cp = llama_context_default_params();
    cp.n_ctx = ctx;
    cp.n_batch = cp.n_ubatch = 256;
    cp.n_threads = cp.n_threads_batch = threads;
    cp.n_rs_seq = use_draft ? (uint32_t)draft_max : 4;
    cp.n_outputs_max = use_draft ? (uint32_t)(draft_max + 1) : 1;
    cp.n_outputs_max_per_seq = cp.n_outputs_max;
    cp.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;
    cp.type_k = cp.type_v = GGML_TYPE_Q4_0;
    if (!trace_path.empty()) {
        trace.out.open(trace_path);
        if (!trace.out) throw std::runtime_error("cannot open route file");
        cp.cb_eval = Trace::visit;
        cp.cb_eval_user_data = &trace;
    }
    Context context(llama_init_from_model(model.get(), cp), llama_free);
    if (!context) throw std::runtime_error("context creation failed");
    auto * c = context.get();
    const auto * vocab = llama_model_get_vocab(model.get());
    const int n_vocab = llama_vocab_n_tokens(vocab);

#ifdef POCKET_HAS_DFLASH
    Model model_dft(nullptr, llama_model_free);
    Context ctx_dft(nullptr, llama_free);
    common_speculative_ptr spec(nullptr);
    if (use_draft) {
        auto mpd = llama_model_default_params();
        mpd.n_gpu_layers = 0;
        mpd.load_mode = LLAMA_LOAD_MODE_MMAP;
        model_dft.reset(llama_model_load_from_file(draft_path.c_str(), mpd));
        if (!model_dft) throw std::runtime_error("failed to load DFlash draft model");
        auto cpd = llama_context_default_params();
        cpd.n_ctx = ctx;
        cpd.n_batch = cpd.n_ubatch = 256;
        cpd.n_threads = cpd.n_threads_batch = threads;
        cpd.n_rs_seq = 0;
        cpd.ctx_other = c;
        cpd.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;
        cpd.type_k = cpd.type_v = GGML_TYPE_Q8_0;
        ctx_dft.reset(llama_init_from_model(model_dft.get(), cpd));
        if (!ctx_dft) throw std::runtime_error("failed to create DFlash draft context");
        common_params_speculative sp;
        sp.types = common_speculative_types_from_gguf(draft_path);
        if (sp.types.empty()) sp.types = { COMMON_SPECULATIVE_TYPE_DRAFT_DFLASH };
        sp.draft.n_max = draft_max;
        sp.draft.n_min = 0;
        sp.draft.p_min = 0.0f;
        sp.draft.backend_sampling = false;
        sp.draft.ctx_tgt = c;
        sp.draft.ctx_dft = ctx_dft.get();
        sp.draft.mparams.path = draft_path;
        spec.reset(common_speculative_init(sp, 1));
        if (!spec) throw std::runtime_error("common_speculative_init failed");
    }
#endif

    // Build workload prompt (and optional Turn-2 agent tool response for prefix reuse).
    std::string input;
    std::string agent_turn2;
    if (workload == "code") {
        input = "Write a Python function that merges sorted iterators using a heap. Include tests for empty inputs, duplicates and negative integers.\n\ndef merge_sorted(";
    } else if (workload == "text") {
        input = "Explain how the water cycle works in a mountain ecosystem. Begin with evaporation, then describe clouds, rain, rivers, and groundwater.\n\nWater";
    } else {
        input =
            "<|im_start|>system\n"
            "You are Kimi Harness, a careful autonomous coding agent.\n"
            "Tools (sorted): edit_file, history_read, history_search, list_dir, read_file, search_files, update_state, write_file.\n"
            "Emit tool calls as <tool_call>{\"name\":\"...\",\"arguments\":{...}}</tool_call>.\n"
            "<|im_end|>\n"
            "<|im_start|>user\n"
            "<kimi_epoch epoch=\"1\" capsule_revision=\"1\">\n"
            "<kimi_state version=\"1\">\n"
            "goal: Optimize MoE expert cache residency and prefix reuse for 100k context\n"
            "progress: 1/3\n"
            "current_step: inspect residency.hpp and update settings\n"
            "decisions:\n  - Keep per_layer_token_embd and ffn_*_exps on CPU host mmap\n"
            "  - Use Q4_0 KV cache with Flash Attention\n"
            "constraints:\n  - 8 GB iPad Air M2 (~5.5 GB app cap)\n"
            "blockers:\n  - (none)\n"
            "next_step: Read residency.hpp and call update_state\n"
            "</kimi_state>\n"
            "</kimi_epoch>\n"
            "Read engine/residency.hpp and record your plan via update_state.<|im_end|>\n"
            "<|im_start|>assistant\n<tool_call>\n{\"name\":\"read_file\",\"arguments\":{\"path\":\"engine/residency.hpp\"}";
        agent_turn2 =
            "\n<|im_end|>\n<|im_start|>user\n"
            "<tool_response name=\"read_file\">\n"
            "1: namespace pocket_moe { int32_t eviction_slot(const Bank & bank, int32_t layer); }\n"
            "</tool_response>\n"
            "<kimi_state_update revision=\"2\">\ncurrent_step: patch LlamaBridge.mm\n</kimi_state_update>\n"
            "Now emit the update_state call and summarize the fix.<|im_end|>\n<|im_start|>assistant\n";
    }

    std::vector<llama_token> tokens = tokenize_exact(vocab, input, prompt);
    std::vector<llama_token> turn2_tokens;
    if (workload == "agent") {
        turn2_tokens = tokenize_exact(vocab, agent_turn2, 0);
    }

    // Batch helper: uses common_batch when DFlash is compiled in so common_speculative_process
    // sees exact token positions and target layer features.
#ifdef POCKET_HAS_DFLASH
    common_batch cbatch(c);
    auto eval_tokens = [&](const llama_token * ids, int n, llama_pos start, bool all_logits) {
        cbatch.clear();
        for (int i = 0; i < n; ++i) {
            cbatch.add(ids[i], start + i, 0, all_logits || i == n - 1);
        }
        if (llama_process(c, LLAMA_PROCESS_TYPE_DECODE, cbatch.get())) {
            throw std::runtime_error("decode failed");
        }
        if (spec) {
            if (!common_speculative_process(spec.get(), cbatch)) {
                throw std::runtime_error("common_speculative_process failed");
            }
        }
    };
#else
    std::unique_ptr<llama_batch_ext, decltype(&llama_batch_ext_free)> batch(llama_batch_ext_init(c), llama_batch_ext_free);
    if (!batch) throw std::runtime_error("batch creation failed");
    auto eval_tokens = [&](const llama_token * ids, int n, llama_pos start, bool all_logits) {
        auto * b = batch.get();
        llama_batch_ext_clear(b);
        for (int i = 0; i < n; ++i) {
            llama_pos p = start + i;
            if (llama_batch_ext_add_token(b, 0, ids[i]) != i || !llama_batch_ext_set_pos(b, i, &p) ||
                !llama_batch_ext_set_output_logits(b, i, all_logits || i == n - 1)) {
                throw std::runtime_error("bad batch");
            }
        }
        if (llama_process(c, LLAMA_PROCESS_TYPE_DECODE, b)) throw std::runtime_error("decode failed");
    };
#endif

    // Prefill Turn 1
    auto start = Clock::now();
    for (int i = 0; i < prompt; i += (int)cp.n_batch) {
        eval_tokens(tokens.data() + i, std::min(prompt - i, (int)cp.n_batch), i, false);
    }
    llama_synchronize(c);
    const double prefill = elapsed(start);

    std::vector<double> latencies;
    uint64_t fingerprint = 0;
    int draft_total = 0;
    int draft_accepted = 0;
    int target_passes = 0;
    double turn2_prefill_s = 0.0;
    int turn2_cached_tokens = 0;

    llama_pos cur_pos = prompt;
    std::vector<llama_token> history = tokens;

#ifdef POCKET_HAS_DFLASH
    if (spec) {
        common_speculative_begin(spec.get(), 0, history);
    }
#endif

    // Helper to decode `n_steps` greedy tokens starting from current target logits[-1].
    auto decode_segment = [&](int n_steps, int step_offset) {
        int emitted = 0;
        if (!use_draft) {
            while (emitted < n_steps) {
                auto tick = Clock::now();
                auto * logits = llama_get_logits_ith(c, -1);
                if (!logits) throw std::runtime_error("missing logits");
                llama_token id = argmax_logits(logits, n_vocab);
                fingerprint = 131 * fingerprint + id;
                history.push_back(id);
                trace.step = step_offset + emitted;
                eval_tokens(&id, 1, cur_pos, false);
                llama_synchronize(c);
                cur_pos += 1;
                target_passes += 1;
                latencies.push_back(1000.0 * elapsed(tick));
                emitted += 1;
            }
            return;
        }

#ifdef POCKET_HAS_DFLASH
        // First greedy token comes directly from the last prefill logits.
        auto * logits0 = llama_get_logits_ith(c, -1);
        if (!logits0) throw std::runtime_error("missing initial logits");
        llama_token id_last = argmax_logits(logits0, n_vocab);
        fingerprint = 131 * fingerprint + id_last;
        history.push_back(id_last);
        emitted += 1;

        while (emitted < n_steps) {
            auto tick = Clock::now();
            const int remaining = n_steps - emitted;
            const int n_can_draft = std::min(draft_max, remaining - 1);

            llama_tokens drafted;
            if (n_can_draft > 0) {
                auto & dp = common_speculative_get_draft_params(spec.get(), 0);
                dp.drafting = true;
                dp.n_max = n_can_draft;
                dp.pos0 = cur_pos;
                dp.id_last = id_last;
                dp.prompt = &history;
                dp.result = &drafted;
                dp.result_q = nullptr;
                dp.temp = 0.0f;
                dp.seed = LLAMA_DEFAULT_SEED;
                common_speculative_draft(spec.get());
                // Remove the temporary noise block [cur_pos ..] from ctx_dft before target
                // verification injects the real target features at cur_pos.
                if (!llama_memory_seq_rm(llama_get_memory(ctx_dft.get()), 0, cur_pos, -1)) {
                    throw std::runtime_error("draft noise-block rollback failed");
                }
                if ((int)drafted.size() > n_can_draft) {
                    drafted.resize((size_t)n_can_draft);
                }
            }

            std::vector<llama_token> verify;
            verify.reserve(1 + drafted.size());
            verify.push_back(id_last);
            for (llama_token dt : drafted) verify.push_back(dt);

            draft_total += (int)drafted.size();
            trace.step = step_offset + emitted;
            eval_tokens(verify.data(), (int)verify.size(), cur_pos, true);
            llama_synchronize(c);
            target_passes += 1;

            int accepted = 0;
            llama_token next_tok = 0;
            for (int j = 0; j < (int)verify.size(); ++j) {
                const float * lg = llama_get_logits_ith(c, j);
                if (!lg) throw std::runtime_error("missing verify logits");
                llama_token pred = argmax_logits(lg, n_vocab);
                if (j < (int)drafted.size() && pred == drafted[j]) {
                    accepted += 1;
                } else {
                    next_tok = pred;
                    break;
                }
            }
            if (accepted == (int)drafted.size()) {
                const float * lg = llama_get_logits_ith(c, (int)drafted.size());
                if (!lg) throw std::runtime_error("missing bonus logits");
                next_tok = argmax_logits(lg, n_vocab);
            }

            // Record accepted draft tokens + the target's next token.
            const int produced_here = accepted + 1;
            for (int j = 0; j < accepted; ++j) {
                fingerprint = 131 * fingerprint + drafted[j];
                history.push_back(drafted[j]);
                emitted += 1;
            }
            fingerprint = 131 * fingerprint + next_tok;
            history.push_back(next_tok);
            emitted += 1;

            // Advance pos past id_last + accepted draft tokens; rollback rejected suffix in both target and draft!
            const llama_pos keep_end = cur_pos + 1 + accepted;
            if (accepted < (int)drafted.size()) {
                if (!llama_memory_seq_rm(llama_get_memory(c), 0, keep_end, -1)) {
                    throw std::runtime_error("target rollback failed (check n_rs_seq)");
                }
                if (!llama_memory_seq_rm(llama_get_memory(ctx_dft.get()), 0, keep_end, -1)) {
                    throw std::runtime_error("draft rollback failed");
                }
            }
            common_speculative_accept(spec.get(), 0, (uint16_t)accepted);
            draft_accepted += accepted;
            cur_pos = keep_end;
            id_last = next_tok;

            const double ms = 1000.0 * elapsed(tick);
            const double per_tok = ms / std::max(1, produced_here);
            for (int p = 0; p < produced_here; ++p) latencies.push_back(per_tok);
        }

        // Flush final id_last into target KV so multi-turn agent appends stay aligned.
        eval_tokens(&id_last, 1, cur_pos, false);
        llama_synchronize(c);
        cur_pos += 1;
        target_passes += 1;
#endif
    };

    const int turn1_steps = (workload == "agent" && steps >= 2) ? (steps / 2) : steps;
    const int turn2_steps = steps - turn1_steps;

    start = Clock::now();
    decode_segment(turn1_steps, 0);
    double decode = elapsed(start);

    if (workload == "agent" && turn2_steps > 0) {
        // Append Turn-2 tool response directly onto the warm KV prefix!
        trace.step = -1;
        turn2_cached_tokens = (int)cur_pos;
        auto t2_start = Clock::now();
        for (size_t i = 0; i < turn2_tokens.size(); i += (size_t)cp.n_batch) {
            int n = (int)std::min<size_t>(cp.n_batch, turn2_tokens.size() - i);
            eval_tokens(turn2_tokens.data() + i, n, cur_pos, false);
            cur_pos += n;
            history.insert(history.end(), turn2_tokens.begin() + i, turn2_tokens.begin() + i + n);
        }
        llama_synchronize(c);
        turn2_prefill_s = elapsed(t2_start);

        auto d2_start = Clock::now();
        decode_segment(turn2_steps, turn1_steps);
        decode += elapsed(d2_start);
    }

    if (!trace_path.empty()) {
        trace.out.flush();
        if (!trace.out || !trace.rows) throw std::runtime_error("no usable route trace");
    }
    std::sort(latencies.begin(), latencies.end());
    const double p95 = latencies.empty() ? 0.0 : latencies[(latencies.size() * 95 - 1) / 100];
    const double accept_len = target_passes > 0 ? (double)steps / (double)target_passes : 1.0;

    std::printf(
        "{\"workload\":\"%s\",\"context\":%u,\"prompt\":%d,\"steps\":%d,\"threads\":%d,"
        "\"prefill_s\":%.6f,\"turn2_prefill_s\":%.6f,\"turn2_cached\":%d,"
        "\"decode_s\":%.6f,\"decode_tps\":%.4f,\"p95_ms\":%.3f,"
        "\"dflash\":%s,\"draft_accepted\":%d,\"draft_total\":%d,\"accept_len\":%.3f,"
        "\"fingerprint\":\"%016llx\",\"trace_rows\":%d}\n",
        workload.c_str(), llama_n_ctx(c), prompt, steps, threads,
        prefill, turn2_prefill_s, turn2_cached_tokens,
        decode, steps / decode, p95,
        use_draft ? "true" : "false", draft_accepted, draft_total, accept_len,
        (unsigned long long)fingerprint, trace.rows);

#ifdef POCKET_HAS_DFLASH
    spec.reset();
    ctx_dft.reset();
    model_dft.reset();
#else
    batch.reset();
#endif
    context.reset();
    model.reset();
    llama_backend_free();
} catch (const std::exception & e) {
    std::fprintf(stderr, "%s\n", e.what());
    return 1;
}
