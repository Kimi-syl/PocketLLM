#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// ObjC++ wrapper over llama.cpp for on-device inference on iOS.
/// Mirrors the Android JNI bridge (llama_jni.cpp): one context per model,
/// serialized generation, cooperative stop.

#if defined(__cplusplus)
extern "C" {
#endif
BOOL LlamaSupportsGpuOffload(void);
void LlamaGlobalInit(void);
/// Tears down the global llama backend, including the ggml-Metal device, so the
/// GPU is genuinely free for stable-diffusion. The reverse of LlamaGlobalInit;
/// safe to call when nothing is loaded.
void LlamaBackendFree(void);
#if defined(__cplusplus)
}
#endif

@interface LlamaContext : NSObject

/// Lets Swift hand the bridge the exact path of the app log, so the native
/// writer cannot diverge from the one the Logs tab reads.
+ (void)setLogPath:(NSString *)path;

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
                    error:(NSError * _Nullable * _Nullable)error;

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
                    error:(NSError * _Nullable * _Nullable)error;

- (nullable instancetype)initWithModelPath:(NSString *)path
                               contextSize:(int32_t)contextSize
                                 batchSize:(int32_t)batchSize
                                   threads:(int)threads
                                nGpuLayers:(int32_t)nGpuLayers
                               kvCacheType:(int32_t)kvCacheType
                    error:(NSError * _Nullable * _Nullable)error;

/// Backwards-compatible initializer using Q8_0 KV cache when Flash Attention is enabled.
- (nullable instancetype)initWithModelPath:(NSString *)path
                               contextSize:(int32_t)contextSize
                                 batchSize:(int32_t)batchSize
                                   threads:(int)threads
                                nGpuLayers:(int32_t)nGpuLayers
                    error:(NSError * _Nullable * _Nullable)error;

/// messages: array of @[role, content] pairs; returns the rendered prompt.
- (nullable NSString *)applyTemplate:(NSArray<NSArray<NSString *> *> *)messages;

/// Clears the KV cache and resets prefix-reuse tracking (call on epoch rollover
/// or session switch so cache hit metrics stay exact).
- (void)clearKVCache;

/// Tokens reused from the previous turn's KV cache via longest-common-prefix matching.
@property (nonatomic, readonly) int32_t lastCachedTokens;
/// Active KV cache quantization label ("F16", "Q8_0", or "Q4_0").
@property (nonatomic, readonly) NSString *kvCacheLabel;
/// Detected GGUF `general.architecture` (e.g. "qwen4exp", "qwen3", "llama").
@property (nonatomic, readonly) NSString *modelArchitecture;
/// YES when the loaded checkpoint uses a Qwen4 / Qwen4exp MoE+PLE architecture.
@property (nonatomic, readonly) BOOL isQwen4;
/// Active MoE expert device cache size in MiB (0 = disabled).
@property (nonatomic, readonly) int32_t activeMoeCacheMB;
/// Active CPU share for concurrent MoE miss execution alongside Metal GPU (0..0.5).
@property (nonatomic, readonly) float activeMoeCpuShare;
/// Effective CPU thread count after reserving spare cores for concurrent Metal+CPU MoE overlap.
@property (nonatomic, readonly) int32_t activeThreads;
/// YES when a companion DFlash / DFlash2 speculative draft model is loaded and active.
@property (nonatomic, readonly) BOOL usingDFlash;
/// Speculative draft tokens accepted during the last generation.
@property (nonatomic, readonly) int32_t lastDraftAccepted;
/// Speculative draft tokens proposed during the last generation.
@property (nonatomic, readonly) int32_t lastDraftTotal;
/// Average tokens produced per target forward pass on the last generation (1.0 without DFlash).
@property (nonatomic, readonly) float lastAcceptLength;
/// YES when lazy on-demand mmap row reads (`LLAMA_LAZY_MODE_ON`) are enabled.
@property (nonatomic, readonly) BOOL activeLazyMode;
/// YES when the last generate call rejected an overflowing prompt instead of truncating.
@property (nonatomic, readonly) BOOL lastContextOverflow;

- (void)generate:(NSString *)prompt
       maxTokens:(int)maxTokens
      temperature:(float)temperature
             topP:(float)topP
             topK:(int)topK
    allowTruncate:(BOOL)allowTruncate
          onToken:(void (^)(NSString *piece))onToken
       completion:(void (^)(int promptTokens, int cachedTokens, int generatedTokens, BOOL stopped, BOOL overflow))completion;

- (void)generate:(NSString *)prompt
       maxTokens:(int)maxTokens
      temperature:(float)temperature
             topP:(float)topP
             topK:(int)topK
          onToken:(void (^)(NSString *piece))onToken
       completion:(void (^)(int promptTokens, int generatedTokens, BOOL stopped))completion;

/// Loads the mmproj (projection) file that gives a text model vision, the
/// llama.cpp equivalent of sd's text encoder. Mirrors loadVision in llama_jni.
/// The placeholder mtmd substitutes for the image tokens (e.g. <__media__>).
/// Needed on the Swift side so the marker can be placed inside the user turn
/// before the chat template is applied.
+ (NSString *)visionMarker;

- (BOOL)loadVisionWithMmprojPath:(NSString *)path error:(NSError * _Nullable * _Nullable)error;

/// YES when an mmproj was loaded and reports image support.
@property (nonatomic, readonly) BOOL supportsVision;

/// Runs one image+text turn and streams the answer. The prompt is prefixed with
/// the engine's image marker so the bitmap lands where the model expects it.
/// Tokens evaluated for the last image prompt, including the image tokens.
/// A value barely larger than the text suggests the bitmap was never spliced in.
@property (nonatomic, readonly) NSInteger lastVisionTokens;

- (void)describeImage:(NSString *)imagePath
               prompt:(NSString *)prompt
            maxTokens:(int)maxTokens
              onToken:(void (^)(NSString *piece))onToken
           completion:(void (^)(BOOL ok, NSString * _Nullable error))completion;

- (void)stop;
- (int32_t)contextLength;

/// YES when the model was loaded with its layers offloaded to the GPU.
@property (nonatomic, readonly) BOOL usingGpu;

@end

NS_ASSUME_NONNULL_END
