#pragma once
#include <cmath>
#include <cstdint>

namespace pocket_moe {

// Working-set-adaptive CRF + recency eviction policy.
//
// Stationary single-topic generation (code, prose) has a compact active expert
// core (~30% of experts over 64 tokens) where stronger frequency weighting
// keeps hot experts pinned and cuts flash/RAM transfers by ~5-6%.
// Multi-turn agent workloads shift phases between tool calls, tool responses,
// and summaries, expanding the recent working set (>38% of experts): under high
// churn we blend smoothly back to recency-preserving ClassLRU so stale turn-1
// experts do not evict fresh turn-2 routes.
//
// Uses only the backend's existing per-class lists and retained ghost
// timestamps (`last_use`, `crf`), without altering router selections.
template<class Bank>
int32_t eviction_slot(const Bank & bank, int32_t layer) {
    // Take any unused slot immediately before scanning working-set churn.
    for (int c = 0; c < Bank::n_class; ++c) {
        const int32_t s = bank.candidate(c, layer);
        if (s >= 0 && bank.key_of[s] < 0) return s;
    }

    // Estimate this layer's active working set over the last half-life/2 tokens
    // from retained ghost timestamps (256 experts = ~2 KiB sequential scan in L1).
    const int64_t now = bank.clock[layer];
    const int64_t window = (int64_t)(Bank::crf_half_life * 0.5f);
    const int32_t base = bank.make_key(layer, 0);
    int32_t recent = 0;
    for (int32_t e = 0; e < bank.n_expert; ++e) {
        if (bank.crf[base + e] > 0.0f && (now - bank.last_use[base + e]) <= window) {
            ++recent;
        }
    }

    const int32_t lo = (bank.n_expert * 30) / 100; // ~76 / 256
    const int32_t hi = (bank.n_expert * 38) / 100; // ~97 / 256
    if (hi > lo && recent >= hi) {
        return bank.victim(layer);
    }

    const double blend = (hi > lo && recent > lo)
        ? (double)(recent - lo) / (double)(hi - lo)
        : 0.0;
    const double exponent = 4.0 - 3.0 * blend;
    const double base_age = 1.0 - blend;

    int32_t best = -1;
    double best_score = -1.0;
    for (int c = 0; c < Bank::n_class; ++c) {
        int32_t slot = bank.candidate(c, layer);
        for (int probe = 0; slot >= 0 && probe < 3; ++probe, slot = bank.next[slot]) {
            const int32_t key = bank.key_of[slot];
            if (key < 0) return slot;
            if (bank.is_selected(layer, key)) continue;
            const double age = (double)(bank.clock[bank.key_layer(key)] - bank.last_use[key]);
            const double score = (base_age + age) / std::pow((double)bank.crf[key], exponent);
            if (score > best_score) {
                best = slot;
                best_score = score;
            }
        }
    }
    return best >= 0 ? best : bank.victim(layer);
}

} // namespace pocket_moe
