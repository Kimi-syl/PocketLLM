#import "LlamaBridge.h"
#import <os/proc.h>
#include "llama.h"
#include "mtmd.h"
#include "mtmd-helper.h"
#ifdef POCKET_HAS_DFLASH
#include "common.h"
#include "speculative.h"
#endif

#include <algorithm>
#include <atomic>
#include <cmath>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

BOOL LlamaSupportsGpuOffload(void) {
    return llama_supports_gpu_offload() ? YES : NO;
}

// llama_backend_init/free are refcounted by hand here because the backend is a
// process-global: loading twice must not init twice, and the image engine's
// hand-off must be able to free it exactly once.
static std::atomic<bool> g_backendInited{false};

void LlamaGlobalInit(void) {
    if (g_backendInited.exchange(true)) return;
    llama_backend_init();
}

void LlamaBackendFree(void) {
    if (!g_backendInited.exchange(false)) return;
    llama_backend_free();
}

namespace {

struct Session {
    llama_model *model = nullptr;
    llama_context *ctx = nullptr;
    std::atomic<bool> stopGen{false};
    std::mutex busy;
};

size_t utf8SequenceLength(unsigned char lead) {
    if ((lead & 0x80u) == 0) return 1;
    if ((lead & 0xE0u) == 0xC0) return 2;
    if ((lead & 0xF0u) == 0xE0) return 3;
    if ((lead & 0xF8u) == 0xF0) return 4;
    return 1;
}

std::vector<llama_token> tokenize(const llama_vocab *vocab, const std::string &text) {
    std::vector<llama_token> tokens(std::max(text.size() / 2u + (size_t)256, (size_t)256));
    // llama_tokenize returns the required size negated. Negating INT_MIN is UB,
    // so do the negation in 64-bit and cap the grow loop.
    for (int guard = 0; guard < 8; guard++) {
        const int n = llama_tokenize(vocab, text.c_str(), (int32_t)text.size(),
                                     tokens.data(), (int32_t)tokens.size(), true, true);
        if (n >= 0) {
            tokens.resize((size_t)n);
            return tokens;
        }
        const int64_t need = -(int64_t)n;
        if (need <= (int64_t)tokens.size()) break; // pathological; bail
        tokens.resize((size_t)need);
    }
    tokens.clear();
    return tokens;
}

} // namespace


// Appends directly to the app's persistent log, flushed per line. Stage logging
// has to survive the process being killed -- that is exactly the case being
// diagnosed -- so it must not buffer or live only in memory.
static NSString *g_logPath = nil;

// Implemented in Swift (LogStore.swift) so the stage logs also appear in the
// running Logs tab, not only in the file after a relaunch. extern "C" because
// this is a C++ translation unit and the symbol comes from @_cdecl.
extern "C" void PocketLLMNativeLog(const char *msg);

static void bridgeLog(NSString *msg) {
    static FILE *f = nullptr;
    static NSString *opened = nil;
    NSString *path = g_logPath;
    if (path.length == 0) {
        NSArray *dirs = NSSearchPathForDirectoriesInDomains(
            NSDocumentDirectory, NSUserDomainMask, YES);
        path = [dirs.firstObject stringByAppendingPathComponent:@"pocketllm.log"];
    }
    if (f == nullptr || ![opened isEqualToString:path]) {
        if (f != nullptr) { fclose(f); f = nullptr; }
        f = fopen(path.UTF8String, "a");
        opened = path;
    }
    if (f == nullptr) return;
    // Same shape as LogStore's lines (timestamp + [source] + message). The Logs
    // tab rebuilds its list by parsing the file and drops any line without a
    // leading timestamp, so a bare line written here is invisible on reload --
    // which is why the native stage logs never appeared.
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
    NSString *line = [NSString stringWithFormat:@"%@  [native]  %@",
                      [df stringFromDate:[NSDate date]], msg];
    fprintf(f, "%s\n", line.UTF8String);
    fflush(f);
    if (msg.length > 0) PocketLLMNativeLog(msg.UTF8String);
}

// llama and mtmd report *why* something failed through this hook; without it the
// reason is printed to a console nobody is watching.
static void llamaLogBridge(enum ggml_log_level level, const char *text, void *user) {
    if (text == nullptr) return;
    NSString *t = [NSString stringWithUTF8String:text];
    if (t.length == 0) return;
    bridgeLog([NSString stringWithFormat:@"[llama-native] %@", [t stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]]]);
}

@implementation LlamaContext {
    llama_model *_model;
    llama_context *_ctx;
    mtmd_context *_vision;
#ifdef POCKET_HAS_DFLASH
    llama_model *_modelDft;
    llama_context *_ctxDft;
    common_speculative *_spec;
    int32_t _draftMax;
#endif
    NSInteger _lastVisionTokens;
    std::vector<llama_token> _lastTokens;
    int32_t _lastCachedTokens;
    NSString *_kvCacheLabel;
    NSString *_modelArchitecture;
    BOOL _isQwen4;
    int32_t _activeMoeCacheMB;
    float _activeMoeCpuShare;
    int32_t _activeThreads;
    BOOL _usingDFlash;
    int32_t _lastDraftAccepted;
    int32_t _lastDraftTotal;
    float _lastAcceptLength;
    BOOL _activeLazyMode;
    BOOL _lastContextOverflow;
    std::atomic<bool> _stopGen;
    std::mutex _busy;
}

+ (void)setLogPath:(NSString *)path {
    g_logPath = [path copy];
    bridgeLog(@"bridge: log path set");
}

- (nullable instancetype)initWithModelPath:(NSString *)path
                               contextSize:(int32_t)contextSize
                                 batchSize:(int32_t)batchSize
                                   threads:(int)threads
                                nGpuLayers:(int32_t)nGpuLayers
                                     error:(NSError **)error {
    return [self initWithModelPath:path
                       contextSize:contextSize
                         batchSize:batchSize
                           threads:threads
                        nGpuLayers:nGpuLayers
                       kvCacheType:1
                             error:error];
}

- (nullable instancetype)initWithModelPath:(NSString *)path
                               contextSize:(int32_t)contextSize
                                 batchSize:(int32_t)batchSize
                                   threads:(int)threads
                                nGpuLayers:(int32_t)nGpuLayers
                               kvCacheType:(int32_t)kvCacheType
                                     error:(NSError **)error {
    return [self initWithModelPath:path
                       contextSize:contextSize
                         batchSize:batchSize
                           threads:threads
                        nGpuLayers:nGpuLayers
                       kvCacheType:kvCacheType
                          lazyMode:YES
                          pleOnCpu:YES
                        moeCacheMB:0
                           loadMtp:NO
                             error:error];
}

- (nullable instancetype)initWithModelPath:(NSString *)path
                               contextSize:(int32_t)contextSize
                                 batchSize:(int32_t)batchSize
                                   threads:(int)threads
                                nGpuLayers:(int32_t)nGpuLayers
                               kvCacheType:(int32_t)kvCacheType
                                  lazyMode:(BOOL)lazyMode
                                  pleOnCpu:(BOOL)pleOnCpu
                                moeCacheMB:(int32_t)moeCacheMB
                                   loadMtp:(BOOL)loadMtp
                                     error:(NSError **)error {
    return [self initWithModelPath:path
                       contextSize:contextSize
                         batchSize:batchSize
                           threads:threads
                        nGpuLayers:nGpuLayers
                       kvCacheType:kvCacheType
                          lazyMode:lazyMode
                          pleOnCpu:pleOnCpu
                        moeCacheMB:moeCacheMB
                  moeCacheCpuShare:0.30f
                           loadMtp:loadMtp
                        dflashPath:nil
                          draftMax:3
                             error:error];
}

- (nullable instancetype)initWithModelPath:(NSString *)path
                               contextSize:(int32_t)contextSize
                                 batchSize:(int32_t)batchSize
                                   threads:(int)threads
                                nGpuLayers:(int32_t)nGpuLayers
                               kvCacheType:(int32_t)kvCacheType
                                  lazyMode:(BOOL)lazyMode
                                  pleOnCpu:(BOOL)pleOnCpu
                                moeCacheMB:(int32_t)moeCacheMB
                          moeCacheCpuShare:(float)moeCacheCpuShare
                                   loadMtp:(BOOL)loadMtp
                                dflashPath:(nullable NSString *)dflashPath
                                  draftMax:(int32_t)draftMax
                                     error:(NSError **)error {
    self = [super init];
    if (!self) return nil;

    const char *cpath = path.fileSystemRepresentation; // NULL for unrepresentable names
    if (cpath == NULL) {
        if (error) *error = [NSError errorWithDomain:@"PocketLLM" code:2
            userInfo:@{NSLocalizedDescriptionKey: @"model path not representable in filesystem encoding"}];
        return nil;
    }

    const BOOL gpuAvailable = llama_supports_gpu_offload() ? YES : NO;
    const BOOL wantGpu = (gpuAvailable && nGpuLayers > 0) ? YES : NO;
    const BOOL wantMoeCache = (wantGpu && moeCacheMB != 0) ? YES : NO;

    llama_model_params mparams = llama_model_default_params();
    // Always mmap (never mlock on 8 GB iPad). `LLAMA_LAZY_MODE_ON` reads
    // architecture-marked sparse tensors (like Qwen4's 11.5–20+ GB
    // `per_layer_token_embd` n-gram/PLE table) row-by-row on demand so the
    // table never gets pulled resident into unified memory.
    mparams.load_mode = LLAMA_LOAD_MODE_MMAP;
    mparams.lazy_mode = lazyMode ? LLAMA_LAZY_MODE_ON : LLAMA_LAZY_MODE_AUTO;
    mparams.load_mtp = loadMtp ? true : false;
    _activeLazyMode = lazyMode;

    // Critical for llama_moe_cache on Apple M2 Metal:
    // 1. Place routed MoE experts (`\.ffn_.*_exps\.`) in CPU host mmap memory
    //    while keeping dense layers (DeltaNet, QSA, shared experts, routers,
    //    output) on Metal GPU. Without this override, n_gpu_layers=999 tries to
    //    allocate every expert on Metal and llama_moe_cache stays inactive.
    // 2. Disable CPU extra buffer types (weight repacking) so llama_moe_cache
    //    can read raw quantized expert rows directly into its Metal cache banks.
    std::vector<llama_model_tensor_buft_override> overrides;
    if (pleOnCpu) {
        overrides.push_back({ "per_layer_token_embd", ggml_backend_cpu_buffer_type() });
    }
    if (wantMoeCache) {
        overrides.push_back({ "\\.ffn_.*_exps\\.", ggml_backend_cpu_buffer_type() });
        mparams.use_extra_bufts = false;
    }
    if (!overrides.empty()) {
        overrides.push_back({ nullptr, nullptr });
        mparams.tensor_buft_overrides = overrides.data();
    }

    mparams.n_gpu_layers = gpuAvailable ? nGpuLayers : 0;
    _usingGpu = wantGpu;
    _model = llama_model_load_from_file(cpath, mparams);
    if (_model == nullptr) {
        if (error) *error = [NSError errorWithDomain:@"PocketLLM" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"failed to load model"}];
        return nil;
    }

    char archBuf[128] = {0};
    if (llama_model_meta_val_str(_model, "general.architecture", archBuf, sizeof(archBuf)) > 0) {
        _modelArchitecture = [NSString stringWithUTF8String:archBuf] ?: @"unknown";
    } else {
        _modelArchitecture = @"unknown";
    }
    NSString *archLower = _modelArchitecture.lowercaseString;
    _isQwen4 = [archLower containsString:@"qwen4"];

    // Auto-size MoE cache from live Jetsam headroom when moeCacheMB < 0.
    int32_t resolvedMoeMB = 0;
    if (wantMoeCache) {
        if (moeCacheMB > 0) {
            resolvedMoeMB = moeCacheMB;
        } else {
            const int64_t availMB = (int64_t)(os_proc_available_memory() / (1024ULL * 1024ULL));
            const double ctxScale = std::max(0.1, (double)contextSize / 98304.0);
            const double kvPlusIndexerAt96k = (kvCacheType == 2) ? 675.0 : ((kvCacheType == 1) ? 1215.0 : 2295.0);
            const int64_t kvReserveMB = (int64_t)std::ceil(kvPlusIndexerAt96k * ctxScale);
            const int64_t dflashReserveMB = (dflashPath.length > 0) ? 500 : 0;
            const int64_t jetsamHeadroomMB = 768;
            int64_t budget = availMB - kvReserveMB - dflashReserveMB - jetsamHeadroomMB;
            budget = std::max<int64_t>(512, std::min<int64_t>(2048, (budget / 128) * 128));
            resolvedMoeMB = (int32_t)budget;
        }
    }

    // Apple M2 full-silicon utilization:
    // `llama_moe_cache` overlaps CPU miss computation with the Metal GPU graph
    // only when `n_threads + 2 <= hardware_concurrency()` (6 threads on 8-core M2),
    // leaving 2 cores free for Metal command submission and NVMe page-ins.
    const float clampedShare = (resolvedMoeMB > 0 && moeCacheCpuShare > 0.0f)
        ? std::min(0.50f, std::max(0.0f, moeCacheCpuShare))
        : 0.0f;
    int effectiveThreads = std::max(1, threads);
    const int hwThreads = (int)std::thread::hardware_concurrency();
    if (clampedShare > 0.0f && hwThreads >= 4) {
        effectiveThreads = std::min(effectiveThreads, hwThreads - 2);
    }

    const int32_t clampedDraftMax = std::max(1, std::min(15, draftMax));
#ifdef POCKET_HAS_DFLASH
    const BOOL wantDFlash = (dflashPath.length > 0 && clampedDraftMax > 0) ? YES : NO;
#else
    const BOOL wantDFlash = NO;
    (void)dflashPath;
    (void)clampedDraftMax;
#endif

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = (uint32_t)contextSize;
    cparams.n_batch = (uint32_t)batchSize;
    cparams.n_ubatch = (uint32_t)batchSize;
    cparams.n_threads = effectiveThreads;
    cparams.n_threads_batch = effectiveThreads;
    cparams.n_rs_seq = wantDFlash ? (uint32_t)(clampedDraftMax + 1) : 4;
    cparams.n_outputs_max = wantDFlash ? (uint32_t)(clampedDraftMax + 1) : 1;
    cparams.n_outputs_max_per_seq = cparams.n_outputs_max;
    cparams.moe_cache_size = (resolvedMoeMB > 0) ? ((size_t)resolvedMoeMB * 1024ULL * 1024ULL) : 0;
    cparams.moe_cache_cpu_share = clampedShare;
    _activeMoeCacheMB = resolvedMoeMB;
    _activeMoeCpuShare = clampedShare;
    _activeThreads = effectiveThreads;
    _usingDFlash = NO;
    _lastDraftAccepted = 0;
    _lastDraftTotal = 0;
    _lastAcceptLength = 1.0f;

    // Enable Flash Attention + quantized KV cache (required for V-cache quant).
    // On Qwen4-35B-A3B at 98,304 context: Q4_0 KV (~540 MiB) + indexer (~135 MiB)
    // = ~675 MiB total, leaving comfortable RAM for the MoE cache + DFlash on 8 GB M2.
    cparams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;
    if (kvCacheType == 2) {
        cparams.type_k = GGML_TYPE_Q4_0;
        cparams.type_v = GGML_TYPE_Q4_0;
        _kvCacheLabel = @"Q4_0";
    } else if (kvCacheType == 1) {
        cparams.type_k = GGML_TYPE_Q8_0;
        cparams.type_v = GGML_TYPE_Q8_0;
        _kvCacheLabel = @"Q8_0";
    } else {
        cparams.type_k = GGML_TYPE_F16;
        cparams.type_v = GGML_TYPE_F16;
        _kvCacheLabel = @"F16";
    }

    _ctx = llama_init_from_model(_model, cparams);
    if (_ctx == nullptr) {
        // Graceful fallback if the architecture rejects Q4/Q8 V-cache or FA.
        bridgeLog([NSString stringWithFormat:@"bridge: KV=%@ + FA failed, falling back to F16", _kvCacheLabel]);
        cparams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO;
        cparams.type_k = GGML_TYPE_F16;
        cparams.type_v = GGML_TYPE_F16;
        cparams.moe_cache_size = 0;
        cparams.moe_cache_cpu_share = 0.0f;
        _activeMoeCacheMB = 0;
        _activeMoeCpuShare = 0.0f;
        _kvCacheLabel = @"F16";
        _ctx = llama_init_from_model(_model, cparams);
    }
    if (_ctx == nullptr) {
        llama_model_free(_model);
        _model = nullptr;
        if (error) *error = [NSError errorWithDomain:@"PocketLLM" code:2
            userInfo:@{NSLocalizedDescriptionKey: @"failed to create context"}];
        return nil;
    }

#ifdef POCKET_HAS_DFLASH
    _modelDft = nullptr;
    _ctxDft = nullptr;
    _spec = nullptr;
    _draftMax = clampedDraftMax;
    if (wantDFlash && dflashPath.fileSystemRepresentation != NULL) {
        const char *dpath = dflashPath.fileSystemRepresentation;
        llama_model_params mpd = llama_model_default_params();
        mpd.load_mode = LLAMA_LOAD_MODE_MMAP;
        // Pin the ~411 MiB DFlash draft model on Metal GPU when GPU is active.
        mpd.n_gpu_layers = _usingGpu ? 999 : 0;
        _modelDft = llama_model_load_from_file(dpath, mpd);
        if (_modelDft != nullptr) {
            llama_context_params cpd = llama_context_default_params();
            cpd.n_ctx = (uint32_t)contextSize;
            cpd.n_batch = (uint32_t)batchSize;
            cpd.n_ubatch = (uint32_t)batchSize;
            cpd.n_threads = effectiveThreads;
            cpd.n_threads_batch = effectiveThreads;
            cpd.n_rs_seq = 0;
            cpd.ctx_other = _ctx;
            cpd.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;
            cpd.type_k = GGML_TYPE_Q8_0;
            cpd.type_v = GGML_TYPE_Q8_0;
            _ctxDft = llama_init_from_model(_modelDft, cpd);
            if (_ctxDft != nullptr) {
                common_params_speculative sp;
                sp.types = common_speculative_types_from_gguf(dpath);
                if (sp.types.empty()) {
                    sp.types = { COMMON_SPECULATIVE_TYPE_DRAFT_DFLASH };
                }
                sp.draft.n_max = _draftMax;
                sp.draft.n_min = 0;
                sp.draft.p_min = 0.0f;
                sp.draft.backend_sampling = false;
                sp.draft.ctx_tgt = _ctx;
                sp.draft.ctx_dft = _ctxDft;
                sp.draft.mparams.path = dpath;
                _spec = common_speculative_init(sp, 1);
            }
            if (_spec != nullptr) {
                _usingDFlash = YES;
            } else {
                bridgeLog(@"bridge: DFlash init failed — continuing without speculative decoding");
                if (_ctxDft) { llama_free(_ctxDft); _ctxDft = nullptr; }
                if (_modelDft) { llama_model_free(_modelDft); _modelDft = nullptr; }
            }
        } else {
            bridgeLog(@"bridge: failed to load DFlash draft model — continuing without speculative decoding");
        }
    }
#endif

    _lastTokens.clear();
    _lastCachedTokens = 0;
    _lastContextOverflow = NO;
    bridgeLog([NSString stringWithFormat:@"bridge: context ready arch=%@ qwen4=%d ctx=%d batch=%d threads=%d/%d kv=%@ lazy=%d ple_cpu=%d moe_cache_mb=%d moe_cpu_share=%.2f dflash=%d(max=%d) mtp=%d",
               _modelArchitecture, (int)_isQwen4, contextSize, batchSize, effectiveThreads, hwThreads, _kvCacheLabel,
               (int)_activeLazyMode, (int)pleOnCpu, _activeMoeCacheMB, _activeMoeCpuShare,
               (int)_usingDFlash, (int)clampedDraftMax, (int)loadMtp]);
    return self;
}

- (void)clearKVCache {
    std::lock_guard<std::mutex> lock(_busy);
    if (_ctx) {
        llama_memory_clear(llama_get_memory(_ctx), true);
    }
#ifdef POCKET_HAS_DFLASH
    if (_ctxDft) {
        llama_memory_clear(llama_get_memory(_ctxDft), true);
    }
#endif
    _lastTokens.clear();
    _lastCachedTokens = 0;
    _lastContextOverflow = NO;
    bridgeLog(@"bridge: KV cache cleared");
}

- (int32_t)lastCachedTokens { return _lastCachedTokens; }
- (NSString *)kvCacheLabel { return _kvCacheLabel ?: @"F16"; }
- (NSString *)modelArchitecture { return _modelArchitecture ?: @"unknown"; }
- (BOOL)isQwen4 { return _isQwen4; }
- (int32_t)activeMoeCacheMB { return _activeMoeCacheMB; }
- (float)activeMoeCpuShare { return _activeMoeCpuShare; }
- (int32_t)activeThreads { return _activeThreads; }
- (BOOL)usingDFlash { return _usingDFlash; }
- (int32_t)lastDraftAccepted { return _lastDraftAccepted; }
- (int32_t)lastDraftTotal { return _lastDraftTotal; }
- (float)lastAcceptLength { return _lastAcceptLength; }
- (BOOL)activeLazyMode { return _activeLazyMode; }
- (BOOL)lastContextOverflow { return _lastContextOverflow; }

- (void)dealloc {
    if (_vision) mtmd_free(_vision);
#ifdef POCKET_HAS_DFLASH
    if (_spec) common_speculative_free(_spec);
    if (_ctxDft) llama_free(_ctxDft);
    if (_modelDft) llama_model_free(_modelDft);
#endif
    if (_ctx) llama_free(_ctx);
    if (_model) llama_model_free(_model);
}

- (int32_t)contextLength {
    return _ctx ? (int32_t)llama_n_ctx(_ctx) : 0;
}

- (nullable NSString *)applyTemplate:(NSArray<NSArray<NSString *> *> *)messages {
    if (!_ctx || messages.count == 0) return nil;
    std::vector<llama_chat_message> msgs;
    msgs.reserve(messages.count);
    std::vector<std::string> storage;
    storage.reserve(messages.count * 2);
    for (NSArray<NSString *> *pair in messages) {
        if (pair.count < 2) continue;
        storage.push_back(pair[0].UTF8String ?: "");
        storage.push_back(pair[1].UTF8String ?: "");
        msgs.push_back(llama_chat_message{storage[storage.size() - 2].c_str(),
                                          storage[storage.size() - 1].c_str()});
    }
    std::vector<char> buffer(8192);
    int32_t written = -1;
    while (buffer.size() <= (1u << 22)) {
        written = llama_chat_apply_template(nullptr, msgs.data(), msgs.size(), true,
                                            buffer.data(), (int32_t)buffer.size());
        if (written >= 0 && (size_t)written < buffer.size() - 1) break;
        buffer.resize(buffer.size() * 2);
    }
    if (written < 0 || (size_t)written >= buffer.size()) return nil;
    buffer[(size_t)written] = '\0';
    return [NSString stringWithUTF8String:buffer.data()];
}

#pragma mark - Vision (mmproj)

+ (NSString *)visionMarker {
    const char *m = mtmd_default_marker();
    return (m != nullptr) ? @(m) : @"";
}

- (BOOL)loadVisionWithMmprojPath:(NSString *)path error:(NSError **_Nullable)error {
    if (!_model) {
        if (error) *error = [NSError errorWithDomain:@"LlamaBridge" code:2
            userInfo:@{NSLocalizedDescriptionKey: @"no model loaded"}];
        return NO;
    }
    if (_vision) {
        mtmd_free(_vision);
        _vision = nullptr;
    }
    mtmd_context_params params = mtmd_context_params_default();
    // Let the encoder use the GPU when the build has a backend. This was pinned
    // to CPU for the simulator slice, which no longer exists; on device it made
    // a single image take minutes to encode. CPU-only builds still get false.
    params.use_gpu = LlamaSupportsGpuOffload();
    params.print_timings = false;
    params.n_threads = 4;

    bridgeLog(@"bridge: loading mmproj");
    _vision = mtmd_init_from_file(path.UTF8String, _model, params);
    if (!_vision) {
        if (error) *error = [NSError errorWithDomain:@"LlamaBridge" code:3
            userInfo:@{NSLocalizedDescriptionKey: @"could not load mmproj"}];
        return NO;
    }
    if (!mtmd_support_vision(_vision)) {
        if (error) *error = [NSError errorWithDomain:@"LlamaBridge" code:4
            userInfo:@{NSLocalizedDescriptionKey: @"mmproj reports no vision support"}];
        return NO;
    }
    return YES;
}

- (BOOL)supportsVision {
    return _vision != nullptr && mtmd_support_vision(_vision);
}

- (NSInteger)lastVisionTokens {
    return _lastVisionTokens;
}

- (void)describeImage:(NSString *)imagePath
               prompt:(NSString *)prompt
            maxTokens:(int)maxTokens
              onToken:(void (^)(NSString *))onToken
           completion:(void (^)(BOOL, NSString *_Nullable))completion {
    // Logged before the guard and before the mutex: if the lock is held by a
    // generation in flight this call blocks here, and any logging placed after
    // the lock would be invisible for exactly that case.
    bridgeLog(@"bridge: describe entered");
    llama_log_set(llamaLogBridge, nullptr);
    if (!_vision || !_ctx) {
        bridgeLog(@"bridge: no vision context");
        completion(NO, @"vision not loaded");
        return;
    }
    bridgeLog(@"bridge: waiting for busy lock");
    std::lock_guard<std::mutex> lock(_busy);
    bridgeLog(@"bridge: busy lock acquired");
    _stopGen.store(false);

    std::string text = prompt.UTF8String ?: "";
    // The marker is where the image tokens are spliced in; without it the
    // bitmap is never referenced by the prompt at all.
    const char *marker = mtmd_default_marker();
    if (marker && text.find(marker) == std::string::npos) {
        text = std::string(marker) + "\n" + text;
    }

    mtmd_helper_bitmap_wrapper wrap =
        mtmd_helper_bitmap_init_from_file(_vision, imagePath.UTF8String, false, mtmd_helper_init_opt_default());
    if (wrap.bitmap == nullptr) {
        completion(NO, @"could not decode image");
        return;
    }

    bridgeLog(@"bridge: bitmap decoded, tokenizing");
    mtmd_input_chunks *chunks = mtmd_input_chunks_init();
    const mtmd_bitmap *bitmaps[1] = { wrap.bitmap };
    mtmd_input_text input;
    input.text = text.c_str();
    // text_len is a separate field and is NOT derived from text: leaving it
    // uninitialised made mtmd tokenise a garbage-length string, which is what
    // surfaced as "tokenize failed".
    input.text_len = text.size();
    input.add_special = true;
    input.parse_special = true;

    bridgeLog([NSString stringWithFormat:@"bridge: tokenizing chars=%zu", input.text_len]);
    if (mtmd_tokenize(_vision, chunks, &input, bitmaps, 1) != 0) {
        mtmd_input_chunks_free(chunks);
        completion(NO, @"tokenize failed");
        return;
    }

    // Start from an empty cache. A previous text generation leaves tokens in the
    // KV while mtmd begins from n_past = 0, and the stale entries are enough to
    // make the image batch fail to evaluate.
    bridgeLog([NSString stringWithFormat:@"bridge: tokenized chunks=%zu, eval starting", mtmd_input_chunks_size(chunks)]);
    llama_memory_clear(llama_get_memory(_ctx), true);
#ifdef POCKET_HAS_DFLASH
    if (_ctxDft) {
        llama_memory_clear(llama_get_memory(_ctxDft), true);
    }
#endif
    _lastTokens.clear();
    _lastCachedTokens = 0;

    llama_pos n_past = 0;
    const int32_t n_batch = 512;
    const uint32_t n_ctx_now = llama_n_ctx(_ctx);
    const size_t n_chunks = mtmd_input_chunks_size(chunks);
    if (mtmd_helper_eval_chunks(_vision, _ctx, chunks, n_past, 0, n_batch, true, &n_past) != 0) {
        // Carry the context size in the message: this call fails when the image
        // tokens do not fit, and without the numbers the reason is invisible.
        NSString *why = [NSString stringWithFormat:
            @"failed to evaluate the image prompt (n_ctx=%u, n_batch=%d, chunks=%zu) — "
            @"an image prompt needs a larger context than plain text",
            n_ctx_now, n_batch, n_chunks];
        mtmd_input_chunks_free(chunks);
        completion(NO, why);
        return;
    }
    bridgeLog([NSString stringWithFormat:@"bridge: eval done n_past=%d", (int)n_past]);
    _lastVisionTokens = (NSInteger)n_past;
    mtmd_input_chunks_free(chunks);

    const llama_vocab *vocab = llama_model_get_vocab(_model);
    bridgeLog(@"bridge: decode starting");
    int produced = 0;
    for (; produced < maxTokens; produced++) {
        if (_stopGen.load()) break;
        const float *logits = llama_get_logits_ith(_ctx, -1);
        if (!logits) break;
        const int n_vocab = llama_vocab_n_tokens(vocab);
        llama_token best = 0;
        float bestScore = logits[0];
        for (int i = 1; i < n_vocab; i++) {
            if (logits[i] > bestScore) { bestScore = logits[i]; best = i; }
        }
        if (llama_vocab_is_eog(vocab, best)) break;

        char piece[256];
        const int n = llama_token_to_piece(vocab, best, piece, (int32_t)sizeof(piece), 0, true);
        if (n > 0) {
            NSString *pieceStr = [[NSString alloc] initWithBytes:piece length:(NSUInteger)n
                                                         encoding:NSUTF8StringEncoding];
            if (pieceStr) onToken(pieceStr);
        }
        llama_batch batch = llama_batch_get_one(&best, 1);
        if (llama_decode(_ctx, batch) != 0) break;
    }
    completion(YES, nil);
}

- (void)stop {
    _stopGen.store(true);
}

- (void)generate:(NSString *)prompt
       maxTokens:(int)maxTokens
      temperature:(float)temperature
             topP:(float)topP
             topK:(int)topK
          onToken:(void (^)(NSString *))onToken
       completion:(void (^)(int, int, BOOL))completion {
    [self generate:prompt
         maxTokens:maxTokens
       temperature:temperature
              topP:topP
              topK:topK
     allowTruncate:YES
           onToken:onToken
        completion:^(int promptTokens, int cachedTokens, int generatedTokens, BOOL stopped, BOOL overflow) {
        (void)cachedTokens;
        (void)overflow;
        if (completion) completion(promptTokens, generatedTokens, stopped);
    }];
}

- (void)generate:(NSString *)prompt
       maxTokens:(int)maxTokens
      temperature:(float)temperature
             topP:(float)topP
             topK:(int)topK
    allowTruncate:(BOOL)allowTruncate
          onToken:(void (^)(NSString *))onToken
       completion:(void (^)(int, int, int, BOOL, BOOL))completion {
    if (!_ctx || !onToken || !completion) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (!self->_busy.try_lock()) { completion(0, 0, 0, NO, NO); return; }
        struct BusyUnlock { std::mutex &m; ~BusyUnlock() { m.unlock(); } } unlock{self->_busy};
        self->_stopGen.store(false);
        self->_lastContextOverflow = NO;

        const llama_vocab *vocab = llama_model_get_vocab(self->_model);
        const int nCtx = (int)llama_n_ctx(self->_ctx);
        std::string text = prompt.UTF8String ?: "";

        std::vector<llama_token> tokens = tokenize(vocab, text);
        int nPrompt = (int)tokens.size();
        if (nPrompt >= nCtx) {
            if (!allowTruncate) {
                self->_lastContextOverflow = YES;
                self->_lastCachedTokens = 0;
                completion(nPrompt, 0, 0, NO, YES);
                return;
            }
            const int keep = nCtx - 16;
            if (keep <= 0) {
                nPrompt = 0; // degenerate context; decode check below fails cleanly
            } else {
                const size_t start = (!tokens.empty() && tokens.front() == llama_vocab_bos(vocab)) ? 1 : 0;
                const size_t overflow = tokens.size() - (size_t)keep;
                if (overflow > 0 && start + overflow < tokens.size()) {
                    tokens.erase(tokens.begin() + (long)start, tokens.begin() + (long)(start + overflow));
                }
                nPrompt = (int)tokens.size();
            }
        }

        // Longest-common-prefix KV cache reuse: matches Kimi Harness's
        // append-only epoch layout so unchanged system prompt + checkpoint +
        // prior tool turns skip prefill completely.
        llama_memory_t mem = llama_get_memory(self->_ctx);
#ifdef POCKET_HAS_DFLASH
        llama_memory_t memDft = self->_ctxDft ? llama_get_memory(self->_ctxDft) : nullptr;
#endif
        size_t common = 0;
        const size_t maxCommon = std::min(self->_lastTokens.size(), tokens.size());
        while (common < maxCommon && self->_lastTokens[common] == tokens[common]) {
            common++;
        }
        // Always evaluate at least 1 token so logits[-1] is valid for sampling.
        if (common > 0 && common == tokens.size()) {
            common--;
        }
        if (common > 0) {
            bool rolled = llama_memory_seq_rm(mem, 0, (llama_pos)common, -1);
#ifdef POCKET_HAS_DFLASH
            if (rolled && memDft != nullptr) {
                rolled = llama_memory_seq_rm(memDft, 0, (llama_pos)common, -1);
            }
#endif
            if (!rolled) {
                // Recurrent/hybrid layers (e.g. Gated DeltaNet) may reject
                // partial mid-sequence rollback; fall back cleanly to full eval.
                llama_memory_clear(mem, true);
#ifdef POCKET_HAS_DFLASH
                if (memDft != nullptr) llama_memory_clear(memDft, true);
#endif
                common = 0;
            }
        } else {
            llama_memory_clear(mem, true);
#ifdef POCKET_HAS_DFLASH
            if (memDft != nullptr) llama_memory_clear(memDft, true);
#endif
        }
        self->_lastCachedTokens = (int32_t)common;
        self->_lastDraftAccepted = 0;
        self->_lastDraftTotal = 0;
        self->_lastAcceptLength = 1.0f;

        llama_sampler *sampler = llama_sampler_chain_init(llama_sampler_chain_default_params());
        if (temperature <= 0.0f) {
            llama_sampler_chain_add(sampler, llama_sampler_init_greedy());
        } else {
            if (topK > 0) llama_sampler_chain_add(sampler, llama_sampler_init_top_k(topK));
            if (topP < 1.0f) llama_sampler_chain_add(sampler, llama_sampler_init_top_p(topP, 1));
            llama_sampler_chain_add(sampler, llama_sampler_init_temp_ext(temperature, 0.0f, 1.0f));
            llama_sampler_chain_add(sampler, llama_sampler_init_dist(0xFFFFFFFFu));
        }

        // Chunked prompt eval starting at `common` (only the uncached suffix!).
        const int nBatch = (int)llama_n_batch(self->_ctx);
        bool promptOk = nPrompt > 0;
#ifdef POCKET_HAS_DFLASH
        bool specActive = (self->_spec != nullptr && self->_ctxDft != nullptr);
        std::unique_ptr<common_batch> cbatch;
        if (specActive) {
            cbatch = std::make_unique<common_batch>(self->_ctx);
        }
        auto evalSpecBatch = [&](const llama_token *ids, int count, llama_pos startPos, bool allLogits) -> bool {
            cbatch->clear();
            for (int k = 0; k < count; ++k) {
                cbatch->add(ids[k], startPos + k, 0, allLogits || k == count - 1);
            }
            if (llama_process(self->_ctx, LLAMA_PROCESS_TYPE_DECODE, cbatch->get()) != 0) {
                return false;
            }
            if (!common_speculative_process(self->_spec, *cbatch)) {
                return false;
            }
            return true;
        };
#endif

        for (int i = (int)common; promptOk && i < nPrompt; i += nBatch) {
            const int chunk = std::min(nBatch, nPrompt - i);
#ifdef POCKET_HAS_DFLASH
            if (specActive) {
                if (!evalSpecBatch(tokens.data() + i, chunk, (llama_pos)i, false)) {
                    promptOk = false;
                }
                continue;
            }
#endif
            if (llama_decode(self->_ctx, llama_batch_get_one(tokens.data() + i, chunk)) != 0) {
                promptOk = false;
            }
        }
        if (!promptOk) {
            llama_memory_clear(mem, true);
#ifdef POCKET_HAS_DFLASH
            if (memDft != nullptr) llama_memory_clear(memDft, true);
#endif
            self->_lastTokens.clear();
            self->_lastCachedTokens = 0;
            llama_sampler_free(sampler);
            completion(0, 0, 0, NO, NO);
            return;
        }
        self->_lastTokens = tokens;

        std::string pending;
        bool cancelled = false;
        int nGenerated = 0;
        const int remainingCtx = std::max(0, nCtx - nPrompt);
        // maxTokens <= 0 means Unlimited: generate until EOS or context window full.
        int effectiveMax = (maxTokens <= 0) ? remainingCtx : std::min(maxTokens, remainingCtx);

        auto emitPiece = [&](llama_token tok) {
            std::vector<char> pieceBuf(64);
            int nPiece = llama_token_to_piece(vocab, tok, pieceBuf.data(), (int)pieceBuf.size(), 0, true);
            if (nPiece > (int)pieceBuf.size()) {
                pieceBuf.resize((size_t)nPiece);
                nPiece = llama_token_to_piece(vocab, tok, pieceBuf.data(), (int)pieceBuf.size(), 0, true);
            }
            if (nPiece > 0) {
                pending.append(pieceBuf.data(), (size_t)nPiece);
                size_t offset = 0;
                while (offset < pending.size()) {
                    size_t seq = utf8SequenceLength((unsigned char)pending[offset]);
                    if (offset + seq > pending.size()) break;
                    NSString *chunk = [[NSString alloc] initWithBytes:pending.data() + offset
                                                               length:seq encoding:NSUTF8StringEncoding];
                    if (chunk) onToken(chunk);
                    offset += seq;
                }
                pending.erase(0, offset);
            }
        };

#ifdef POCKET_HAS_DFLASH
        if (specActive && effectiveMax > 0 && nPrompt < nCtx) {
            common_speculative_begin(self->_spec, 0, self->_lastTokens);
            llama_pos curPos = (llama_pos)nPrompt;
            int draftAcceptedTotal = 0;
            int draftProposedTotal = 0;
            int targetPasses = 0;

            llama_token idLast = llama_sampler_sample(sampler, self->_ctx, -1);
            if (!llama_vocab_is_eog(vocab, idLast)) {
                llama_sampler_accept(sampler, idLast);
                emitPiece(idLast);
                nGenerated++;
                self->_lastTokens.push_back(idLast);

                bool hitEog = false;
                while (nGenerated < effectiveMax && curPos + 1 < nCtx && !hitEog) {
                    if (self->_stopGen.load()) { cancelled = true; break; }

                    const int room = std::min(effectiveMax - nGenerated, (int)(nCtx - curPos - 1));
                    const int nCanDraft = std::min(self->_draftMax, std::max(0, room - 1));
                    llama_tokens drafted;
                    if (nCanDraft > 0) {
                        auto &dp = common_speculative_get_draft_params(self->_spec, 0);
                        dp.drafting = true;
                        dp.n_max = nCanDraft;
                        dp.pos0 = curPos;
                        dp.id_last = idLast;
                        dp.prompt = &self->_lastTokens;
                        dp.result = &drafted;
                        dp.result_q = nullptr;
                        dp.temp = temperature > 0.0f ? temperature : 0.0f;
                        dp.seed = LLAMA_DEFAULT_SEED;
                        common_speculative_draft(self->_spec);
                        if (!llama_memory_seq_rm(memDft, 0, curPos, -1)) {
                            bridgeLog(@"bridge: DFlash noise-block rollback failed; ending turn cleanly");
                            break;
                        }
                        if ((int)drafted.size() > nCanDraft) {
                            drafted.resize((size_t)nCanDraft);
                        }
                    }

                    std::vector<llama_token> verify;
                    verify.reserve(1 + drafted.size());
                    verify.push_back(idLast);
                    for (llama_token dt : drafted) verify.push_back(dt);

                    draftProposedTotal += (int)drafted.size();
                    if (!evalSpecBatch(verify.data(), (int)verify.size(), curPos, true)) {
                        break;
                    }
                    targetPasses++;

                    int accepted = 0;
                    llama_token nextTok = 0;
                    bool verifiedAll = true;
                    for (int j = 0; j < (int)drafted.size(); ++j) {
                        llama_token pred = llama_sampler_sample(sampler, self->_ctx, j);
                        if (pred == drafted[j]) {
                            llama_sampler_accept(sampler, pred);
                            accepted++;
                        } else {
                            llama_sampler_accept(sampler, pred);
                            nextTok = pred;
                            verifiedAll = false;
                            break;
                        }
                    }
                    if (verifiedAll) {
                        nextTok = llama_sampler_sample(sampler, self->_ctx, (int)drafted.size());
                        llama_sampler_accept(sampler, nextTok);
                    }

                    // Roll back rejected suffix in both target (via n_rs_seq) and draft caches.
                    const llama_pos keepEnd = curPos + 1 + accepted;
                    if (accepted < (int)drafted.size()) {
                        if (!llama_memory_seq_rm(mem, 0, keepEnd, -1) ||
                            !llama_memory_seq_rm(memDft, 0, keepEnd, -1)) {
                            // Clear both so the next turn starts clean instead of misaligned.
                            llama_memory_clear(mem, true);
                            llama_memory_clear(memDft, true);
                            self->_lastTokens.clear();
                            break;
                        }
                    }
                    common_speculative_accept(self->_spec, 0, (uint16_t)accepted);
                    draftAcceptedTotal += accepted;
                    curPos = keepEnd;

                    for (int j = 0; j < accepted; ++j) {
                        if (llama_vocab_is_eog(vocab, drafted[j])) {
                            hitEog = true;
                            break;
                        }
                        emitPiece(drafted[j]);
                        nGenerated++;
                        self->_lastTokens.push_back(drafted[j]);
                        if (self->_stopGen.load()) { cancelled = true; break; }
                    }
                    if (hitEog || cancelled) break;

                    if (llama_vocab_is_eog(vocab, nextTok)) {
                        hitEog = true;
                        break;
                    }
                    emitPiece(nextTok);
                    nGenerated++;
                    self->_lastTokens.push_back(nextTok);
                    idLast = nextTok;
                }

                // Flush the final emitted token into KV/draft caches so the next turn's
                // longest-common-prefix match aligns with `self->_lastTokens`.
                if (!cancelled && !hitEog && curPos < nCtx && !self->_lastTokens.empty()) {
                    if (!evalSpecBatch(&idLast, 1, curPos, false)) {
                        self->_lastTokens.pop_back();
                    }
                }
            }
            self->_lastDraftAccepted = draftAcceptedTotal;
            self->_lastDraftTotal = draftProposedTotal;
            self->_lastAcceptLength = targetPasses > 0 ? ((float)nGenerated / (float)targetPasses) : 1.0f;
        } else
#endif
        {
            for (int i = 0; i < effectiveMax && nPrompt + nGenerated < nCtx; i++) {
                if (self->_stopGen.load()) { cancelled = true; break; }

                llama_token tok = llama_sampler_sample(sampler, self->_ctx, -1);
                if (llama_vocab_is_eog(vocab, tok)) break;
                llama_sampler_accept(sampler, tok);

                emitPiece(tok);
                nGenerated++;
                if (self->_stopGen.load()) { cancelled = true; break; }
                llama_batch batch = llama_batch_get_one(&tok, 1);
                if (llama_decode(self->_ctx, batch) != 0) break;
                self->_lastTokens.push_back(tok);
            }
        }

        if (!pending.empty() && !cancelled) {
            NSString *chunk = [[NSString alloc] initWithBytes:pending.data()
                                                       length:pending.size() encoding:NSUTF8StringEncoding];
            if (chunk) onToken(chunk);
        }

        llama_sampler_free(sampler);
        completion(nPrompt, (int)common, nGenerated, cancelled, NO);
    });
}

@end
