import Foundation
import UIKit

/// On-device inference through the selected local backend.
final class LocalEngine: ObservableObject {
    /// Shared instance so Chat and Kimi Agent reuse the same loaded model and KV cache.
    static let shared = LocalEngine()

    @Published var state: String = "no model loaded"

    /// Time to first token of the last generation, in seconds.
    @Published var lastTTFT: Double = 0
    /// Decode rate of the last generation, in tokens per second.
    @Published var lastTokensPerSecond: Double = 0
    /// Tokens emitted by the last generation.
    @Published var lastTokenCount: Int = 0
    /// Prompt tokens reused via longest-common-prefix KV cache hit.
    @Published var lastCachedTokens: Int = 0
    /// Active KV cache quantization label ("F16", "Q8_0", "Q4_0").
    @Published var kvCacheLabel: String = "Q8_0"
    /// Filename of the currently loaded GGUF model (for harness usage logs).
    @Published private(set) var loadedModelName: String = "local-model"
    /// Detected GGUF architecture (e.g. "qwen4exp").
    @Published private(set) var modelArchitecture: String = ""
    /// True when the loaded checkpoint is a Qwen4 MoE + PLE model.
    @Published private(set) var isQwen4Model: Bool = false
    /// Active MoE expert device cache size in MiB.
    @Published private(set) var activeMoeCacheMB: Int = 0
    /// Active CPU share of MoE cache misses run concurrently with Metal GPU.
    @Published private(set) var activeMoeCpuShare: Double = 0
    /// Effective CPU threads after reserving spare cores for Metal+CPU overlap.
    @Published private(set) var activeThreads: Int = 0
    /// True when a companion DFlash / DFlash2 speculative drafter is active.
    @Published private(set) var usingDFlash: Bool = false
    /// Filename of the loaded DFlash draft GGUF, if any.
    @Published private(set) var dflashName: String?
    /// Last turn's average tokens produced per target forward pass (1.0 without DFlash).
    @Published private(set) var lastDraftAcceptLen: Double = 1.0
    /// True when lazy on-demand mmap row reads (`LLAMA_LAZY_MODE_ON`) are enabled.
    @Published private(set) var activeLazyMode: Bool = true

    /// Offload every layer. llama.cpp treats a negative count as "all", but 999
    /// exceeds any model in this family and is what the Android bridge uses, so
    /// the two stay in step.
    static let allLayers = 999

    private var context: LlamaContext?
    #if POCKETMOE_STANDALONE
    private(set) var standalone: PocketMoEEngine?

    var usesPocketMoE: Bool { standalone != nil }
    func publishPocketStats(_ stats: PmoeStats, cache: PmoeCache?, from engine: PocketMoEEngine) {
        guard standalone === engine else { return }
        if let cache { activeMoeCacheMB = Int(cache.budget_bytes >> 20) }
        lastTTFT = Double(stats.first_token_us) / 1_000_000
        lastTokensPerSecond = stats.decode_us == 0 ? 0 : Double(stats.generated) * 1_000_000 / Double(stats.decode_us)
        lastTokenCount = Int(stats.generated)
        lastCachedTokens = Int(stats.cached)
        // Count direct passes during adaptive cooldown as well as guesses.
        let passes = stats.generated - min(stats.generated, stats.accepted)
        lastDraftAcceptLen = passes == 0 ? 1 : Double(stats.generated) / Double(passes)
    }
    func checkpointPocketMoE() { standalone?.checkpointOnExpiration() }
    func checkpointPocketMoEIfIdle() { standalone?.checkpointIfIdle() }
    #endif

    /// YES when a companion mmproj loaded and reported image support. Gate the
    /// attachment UI on this, not on the model's filename.
    @Published private(set) var supportsVision = false

    /// Name of the loaded projector, for display in the details panel.
    @Published private(set) var mmprojName: String?
    // Security scope is held for the context's whole lifetime: llama.cpp mmaps
    // the model file, so pages can fault in long after load() returns; stopping
    // the scope early can make later page-ins fail.
    private var securedURL: URL?
    private var securedActive = false

    private func releaseSecurityScope() {
        if securedActive { securedURL?.stopAccessingSecurityScopedResource() }
        securedActive = false
        securedURL = nil
    }

    init() {
        // The image engine frees us before it builds its own Metal context, so
        // the two ggml instances never hold a GPU at the same time.
        ComputeCoordinator.shared.registerTextEngine(.llama) { [weak self] in
            self?.unload()
        }
    }

    /// Drops the context and, with it, llama's Metal buffers and model weights.
    /// Called from the coordinator under the hand-off lock, so it must actually
    /// release the GPU before returning rather than scheduling the free.
    func unload() {
        guard isReady else { return }
        #if POCKETMOE_STANDALONE
        standalone?.drain()
        standalone = nil
        #endif
        let hadLlama = context != nil
        context = nil
        // The context free releases the model's buffers; the backend free
        // releases the ggml-Metal device itself, which is what the image engine
        // needs gone before it creates its own.
        if hadLlama { LlamaBackendFree() }
        releaseSecurityScope()
        appLog("unloaded so the image engine can take the GPU", source: "llama")
        // @Published mutations must reach SwiftUI on the main thread; the free
        // itself has already happened synchronously above.
        DispatchQueue.main.async {
            self.supportsVision = false
            self.mmprojName = nil
            self.usingDFlash = false
            self.dflashName = nil
            self.lastDraftAcceptLen = 1.0
            self.activeMoeCpuShare = 0
            self.activeThreads = 0
            self.state = "no model loaded"
        }
    }

    /// `gpuLayers` is 0 for CPU-only, `allLayers` for Metal. The bridge clamps it
    /// to what the build actually supports, so asking for Metal on the simulator
    /// (which has no Metal backend) silently yields a CPU load rather than a
    /// failure — the reported backend below is the truth.
    func load(url: URL, contextSize: Int32, threads: Int, gpuLayers: Int, kvCacheType: Int32? = nil) {
        // Native stage logs must land in the same file the Logs tab reads.
        LlamaContext.setLogPath(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("pocketllm.log").path)
        appLogMemory("pre-load", source: "llama")
        state = "loading…"
        supportsVision = false
        mmprojName = nil
        usingDFlash = false
        dflashName = nil
        lastDraftAcceptLen = 1.0
        appLog("loading…", source: "llama")
        #if POCKETMOE_STANDALONE
        standalone?.drain()
        standalone = nil
        #endif
        // Release the image engine first: its ggml-Metal copy must be gone before
        // llama builds its context, or llama_init_from_model aborts in
        // ggml_metal_buffer_is_shared.
        ComputeCoordinator.shared.freeImageEngine()
        releaseSecurityScope() // drop the previous model's scope, if any
        let securityScoped = url.startAccessingSecurityScopedResource()
        securedURL = url
        securedActive = securityScoped
        let effectiveKV = kvCacheType ?? Int32(AppSettings.shared.kvCacheType)
        let settings = AppSettings.shared
        let header = GGUFHeader.read(url)
        let dflashURL = settings.enableDFlash ? Self.companionDFlash(for: url) : nil
        #if POCKETMOE_STANDALONE
        let isPackedPmoe = url.pathExtension.lowercased() == "pmoe"
        let compactOnly = ModelStore.qwen4Continuation(for: url).map { $0.pathExtension != "gguf" } ?? false
        if isPackedPmoe || compactOnly || (PocketMoEEngine.requested && header?.architecture == "qwen4exp" &&
           Self.companionMmproj(for: url) == nil) {
            context = nil
            do {
                let adaptive = !UserDefaults.standard.bool(forKey: "settings.fixedPocketDraft")
                let engine = try PocketMoEEngine(url: url, draft: dflashURL, context: Int(contextSize),
                    cacheMiB: settings.moeCacheMB, draftMax: adaptive ? 0 : settings.draftMax)
                standalone = engine
                modelArchitecture = "qwen4exp"
                isQwen4Model = true
                loadedModelName = url.lastPathComponent
                kvCacheLabel = "Q4_0"
                usingDFlash = engine.draftName != nil
                dflashName = engine.draftName
                activeMoeCacheMB = engine.cacheReport().map { Int($0.budget_bytes >> 20) } ?? engine.cacheMiB
                activeMoeCpuShare = 0
                activeThreads = 0
                activeLazyMode = false
                lastCachedTokens = 0
                let packedTag = engine.isPacked ? " · Packed .pmoe" : ""
                state = "\(loadedModelName) · PocketMoE Metal\(packedTag) · cache up to \(engine.cacheMiB)M · ctx \(engine.capacity) · greedy"
            } catch {
                releaseSecurityScope()
                state = "PocketMoE load failed: \(error.localizedDescription)"
            }
            appLog(state, source: "PocketMoE")
            return
        }
        #endif
        LlamaGlobalInit()
        if header?.isQwen4 == true {
            let moeDesc = settings.moeCacheMB < 0 ? "auto" : "\(settings.moeCacheMB) MB"
            appLog("detected Qwen4 architecture (\(header?.architecture ?? "qwen4")) — PocketMoE lazy mmap + PLE/experts on CPU + MoE cache \(moeDesc) + CPU share \(Int(settings.moeCacheCpuShare * 100))% + DFlash \(dflashURL?.lastPathComponent ?? "none")", source: "llama")
        }
        do {
            // 512 batch keeps Metal/CPU compute scratch compact at 96k context
            // while saturating M2 GPU prefill.
            let ctx = try LlamaContext(modelPath: url.path,
                                       contextSize: contextSize,
                                       batchSize: 512,
                                       threads: Int32(threads),
                                       nGpuLayers: Int32(gpuLayers),
                                       kvCacheType: effectiveKV,
                                       lazyMode: settings.lazyMode,
                                       pleOnCpu: settings.pleOnCpu,
                                       moeCacheMB: Int32(settings.moeCacheMB),
                                       moeCacheCpuShare: Float(settings.moeCacheCpuShare),
                                       loadMtp: settings.loadMtp,
                                       dflashPath: dflashURL?.path,
                                       draftMax: Int32(settings.draftMax))
            context = ctx
            let backend = ctx.usingGpu ? "Metal" : "CPU"
            kvCacheLabel = ctx.kvCacheLabel
            loadedModelName = url.lastPathComponent
            modelArchitecture = ctx.modelArchitecture
            isQwen4Model = ctx.isQwen4
            activeMoeCacheMB = Int(ctx.activeMoeCacheMB)
            activeMoeCpuShare = Double(ctx.activeMoeCpuShare)
            activeThreads = Int(ctx.activeThreads)
            usingDFlash = ctx.usingDFlash
            dflashName = ctx.usingDFlash ? dflashURL?.lastPathComponent : nil
            activeLazyMode = ctx.activeLazyMode
            lastCachedTokens = 0
            let cpuTag = ctx.activeMoeCpuShare > 0 ? "+\(Int(ctx.activeMoeCpuShare * 100))%CPU(\(ctx.activeThreads)t)" : ""
            let dflashTag = ctx.usingDFlash ? " · DFlash(\(settings.draftMax))" : ""
            let qwenTag = ctx.isQwen4 ? " · PocketMoE \(ctx.activeMoeCacheMB)M\(cpuTag)\(dflashTag)" : dflashTag
            state = "\(url.lastPathComponent) · \(backend) · ctx \(ctx.contextLength()) · KV \(ctx.kvCacheLabel)\(qwenTag)"
            appLog(state, source: "llama")

            // Vision models ship as two files in one folder: the text model and
            // its projector. Loading the companion here means the attachment
            // button can be gated on the truth rather than on a name guess.
            if let mmproj = Self.companionMmproj(for: url) {
                do {
                    // Swift imports BOOL + NSError** as `throws -> Void`, treating
                    // the flag as the success indicator. The loader is called for
                    // its effect and the answer is read from supportsVision, which
                    // is the engine's own report rather than the return value.
                    try ctx.loadVision(withMmprojPath: mmproj.path)
                    supportsVision = ctx.supportsVision
                    mmprojName = mmproj.lastPathComponent
                    appLog(supportsVision
                           ? "vision: enabled via \(mmproj.lastPathComponent)"
                           : "vision: \(mmproj.lastPathComponent) loaded but reports no vision",
                           source: "llama")
                } catch {
                    appLog("vision: \(mmproj.lastPathComponent) failed — \(error.localizedDescription)",
                           source: "llama")
                }
            } else {
                appLog("vision: no mmproj beside \(url.lastPathComponent)", source: "llama")
            }
        } catch {
            releaseSecurityScope()
            // Surface the real reason — "load failed" gave users nothing.
            state = "load failed: \(error.localizedDescription)"
            appLog("load failed: \(error.localizedDescription)", source: "llama")
        }
    }

    var isReady: Bool {
        #if POCKETMOE_STANDALONE
        if standalone != nil { return true }
        #endif
        return context != nil
    }

    func clearKVCache() {
        #if POCKETMOE_STANDALONE
        standalone?.clear()
        #endif
        context?.clearKVCache()
        DispatchQueue.main.async {
            self.lastCachedTokens = 0
        }
    }

    struct AgentTurnResult {
        let ok: Bool
        let text: String
        let promptTokens: Int
        let cachedTokens: Int
        let generatedTokens: Int
        let stopped: Bool
        let overflow: Bool
        let error: String?
    }

    /// Synchronous helper invoked from KimiAgentEngine's background queue.
    /// Uses `allowTruncate: false` so overflowing prompts trigger Kimi Harness
    /// epoch rollover instead of silently dropping the system prompt or history.
    func generateAgentTurnSync(
        prompt: String,
        maxTokens: Int,
        temperature: Float,
        topP: Float,
        topK: Int32,
        onToken: ((String) -> Void)? = nil
    ) -> AgentTurnResult {
        #if POCKETMOE_STANDALONE
        if let standalone {
            return standalone.agent(prompt, maxTokens: maxTokens, emit: onToken ?? { _ in })
        }
        #endif
        guard let ctx = context else {
            return AgentTurnResult(
                ok: false, text: "", promptTokens: 0, cachedTokens: 0,
                generatedTokens: 0, stopped: false, overflow: false,
                error: "No local model loaded in PocketLLM."
            )
        }
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var buffer = ""
        var firstTokenAt: DispatchTime?
        let started = DispatchTime.now()
        var out = AgentTurnResult(
            ok: false, text: "", promptTokens: 0, cachedTokens: 0,
            generatedTokens: 0, stopped: false, overflow: false, error: nil
        )

        ctx.generate(
            prompt,
            maxTokens: Int32(maxTokens),
            temperature: temperature,
            topP: topP,
            topK: topK,
            allowTruncate: false
        ) { piece in
            lock.lock()
            buffer.append(piece)
            if firstTokenAt == nil { firstTokenAt = DispatchTime.now() }
            lock.unlock()
            onToken?(piece)
        } completion: { promptTokens, cachedTokens, generatedTokens, stopped, overflow in
            lock.lock()
            let finalText = buffer
            let first = firstTokenAt
            lock.unlock()

            let ended = DispatchTime.now()
            let ttft = first.map { Double($0.uptimeNanoseconds - started.uptimeNanoseconds) / 1e9 } ?? 0
            let window = first.map { Double(ended.uptimeNanoseconds - $0.uptimeNanoseconds) / 1e9 } ?? 0
            // Use exact native token count from LlamaBridge (not UTF-8 piece callbacks).
            let exactTokens = Int(generatedTokens)
            let rate = window > 0 ? Double(exactTokens) / window : 0
            let acceptLen = Double(ctx.lastAcceptLength)

            DispatchQueue.main.async {
                self.lastTTFT = ttft
                self.lastTokensPerSecond = rate
                self.lastTokenCount = exactTokens
                self.lastCachedTokens = Int(cachedTokens)
                self.lastDraftAcceptLen = acceptLen
            }
            out = AgentTurnResult(
                ok: !overflow && (promptTokens > 0 || generatedTokens > 0),
                text: finalText,
                promptTokens: Int(promptTokens),
                cachedTokens: Int(cachedTokens),
                generatedTokens: Int(generatedTokens),
                stopped: stopped,
                overflow: overflow,
                error: overflow ? "Context window exceeded" : nil
            )
            sem.signal()
        }
        sem.wait()
        return out
    }

    func applyTemplate(pairs: [[String]]) -> String? {
        #if POCKETMOE_STANDALONE
        if standalone != nil { return PocketMoEEngine.template(pairs) }
        #endif
        return context?.applyTemplate(pairs)
    }

    /// Attaches a projector the user picked by hand, for the case where the
    /// mmproj does not sit beside the model or does not carry "mmproj" in its
    /// name. Without this the picker in the details panel was a no-op, so a
    /// projector that was not auto-found could never reach the vision tower.
    func attachVision(from url: URL) {
        guard let ctx = context else {
            appLog("vision: no model loaded to attach a projector to", source: "llama")
            return
        }
        // Held for the session on purpose: mtmd mmaps the projector, so pages
        // can fault in long after this call returns. Releasing the scope here
        // would make a later page-in fail.
        _ = url.startAccessingSecurityScopedResource()
        appLog("vision: attaching \(url.lastPathComponent)", source: "llama")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try ctx.loadVision(withMmprojPath: url.path)
                DispatchQueue.main.async {
                    self.supportsVision = ctx.supportsVision
                    self.mmprojName = url.lastPathComponent
                    appLog(self.supportsVision
                           ? "vision: enabled via \(url.lastPathComponent)"
                           : "vision: \(url.lastPathComponent) loaded but reports no vision",
                           source: "llama")
                }
            } catch {
                DispatchQueue.main.async {
                    self.supportsVision = false
                    appLog("vision: \(url.lastPathComponent) failed — \(error.localizedDescription)",
                           source: "llama")
                }
            }
        }
    }

    /// Finds the mmproj that ships beside a GGUF model.
    ///
    /// Matched on the filename because that is the only signal the filesystem
    /// offers — an mmproj carries no marker readable without loading it, and
    /// loading it is the expensive decision this lookup exists to inform.
    /// Returns nil for a plain text model, which is the common case.
    /// Writes a down-scaled copy for the vision path and returns it.
    ///
    /// Vision prompts spend context on image tokens, so a full-resolution photo
    /// can exhaust the window before the question is tokenised. The copy lives
    /// beside the original and is temporary.
    nonisolated static func visionSizedCopy(of url: URL, maxDimension: CGFloat) -> URL? {
        guard let data = try? Data(contentsOf: url),
              let image = UIImage(data: data) else { return nil }
        let scaled = image.scaled(maxDimension: maxDimension)
        guard let jpeg = scaled.jpegData(compressionQuality: 0.9) else { return nil }
        let out = url.deletingLastPathComponent()
            .appendingPathComponent("vision-\(url.deletingPathExtension().lastPathComponent).jpg")
        do {
            try jpeg.write(to: out)
            return out
        } catch {
            return nil
        }
    }

    nonisolated static func companionMmproj(for modelURL: URL) -> URL? {
        let dir = modelURL.deletingLastPathComponent()
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        return entries.first { url in
            let n = url.lastPathComponent.lowercased()
            // Same match as ModelInspector.companionProjection: it decides whether
            // the UI offers vision, so a projector this rejects would advertise a
            // button the engine then refuses.
            return n.hasSuffix(".gguf") && (n.contains("mmproj") || n.contains("projector"))
        }
    }

    /// Finds a companion DFlash / DFlash2 speculative draft GGUF next to the
    /// model or in a sibling `MTP/` folder (Unsloth Qwen4 repo layout).
    nonisolated static func companionDFlash(for modelURL: URL) -> URL? {
        let dir = modelURL.deletingLastPathComponent()
        let parent = dir.deletingLastPathComponent()
        let candidateDirs = [
            dir,
            dir.appendingPathComponent("MTP", isDirectory: true),
            parent.appendingPathComponent("MTP", isDirectory: true),
            parent,
        ]
        for folder in candidateDirs {
            let entries = (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil)) ?? []
            if let hit = entries.first(where: { url in
                let n = url.lastPathComponent.lowercased()
                return n.hasSuffix(".gguf") && (n.contains("dflash") || n.contains("dspark"))
            }) {
                return hit
            }
        }
        return nil
    }

    /// One image+text turn on the vision path, when an mmproj is loaded.
    ///
    /// Takes a URL rather than a UIImage because the bridge reads the file
    /// itself; decoding here would only duplicate that work.
    func describe(image: URL, prompt: String,
                  onToken: @escaping (String) -> Void,
                  done: @escaping (String?) -> Void) {
        guard let ctx = context, supportsVision else {
            done("此模型沒有載入視覺投影（mmproj），無法分析圖片")
            return
        }
        // Encoding, evaluating and decoding an image is minutes of work and
        // describeImage is synchronous. Running it on the caller's thread froze
        // the UI until the watchdog killed the app -- the same defect already
        // fixed in SdEngine and VLMEngine, and the reason this path hung.
        DispatchQueue.global(qos: .userInitiated).async {
            // Image tokens scale with pixel area: a 1280px photo on a
            // Qwen-class VLM is roughly (1280/28)^2 ~ 2000 tokens before any
            // text, which overflows the default 2048 context.
            let target = Self.visionSizedCopy(of: image, maxDimension: 768) ?? image
            // An instruct VLM given bare text has no user turn, so it emits a
            // space and stops. The marker goes inside the user turn, which is
            // where mtmd expects the image placeholder.
            let marker = LlamaContext.visionMarker()
            let raw = marker.isEmpty ? prompt : marker + "\n" + prompt
            let templated = ctx.applyTemplate([["user", raw]]) ?? raw
            // Log exactly what reaches the model: the typed text, the template
            // wrapper, and the marker position. Reading the code has been an
            // unreliable way to confirm this chain, so the prompt is recorded.
            let head = templated.prefix(160).replacingOccurrences(of: "\n", with: "\\n")
            appLog("vision: typed=\(prompt.prefix(80)) chars=\(prompt.count)", source: "llama")
            appLog("vision: templated chars=\(templated.count) head=\(head)", source: "llama")
            ctx.describeImage(target.path, prompt: templated, maxTokens: 512) { piece in
                DispatchQueue.main.async { onToken(piece) }
            } completion: { ok, err in
                DispatchQueue.main.async {
                    appLog("vision: eval tokens=\(ctx.lastVisionTokens) ok=\(ok)", source: "llama")
                    done(ok ? nil : (err ?? "vision failed"))
                }
            }
        }
    }

    func generate(messages: [OpenAIClient.Message],
                  sampling: AppSettings.Sampling,
                  onToken: @escaping (String) -> Void,
                  done: @escaping () -> Void) {
        let pairs: [[String]] = messages.map { [$0.role, $0.content] }
        let modelLabel = loadedModelName.isEmpty ? "Local Model" : loadedModelName
        #if POCKETMOE_STANDALONE
        if let standalone {
            let started = DispatchTime.now()
            let lock = NSLock()
            var firstTokenAt: DispatchTime?
            var pieceCount = 0
            PocketLiveActivityManager.shared.startModelRun(
                engineKind: "PocketMoE",
                targetTab: "chat",
                modelName: modelLabel,
                metricPrimary: "Prefill…",
                detail: "Standalone Metal"
            )
            standalone.chat(
                PocketMoEEngine.template(pairs),
                maxTokens: Int(sampling.maxTokens),
                emit: { piece in
                    lock.lock()
                    let now = DispatchTime.now()
                    if firstTokenAt == nil { firstTokenAt = now }
                    pieceCount += 1
                    let count = pieceCount
                    let first = firstTokenAt ?? now
                    lock.unlock()
                    let elapsed = Double(now.uptimeNanoseconds - first.uptimeNanoseconds) / 1_000_000_000
                    let rate = elapsed > 0.05 ? Double(count) / elapsed : 0
                    PocketLiveActivityManager.shared.updateModelRun(
                        modelName: modelLabel,
                        metricPrimary: String(format: "%.1f tok/s", rate),
                        metricSecondary: "\(count) tok · \(PocketLiveActivityManager.freeMemoryMB()) MB free",
                        detail: "PocketMoE Metal"
                    )
                    onToken(piece)
                },
                done: {
                    let ended = DispatchTime.now()
                    lock.lock()
                    let count = pieceCount
                    let first = firstTokenAt ?? started
                    lock.unlock()
                    let window = Double(ended.uptimeNanoseconds - first.uptimeNanoseconds) / 1_000_000_000
                    let rate = window > 0 ? Double(count) / window : 0
                    PocketLiveActivityManager.shared.endModelRun(
                        status: "completed",
                        modelName: modelLabel,
                        metricPrimary: String(format: "%.1f tok/s", rate),
                        metricSecondary: "\(count) tok · \(PocketLiveActivityManager.freeMemoryMB()) MB free",
                        detail: "Done"
                    )
                    done()
                }
            )
            return
        }
        #endif
        guard let ctx = context else { done(); return }
        guard let prompt = ctx.applyTemplate(pairs) else {
            done()
            return
        }

        // TTFT is measured to the first token the caller receives; the decode
        // rate runs from there to completion, so prompt processing does not
        // drag the number down. Same definitions as MLXEngine, so the two
        // backends report comparable figures.
        let started = DispatchTime.now()
        let lock = NSLock()
        var firstTokenAt: DispatchTime?
        var streamedPieces = 0

        PocketLiveActivityManager.shared.startModelRun(
            engineKind: "Chat",
            targetTab: "chat",
            modelName: modelLabel,
            metricPrimary: "Prefill…",
            detail: "llama.cpp Metal"
        )

        ctx.generate(prompt,
                     maxTokens: Int32(sampling.maxTokens),
                     temperature: sampling.temperature,
                     topP: sampling.topP,
                     topK: Int32(sampling.topK),
                     allowTruncate: true) { piece in
            lock.lock()
            let now = DispatchTime.now()
            if firstTokenAt == nil { firstTokenAt = now }
            streamedPieces += 1
            let count = streamedPieces
            let first = firstTokenAt ?? now
            lock.unlock()
            let elapsed = Double(now.uptimeNanoseconds - first.uptimeNanoseconds) / 1_000_000_000
            let rate = elapsed > 0.05 ? Double(count) / elapsed : 0
            PocketLiveActivityManager.shared.updateModelRun(
                modelName: modelLabel,
                metricPrimary: String(format: "%.1f tok/s", rate),
                metricSecondary: "\(count) tok · \(PocketLiveActivityManager.freeMemoryMB()) MB free",
                detail: "Generating…"
            )
            onToken(piece)
        } completion: { _, cachedTokens, generatedTokens, _, _ in
            lock.lock()
            let first = firstTokenAt
            lock.unlock()

            let ended = DispatchTime.now()
            let ttft = first.map {
                Double($0.uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000_000
            } ?? 0
            let window = first.map {
                Double(ended.uptimeNanoseconds - $0.uptimeNanoseconds) / 1_000_000_000
            } ?? 0
            // Use exact native token count from LlamaBridge (not UTF-8 piece callbacks).
            let exactTokens = Int(generatedTokens)
            let rate = window > 0 ? Double(exactTokens) / window : 0
            let acceptLen = Double(ctx.lastAcceptLength)

            PocketLiveActivityManager.shared.endModelRun(
                status: "completed",
                modelName: modelLabel,
                metricPrimary: String(format: "%.1f tok/s", rate),
                metricSecondary: "\(exactTokens) tok · \(PocketLiveActivityManager.freeMemoryMB()) MB free",
                detail: String(format: "TTFT %.2fs", ttft)
            )

            DispatchQueue.main.async {
                self.lastTTFT = ttft
                self.lastTokensPerSecond = rate
                self.lastTokenCount = exactTokens
                self.lastCachedTokens = Int(cachedTokens)
                self.lastDraftAcceptLen = acceptLen
            }
            done()
        }
    }

    func stop() {
        #if POCKETMOE_STANDALONE
        standalone?.stop()
        #endif
        context?.stop()
    }
}
