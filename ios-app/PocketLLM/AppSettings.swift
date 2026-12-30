import Combine
import Foundation

/// User-tunable inference, prompt and account settings, persisted in UserDefaults.
///
/// The iOS counterpart of Android's `AppSettings`, narrowed to the fields that
/// mean something here — the server port, HTTPS and agent-tool switches belong to
/// features this app does not run.
final class AppSettings: ObservableObject {

    static let shared = AppSettings()

    /// Context sizes offered as presets rather than a free number: the KV cache
    /// grows with the context, and on an iPad that is the first thing to get the
    /// app killed for memory. Pair 48k–96k presets with Q4_0 KV cache.
    static let contextChoices = [1024, 2048, 4096, 8192, 16384, 32768, 49152, 65536, 98304]

    /// Slider bounds and quick presets for max output tokens per turn (sized for
    /// long agent coding / tool-calling responses).
    static let maxTokensMin = 256
    static let maxTokensMax = 32768
    static let maxTokensStep = 256
    static let maxTokensPresets = [1024, 4096, 8192, 16384, 32768]

    /// KV cache quantization presets matching LlamaBridge: 0=F16, 1=Q8_0, 2=Q4_0.
    static let kvCacheChoices: [(id: Int, label: String)] = [
        (2, "Q4_0 (~675 MB @ 96k w/ idx)"),
        (1, "Q8_0 (~1.2 GB @ 96k w/ idx)"),
        (0, "F16 (~2.3 GB @ 96k w/ idx)"),
    ]

    /// MoE expert cache presets in MiB (-1 = auto from free RAM, 0 = disabled).
    static let moeCacheChoices: [(mb: Int, label: String)] = [
        (-1, "Auto (from free RAM)"),
        (0, "Off"),
        (512, "512 MB"),
        (1024, "1 GB"),
        (1536, "1.5 GB (8 GB iPad)"),
        (2048, "2 GB (8–12 GB iPad)"),
        (2560, "2.5 GB (8 GB iPad Max)"),
        (3072, "3 GB (12+ GB iPad)"),
    ]

    @Published var contextSize: Int
    @Published var kvCacheType: Int
    @Published var autoCompactPct: Int
    @Published var lazyMode: Bool
    @Published var pleOnCpu: Bool
    @Published var moeCacheMB: Int
    @Published var moeCacheCpuShare: Double
    @Published var enableDFlash: Bool
    @Published var draftMax: Int
    @Published var loadMtp: Bool
    @Published var keepAliveAudio: Bool
    @Published var maxTokens: Int
    @Published var unlimitedMaxTokens: Bool
    @Published var temperature: Double
    @Published var topP: Double
    @Published var topK: Int
    @Published var threads: Int
    @Published var gpuOffload: Bool
    @Published var systemPrompt: String
    @Published var hfToken: String
    @Published var serverURL: String

    // Embedded local OpenAI-compatible HTTP server settings.
    @Published var openAIServerPort: Int
    @Published var openAIServerAllowLAN: Bool
    @Published var openAIServerAPIKey: String
    @Published var openAIServerKeepAlive: Bool

    /// Names of agent tools disabled by the user (empty = all 22 tools active).
    @Published var disabledAgentTools: Set<String>

    /// Raw value of the chat tab's backend choice. Stored as a string so this
    /// file does not depend on a type declared inside a view.
    @Published var lastMode: String

    /// Raw value of `HuggingFaceClient.Sort`, for the same reason.
    @Published var searchSort: String

    /// Sampling parameters, frozen into a value type.
    ///
    /// Generation runs inside `@Sendable` closures on MLX's and llama.cpp's own
    /// queues; handing them a plain struct avoids capturing this reference type
    /// across a concurrency domain, and means a settings edit mid-generation
    /// cannot change the run in flight.
    struct Sampling: Sendable {
        let maxTokens: Int
        let maxKVSize: Int
        let temperature: Float
        let topP: Float
        let topK: Int32
    }

    /// Effective output token limit (`0` signals Unlimited across all engines:
    /// generate until EOS or full context window remaining).
    var effectiveMaxTokens: Int {
        unlimitedMaxTokens ? 0 : maxTokens
    }

    var sampling: Sampling {
        Sampling(
            maxTokens: effectiveMaxTokens,
            maxKVSize: contextSize,
            temperature: Float(temperature),
            topP: Float(topP),
            topK: Int32(topK))
    }

    /// One-tap profile tuned for Qwen4-35B-A3B on an 8 GB iPad Air M2:
    /// 96k context with Q4_0 KV + indexer (~675 MB), Auto PocketMoE cache
    /// (up to 2.5 GB from free RAM), Metal-only MoE (no un-repacked CPU stall),
    /// DFlash speculative decoding (draft_max=3), lazy mmap PLE on CPU, MTP off,
    /// and 70% soft auto-compact threshold.
    func applyQwen4iPadSafePreset() {
        contextSize = 98304
        kvCacheType = 2
        autoCompactPct = 70
        lazyMode = true
        pleOnCpu = true
        moeCacheMB = -1
        moeCacheCpuShare = 0.0
        enableDFlash = true
        draftMax = 3
        loadMtp = false
        threads = 6
        gpuOffload = true
        if maxTokens < 8192 {
            maxTokens = 8192
        }
    }

    var trimmedSystemPrompt: String {
        systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private let defaults: UserDefaults
    private var cancellables: Set<AnyCancellable> = []

    private enum Key {
        static let contextSize = "settings.contextSize"
        static let kvCacheType = "settings.kvCacheType"
        static let autoCompactPct = "settings.autoCompactPct"
        static let lazyMode = "settings.lazyMode"
        static let pleOnCpu = "settings.pleOnCpu"
        static let moeCacheMB = "settings.moeCacheMB"
        static let moeCacheCpuShare = "settings.moeCacheCpuShare"
        static let enableDFlash = "settings.enableDFlash"
        static let draftMax = "settings.draftMax"
        static let loadMtp = "settings.loadMtp"
        static let keepAliveAudio = "settings.keepAliveAudio"
        static let maxTokens = "settings.maxTokens"
        static let unlimitedMaxTokens = "settings.unlimitedMaxTokens"
        static let temperature = "settings.temperature"
        static let topP = "settings.topP"
        static let topK = "settings.topK"
        static let threads = "settings.threads"
        static let gpuOffload = "settings.gpuOffload"
        static let systemPrompt = "settings.systemPrompt"
        static let hfToken = "settings.hfToken"
        static let serverURL = "settings.serverURL"
        static let openAIServerPort = "settings.openAIServerPort"
        static let openAIServerAllowLAN = "settings.openAIServerAllowLAN"
        static let openAIServerAPIKey = "settings.openAIServerAPIKey"
        static let openAIServerKeepAlive = "settings.openAIServerKeepAlive"
        static let disabledAgentTools = "settings.disabledAgentTools"
        static let lastMode = "settings.lastMode"
        static let searchSort = "settings.searchSort"
    }

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        // `object(forKey:)` rather than `integer(forKey:)`: the latter cannot tell
        // "never set" from "set to 0", and 0 is not a sane default for any of these.
        contextSize = defaults.object(forKey: Key.contextSize) as? Int ?? 4096
        kvCacheType = defaults.object(forKey: Key.kvCacheType) as? Int ?? 1
        autoCompactPct = defaults.object(forKey: Key.autoCompactPct) as? Int ?? 75
        lazyMode = defaults.object(forKey: Key.lazyMode) as? Bool ?? true
        pleOnCpu = defaults.object(forKey: Key.pleOnCpu) as? Bool ?? true
        moeCacheMB = defaults.object(forKey: Key.moeCacheMB) as? Int ?? -1
        moeCacheCpuShare = defaults.object(forKey: Key.moeCacheCpuShare) as? Double ?? 0.30
        enableDFlash = defaults.object(forKey: Key.enableDFlash) as? Bool ?? true
        draftMax = defaults.object(forKey: Key.draftMax) as? Int ?? 3
        loadMtp = defaults.object(forKey: Key.loadMtp) as? Bool ?? false
        keepAliveAudio = defaults.object(forKey: Key.keepAliveAudio) as? Bool ?? true
        maxTokens = defaults.object(forKey: Key.maxTokens) as? Int ?? 4096
        unlimitedMaxTokens = defaults.object(forKey: Key.unlimitedMaxTokens) as? Bool ?? false
        temperature = defaults.object(forKey: Key.temperature) as? Double ?? 0.8
        topP = defaults.object(forKey: Key.topP) as? Double ?? 0.95
        topK = defaults.object(forKey: Key.topK) as? Int ?? 40
        threads = defaults.object(forKey: Key.threads) as? Int ?? 6
        gpuOffload = defaults.object(forKey: Key.gpuOffload) as? Bool ?? true
        systemPrompt = defaults.string(forKey: Key.systemPrompt) ?? ""
        hfToken = defaults.string(forKey: Key.hfToken) ?? ""
        serverURL = defaults.string(forKey: Key.serverURL) ?? "http://192.168.1.100:8080/"
        openAIServerPort = defaults.object(forKey: Key.openAIServerPort) as? Int ?? 8080
        openAIServerAllowLAN = defaults.object(forKey: Key.openAIServerAllowLAN) as? Bool ?? true
        openAIServerAPIKey = defaults.string(forKey: Key.openAIServerAPIKey) ?? ""
        openAIServerKeepAlive = defaults.object(forKey: Key.openAIServerKeepAlive) as? Bool ?? true
        disabledAgentTools = Set(defaults.stringArray(forKey: Key.disabledAgentTools) ?? [])
        lastMode = defaults.string(forKey: Key.lastMode) ?? "remote"
        searchSort = defaults.string(forKey: Key.searchSort) ?? HuggingFaceClient.Sort.relevance.rawValue

        // Persistence through subscriptions rather than `didSet`: observers on
        // property-wrapped properties are easy to get subtly wrong, and a
        // publisher per field is unambiguous.
        persist($contextSize, to: Key.contextSize)
        persist($kvCacheType, to: Key.kvCacheType)
        persist($autoCompactPct, to: Key.autoCompactPct)
        persist($lazyMode, to: Key.lazyMode)
        persist($pleOnCpu, to: Key.pleOnCpu)
        persist($moeCacheMB, to: Key.moeCacheMB)
        persist($moeCacheCpuShare, to: Key.moeCacheCpuShare)
        persist($enableDFlash, to: Key.enableDFlash)
        persist($draftMax, to: Key.draftMax)
        persist($loadMtp, to: Key.loadMtp)
        persist($keepAliveAudio, to: Key.keepAliveAudio)
        persist($maxTokens, to: Key.maxTokens)
        persist($unlimitedMaxTokens, to: Key.unlimitedMaxTokens)
        persist($temperature, to: Key.temperature)
        persist($topP, to: Key.topP)
        persist($topK, to: Key.topK)
        persist($threads, to: Key.threads)
        persist($gpuOffload, to: Key.gpuOffload)
        persist($systemPrompt, to: Key.systemPrompt)
        persist($hfToken, to: Key.hfToken)
        persist($serverURL, to: Key.serverURL)
        persist($openAIServerPort, to: Key.openAIServerPort)
        persist($openAIServerAllowLAN, to: Key.openAIServerAllowLAN)
        persist($openAIServerAPIKey, to: Key.openAIServerAPIKey)
        persist($openAIServerKeepAlive, to: Key.openAIServerKeepAlive)
        $disabledAgentTools
            .sink { [defaults] set in
                defaults.set(Array(set).sorted(), forKey: Key.disabledAgentTools)
            }
            .store(in: &cancellables)
        persist($lastMode, to: Key.lastMode)
        persist($searchSort, to: Key.searchSort)
    }

    private func persist<V>(_ publisher: Published<V>.Publisher, to key: String) {
        // `defaults` is captured by value so the subscription does not keep this
        // object alive through its own publisher.
        publisher
            .sink { [defaults] value in
                defaults.set(value, forKey: key)
            }
            .store(in: &cancellables)
    }
}
