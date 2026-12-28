import Foundation
import Hub
import MLX
import MLXLLM
import MLXLMCommon
import Tokenizers

/// On-device inference through Apple's MLX framework.
///
/// The counterpart to `LocalEngine`: where llama.cpp reads a single GGUF file on
/// the CPU or Metal through ggml, MLX reads a converted model *directory*
/// (weights plus config and tokenizer) and runs it on the GPU with kernels Apple
/// tunes per chip. Models come from the `mlx-community` organisation on the Hub,
/// downloaded by the Models tab.
///
/// Deliberately the same shape as `LocalEngine` so the chat view can drive either
/// one without branching on the backend.

// TokenizerBridge and LocalTokenizerLoader live in LocalTokenizerLoader.swift:
// both engines need them, and declaring them twice would not compile.

final class MLXEngine: ObservableObject {

    @Published var state: String = "no model loaded"

    /// Time to first token of the last generation, in seconds. 0 until one runs.
    @Published var lastTTFT: Double = 0

    /// Decode rate of the last generation, in tokens per second.
    @Published var lastTokensPerSecond: Double = 0

    /// Tokens emitted by the last generation.
    @Published var lastTokenCount: Int = 0

    private var container: ModelContainer?
    private var loadedModelName: String = "MLX Model"
    private let stopFlag = StopFlag()

    var isReady: Bool { container != nil }

    init() {
        // MLX drives Metal directly, so it holds the GPU exactly like llama.cpp
        // and sdcpp do. The image engine frees us before it builds its own
        // context, and we free the image engine before we load (see load()).
        ComputeCoordinator.shared.registerTextEngine(.mlx) { [weak self] in
            self?.unload()
        }
    }

    /// Releases the weights and the MLX GPU buffers. Called by the coordinator
    /// before sdcpp takes the GPU, so it must drop the container rather than
    /// schedule it: an async free would race the context it is making room for.
    func unload() {
        guard container != nil else { return }
        container = nil
        // The buffer cache is process-wide; without this the freed weights sit
        // in MLX's pool and auto-fit still sees the memory as occupied.
        GPU.clearCache()
        appLog("mlx unloaded so the image engine can take the GPU", source: "mlx")
        setState("no model loaded")
    }

    /// Loads an MLX model directory. The weights are already on disk, so this
    /// is a load rather than a download. mlx-swift-lm resolves the architecture
    /// from config.json itself, qwen3_5 included.
    func load(directory: URL) async {
        appLogMemory("pre-load", source: "mlx")
        setState("loading \(directory.lastPathComponent)…")
        // Release the image engine first: an MLX load started while sdcpp still
        // holds several GB of VRAM is what jetsam-killed the app on a tab switch.
        ComputeCoordinator.shared.freeImageEngine()

        do {
            let loaded = try await LLMModelFactory.shared.loadContainer(
                from: directory,
                using: LocalTokenizerLoader()
            )
            container = loaded
            loadedModelName = directory.lastPathComponent
            // MLX keeps a buffer cache for reuse between runs; a phone has far
            // less headroom than a Mac, so cap it rather than let it grow.
            GPU.set(cacheLimit: 256 * 1024 * 1024)
            setState("\(directory.lastPathComponent) · MLX")
        } catch {
            container = nil
            setState("load failed: \(error.localizedDescription)")
        }
    }

    func generate(
        messages: [OpenAIClient.Message],
        sampling: AppSettings.Sampling,
        onToken: @escaping (String) -> Void,
        done: @escaping () -> Void
    ) {
        guard let container else {
            done()
            return
        }
        stopFlag.reset()

        let chat = messages.map { message -> Chat.Message in
            switch message.role {
            case "system": return .system(message.content)
            case "assistant": return .assistant(message.content)
            default: return .user(message.content)
            }
        }
        let flag = stopFlag
        let modelLabel = loadedModelName

        PocketLiveActivityManager.shared.startModelRun(
            engineKind: "MLX",
            targetTab: "chat",
            modelName: modelLabel,
            metricPrimary: "Prefill…",
            detail: "Apple MLX GPU"
        )

        Task.detached(priority: .userInitiated) {
            do {
                // The action is typed out rather than passed as a trailing
                // closure: ModelContainer.perform has a synchronous
                // (model, tokenizer) overload, and an async closure body can be
                // matched against either.
                let action: @Sendable (ModelContext) async throws -> Void = { context in
                    let input = try await context.processor.prepare(
                        input: UserInput(chat: chat))
                    // sampling.topK goes unused: MLXLMCommon's
                    // GenerateParameters has no top-k, only temperature and
                    // top-p, so that setting is llama.cpp-only by necessity.
                    let parameters = GenerateParameters(
                        maxTokens: sampling.maxTokens > 0 ? sampling.maxTokens : nil,
                        maxKVSize: sampling.maxKVSize,
                        temperature: sampling.temperature,
                        topP: sampling.topP)

                    // Token-by-token decoding of a BPE vocabulary produces
                    // spurious word breaks, so the detokenizer accumulates a
                    // segment and hands back only what is newly decodable.
                    var detokenizer = NaiveStreamingDetokenizer(tokenizer: context.tokenizer)

                    // TTFT is measured to the first DECODED token, which is what
                    // a person perceives as "it started answering". Decode rate
                    // is measured from there so prompt processing does not drag
                    // the number down.
                    let started = DispatchTime.now()
                    var firstTokenAt: DispatchTime?
                    var tokenCount = 0

                    // Qualified: this class has its own `generate`, which would
                    // otherwise win the unqualified name lookup.
                    _ = try MLXLMCommon.generate(
                        input: input, parameters: parameters, context: context
                    ) { token in
                        guard !flag.isStopped else { return .stop }
                        tokenCount += 1
                        let now = DispatchTime.now()
                        if firstTokenAt == nil { firstTokenAt = now }
                        let elapsed = Double(now.uptimeNanoseconds - (firstTokenAt ?? now).uptimeNanoseconds) / 1_000_000_000
                        let liveRate = elapsed > 0.05 ? Double(tokenCount) / elapsed : 0
                        PocketLiveActivityManager.shared.updateModelRun(
                            modelName: modelLabel,
                            metricPrimary: String(format: "%.1f tok/s", liveRate),
                            metricSecondary: "\(tokenCount) tok · \(PocketLiveActivityManager.freeMemoryMB()) MB free",
                            detail: "MLX GPU"
                        )
                        detokenizer.append(token: token)
                        if let piece = detokenizer.next(), !piece.isEmpty {
                            DispatchQueue.main.async { onToken(piece) }
                        }
                        return .more
                    }

                    // Publish the numbers once the stream ends.
                    let ended = DispatchTime.now()
                    let ttft = firstTokenAt.map {
                        Double($0.uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000_000
                    } ?? 0
                    let decodeWindow = firstTokenAt.map {
                        Double(ended.uptimeNanoseconds - $0.uptimeNanoseconds) / 1_000_000_000
                    } ?? 0
                    let rate = decodeWindow > 0 ? Double(tokenCount) / decodeWindow : 0
                    PocketLiveActivityManager.shared.endModelRun(
                        status: "completed",
                        modelName: modelLabel,
                        metricPrimary: String(format: "%.1f tok/s", rate),
                        metricSecondary: "\(tokenCount) tok · \(PocketLiveActivityManager.freeMemoryMB()) MB free",
                        detail: String(format: "TTFT %.2fs", ttft)
                    )
                    DispatchQueue.main.async {
                        self.lastTTFT = ttft
                        self.lastTokensPerSecond = rate
                        self.lastTokenCount = tokenCount
                        self.state = String(
                            format: "done · %.2fs TTFT · %.1f tok/s · %d tokens",
                            ttft, rate, tokenCount)
                    }
                }
                try await container.perform(action)
                DispatchQueue.main.async { done() }
            } catch {
                PocketLiveActivityManager.shared.endModelRun(
                    status: "failed",
                    modelName: modelLabel,
                    metricPrimary: "Failed",
                    metricSecondary: "\(PocketLiveActivityManager.freeMemoryMB()) MB free",
                    detail: error.localizedDescription
                )
                DispatchQueue.main.async {
                    self.setState("generation failed: \(error.localizedDescription)")
                    done()
                }
            }
        }
    }

    func stop() {
        stopFlag.stop()
    }

    /// `@Published` mutations have to reach SwiftUI on the main thread, and this
    /// class is driven from whichever queue MLX or the caller happens to use.
    private func setState(_ value: String) {
        appLog(value, source: "mlx")
        if Thread.isMainThread {
            state = value
        } else {
            DispatchQueue.main.async { self.state = value }
        }
    }
}

/// Cooperative cancellation for a generation loop.
///
/// `generate`'s visitor is called on MLX's own queue while `stop()` is called
/// from the main thread, so the flag needs its own lock.
private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func reset() {
        lock.lock()
        stopped = false
        lock.unlock()
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}
