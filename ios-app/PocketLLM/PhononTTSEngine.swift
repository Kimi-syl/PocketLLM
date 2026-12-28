import AVFoundation
import Foundation

/// On-device daily text-to-speech manager supporting:
/// - **Prebundled Phonon 31M** (`gradium/phonon-31m-en`, Apache-2.0, Core ML on ANE / CPU FP32)
/// - **Lightweight Daily MLX Neural TTS** (`Kokoro 82M` 50+ voices, `Chatterbox Turbo 4-bit`,
///   `MOSS-TTS-Nano 100M` ZH/EN, `Pocket-TTS`, `Soprano 80M`, `KittenTTS Nano`)
/// - **Downloadable Phonon 40M** HuggingFace Core ML packs
/// - **Apple System Voices** (`AVSpeechSynthesizer` across all installed iOS/iPadOS languages)
///
/// Larger studio models (Qwen3-TTS 1.7B VoiceDesign / CustomVoice, VoxCPM2, Orpheus 3B,
/// long-form narration, and Voice Cloning) live in the dedicated **Audio** tab.
@MainActor
final class PhononTTSEngine: NSObject, ObservableObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {

    static let shared = PhononTTSEngine()

    enum EngineKind: Hashable {
        case phononCoreML
        case mlxLightweight
        case appleSystem
    }

    struct ModelOption: Identifiable, Hashable {
        let id: String
        let title: String
        let subtitle: String
        let defaultLanguage: String
        let kind: EngineKind
        let isPrebundled: Bool
        let downloadBaseURL: URL?
        let mlxRepoId: String?
        let presetVoices: [String]
        let sizeLabel: String

        var isSystem: Bool { kind == .appleSystem }
        var isMLX: Bool { kind == .mlxLightweight }
    }

    enum TestMode: String, CaseIterable, Identifiable {
        case activeEngine = "Active TTS Engine"
        case directWAV = "Direct WAV Player"
        case systemVoice = "Apple System Voice"
        case toneChime = "Audio Beep Test"
        var id: String { rawValue }
    }

    /// Curated lightweight daily TTS catalog (Core ML + MLX + Apple System).
    static let catalog: [ModelOption] = [
        ModelOption(
            id: "phonon-31m-en",
            title: "Phonon 31M · English (Prebundled)",
            subtitle: "Apache-2.0 · 31M Core ML · ANE / CPU FP32 · zero extra download",
            defaultLanguage: "en",
            kind: .phononCoreML,
            isPrebundled: true,
            downloadBaseURL: URL(string: "https://huggingface.co/mosiah/phonon-31m-en-coreml/resolve/main/"),
            mlxRepoId: nil,
            presetVoices: [],
            sizeLabel: "Prebundled"
        ),
        ModelOption(
            id: "mlx-kokoro-82m",
            title: "Kokoro 82M · 50+ Voices (MLX)",
            subtitle: "371 MB · EN/ZH/JA/FR/ES/IT/PT/HI · natural multi-accent voices",
            defaultLanguage: "en",
            kind: .mlxLightweight,
            isPrebundled: false,
            downloadBaseURL: nil,
            mlxRepoId: "mlx-community/Kokoro-82M-bf16",
            presetVoices: [
                "af_heart", "af_bella", "af_sarah", "af_nova", "af_sky", "af_alloy",
                "am_adam", "am_michael", "am_echo", "am_fenrir", "am_liam",
                "bf_emma", "bf_isabella", "bf_alice", "bm_george", "bm_lewis",
                "jf_alpha", "jf_gongitsune", "jm_kumo",
                "zf_xiaobei", "zf_xiaoni", "zm_yunjian",
                "ff_siwis", "ef_dora", "em_alex", "if_sara", "pf_dora", "hf_alpha",
            ],
            sizeLabel: "371 MB"
        ),
        ModelOption(
            id: "mlx-chatterbox-turbo-4bit",
            title: "Chatterbox Turbo 4-bit · Expressive (MLX)",
            subtitle: "398 MB · English · supports [laugh], [chuckle], [sigh] tags",
            defaultLanguage: "en",
            kind: .mlxLightweight,
            isPrebundled: false,
            downloadBaseURL: nil,
            mlxRepoId: "mlx-community/chatterbox-turbo-4bit",
            presetVoices: ["default"],
            sizeLabel: "398 MB"
        ),
        ModelOption(
            id: "mlx-moss-tts-nano",
            title: "MOSS-TTS-Nano 100M · ZH/EN (MLX)",
            subtitle: "272 MB · compact bilingual Chinese + English neural TTS",
            defaultLanguage: "zh",
            kind: .mlxLightweight,
            isPrebundled: false,
            downloadBaseURL: nil,
            mlxRepoId: "mlx-community/MOSS-TTS-Nano-100M",
            presetVoices: ["default"],
            sizeLabel: "272 MB"
        ),
        ModelOption(
            id: "mlx-pocket-tts",
            title: "Pocket-TTS 100M · 8 Voices (MLX)",
            subtitle: "229 MB · Kyutai fast English TTS (same family as Phonon)",
            defaultLanguage: "en",
            kind: .mlxLightweight,
            isPrebundled: false,
            downloadBaseURL: nil,
            mlxRepoId: "mlx-community/pocket-tts",
            presetVoices: ["alba", "marius", "javert", "jean", "fantine", "cosette", "eponine", "azelma"],
            sizeLabel: "229 MB"
        ),
        ModelOption(
            id: "mlx-soprano-80m",
            title: "Soprano 1.1 80M 8-bit · Fast EN (MLX)",
            subtitle: "118 MB · crisp, ultra-fast lightweight English TTS",
            defaultLanguage: "en",
            kind: .mlxLightweight,
            isPrebundled: false,
            downloadBaseURL: nil,
            mlxRepoId: "mlx-community/Soprano-1.1-80M-8bit",
            presetVoices: ["default"],
            sizeLabel: "118 MB"
        ),
        ModelOption(
            id: "mlx-kitten-tts-nano",
            title: "KittenTTS Nano 15M 8-bit (MLX)",
            subtitle: "40 MB · ultra-tiny English TTS for minimal storage",
            defaultLanguage: "en",
            kind: .mlxLightweight,
            isPrebundled: false,
            downloadBaseURL: nil,
            mlxRepoId: "mlx-community/kitten-tts-nano-0.8-8bit",
            presetVoices: ["Bella", "Jasper"],
            sizeLabel: "40 MB"
        ),
        ModelOption(
            id: "phonon-40m-multilingual",
            title: "Phonon 40M · Multilingual (Core ML)",
            subtitle: "EN / FR / DE / ES / PT · 40M Core ML ANE",
            defaultLanguage: "en",
            kind: .phononCoreML,
            isPrebundled: false,
            downloadBaseURL: URL(string: "https://huggingface.co/itsmechico/phonon-40m-multilingual-coreml/resolve/main/"),
            mlxRepoId: nil,
            presetVoices: [],
            sizeLabel: "~160 MB"
        ),
        ModelOption(
            id: "phonon-40m-en",
            title: "Phonon 40M · English HQ (Core ML)",
            subtitle: "40M English · Core ML ANE",
            defaultLanguage: "en",
            kind: .phononCoreML,
            isPrebundled: false,
            downloadBaseURL: URL(string: "https://huggingface.co/itsmechico/phonon-40m-en-coreml/resolve/main/"),
            mlxRepoId: nil,
            presetVoices: [],
            sizeLabel: "~160 MB"
        ),
        ModelOption(
            id: "apple-system",
            title: "Apple System Voice (AVSpeech)",
            subtitle: "All iOS/iPadOS voices (EN/ZH/JA/KO/…) · 0 RAM",
            defaultLanguage: "en",
            kind: .appleSystem,
            isPrebundled: true,
            downloadBaseURL: nil,
            mlxRepoId: nil,
            presetVoices: [],
            sizeLabel: "Built-in"
        ),
    ]

    static let languageChoices: [(code: String, label: String)] = [
        ("en", "English"),
        ("zh", "Chinese"),
        ("ja", "Japanese"),
        ("ko", "Korean"),
        ("fr", "French"),
        ("de", "German"),
        ("es", "Spanish"),
        ("pt", "Portuguese"),
        ("it", "Italian"),
        ("nl", "Dutch"),
        ("pl", "Polish"),
        ("sv", "Swedish"),
        ("no", "Norwegian"),
        ("fi", "Finnish"),
        ("ar", "Arabic"),
        ("hi", "Hindi"),
        ("none", "Raw (no normalization)"),
    ]

    enum State: Equatable {
        case systemFallback
        case notInstalled
        case downloading(fraction: Double)
        case loading
        case ready
        case failed(String)
    }

    @Published private(set) var state: State = .systemFallback
    @Published private(set) var voices: [String] = []
    @Published private(set) var selectedVoice: String?
    @Published private(set) var availableLanguages: [String] = []
    @Published private(set) var lastFirstChunkMilliseconds: Double?
    @Published private(set) var lastRealtimeFactor: Double?
    @Published private(set) var lastTestReport: String = ""
    @Published private(set) var lastOutputRoute: String = "Unknown"
    @Published private(set) var lastOutputVolume: Float = 0
    @Published private(set) var isSpeaking: Bool = false

    @Published var selectedModelId: String {
        didSet {
            UserDefaults.standard.set(selectedModelId, forKey: Key.modelId)
        }
    }
    @Published var useNeuralEngine: Bool {
        didSet {
            UserDefaults.standard.set(useNeuralEngine, forKey: Key.useANE)
        }
    }
    /// Uses `AVAudioPlayer(data: wav)` instead of streaming `AVAudioEngine`.
    /// Default ON because `AVAudioPlayer` is dramatically more reliable under
    /// LiveContainer and alongside background silent keep-alive audio.
    @Published var preferDirectWAVPlayer: Bool {
        didSet {
            UserDefaults.standard.set(preferDirectWAVPlayer, forKey: Key.directWAV)
        }
    }
    @Published var selectedLanguageCode: String {
        didSet {
            UserDefaults.standard.set(selectedLanguageCode, forKey: Key.language)
            applyLanguage(selectedLanguageCode)
        }
    }
    @Published var selectedSystemVoiceId: String {
        didSet {
            UserDefaults.standard.set(selectedSystemVoiceId, forKey: Key.systemVoice)
        }
    }
    @Published var systemRate: Float {
        didSet {
            UserDefaults.standard.set(systemRate, forKey: Key.systemRate)
        }
    }
    @Published var systemPitch: Float {
        didSet {
            UserDefaults.standard.set(systemPitch, forKey: Key.systemPitch)
        }
    }

    private enum Key {
        static let modelId = "tts.selectedModelId"
        static let useANE = "tts.useNeuralEngine"
        static let directWAV = "tts.preferDirectWAVPlayer"
        static let language = "tts.languageCode"
        static let systemVoice = "tts.systemVoiceId"
        static let systemRate = "tts.systemRate"
        static let systemPitch = "tts.systemPitch"
        static let mlxVoicePrefix = "tts.mlxVoice."
    }

    @available(iOS 18.0, *)
    private final class Backend {
        let modelId: String
        let phonon: Phonon
        let player: PhononPlayer
        init(modelId: String, phonon: Phonon, player: PhononPlayer) {
            self.modelId = modelId
            self.phonon = phonon
            self.player = player
        }
    }
    private var backend: AnyObject?
    private var synthesizer: AVSpeechSynthesizer?
    private var directPlayer: AVAudioPlayer?
    private var playback: Task<Void, Never>?

    var selectedOption: ModelOption {
        Self.catalog.first { $0.id == selectedModelId } ?? Self.catalog[0]
    }

    var systemVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().sorted { lhs, rhs in
            if lhs.language != rhs.language { return lhs.language < rhs.language }
            if lhs.quality != rhs.quality { return lhs.quality.rawValue > rhs.quality.rawValue }
            return lhs.name < rhs.name
        }
    }

    override init() {
        let d = UserDefaults.standard
        selectedModelId = d.string(forKey: Key.modelId) ?? "phonon-31m-en"
        useNeuralEngine = d.object(forKey: Key.useANE) as? Bool ?? true
        preferDirectWAVPlayer = d.object(forKey: Key.directWAV) as? Bool ?? true
        selectedLanguageCode = d.string(forKey: Key.language) ?? "en"
        selectedSystemVoiceId = d.string(forKey: Key.systemVoice)
            ?? AVSpeechSynthesisVoice(language: "en-US")?.identifier ?? ""
        systemRate = d.object(forKey: Key.systemRate) as? Float ?? AVSpeechUtteranceDefaultSpeechRate
        systemPitch = d.object(forKey: Key.systemPitch) as? Float ?? 1.0
        super.init()
        refreshAudioDiagnostics()
    }

    nonisolated static var isSupported: Bool {
        if #available(iOS 18.0, *) { return true }
        return false
    }

    @available(iOS 18.0, *)
    static func directory(for modelId: String) -> URL {
        if modelId == "phonon-31m-en" {
            return PhononModels.defaultDirectory
        }
        return URL.applicationSupportDirectory
            .appending(path: "PhononTTS/\(modelId)", directoryHint: .isDirectory)
    }

    func isInstalled(_ option: ModelOption) -> Bool {
        switch option.kind {
        case .appleSystem:
            return true
        case .mlxLightweight:
            guard let repo = option.mlxRepoId else { return false }
            return MLXDailyTTSEngine.isCached(repoId: repo)
        case .phononCoreML:
            guard #available(iOS 18.0, *) else { return false }
            if PhononModels.isInstalled(at: Self.directory(for: option.id)) { return true }
            if option.isPrebundled, Self.findBundledModelDirectory() != nil { return true }
            return false
        }
    }

    func refreshAudioDiagnostics() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs.map { "\($0.portName) (\($0.portType.rawValue))" }
        lastOutputRoute = outputs.isEmpty ? "No audio output route" : outputs.joined(separator: ", ")
        lastOutputVolume = session.outputVolume
        #endif
    }

    @discardableResult
    private func activatePlaybackSession() -> String? {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            // Keep identical category/mode/options to AgentBackgroundCoordinator
            // so switching between TTS and background keep-alive never resets audio.
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            refreshAudioDiagnostics()
            return nil
        } catch {
            refreshAudioDiagnostics()
            appLog("tts: AVAudioSession activation failed — \(error.localizedDescription)", source: "tts")
            return error.localizedDescription
        }
        #else
        return nil
        #endif
    }

    // MARK: - Lifecycle

    func prepare() async {
        // Avoid auto-downloading an uncached MLX model at cold app launch.
        if selectedOption.isMLX, !isInstalled(selectedOption) {
            state = .notInstalled
            voices = selectedOption.presetVoices
            selectedVoice = savedMLXVoice(for: selectedOption)
            return
        }
        await activate(modelId: selectedModelId)
    }

    func activate(modelId: String) async {
        selectedModelId = modelId
        let option = selectedOption
        stop()

        switch option.kind {
        case .appleSystem:
            backend = nil
            MLXDailyTTSEngine.shared.unload()
            voices = []
            availableLanguages = []
            state = .systemFallback
            appLog("tts: using Apple System Voice", source: "tts")
            return

        case .mlxLightweight:
            backend = nil
            voices = option.presetVoices
            selectedVoice = savedMLXVoice(for: option)
            availableLanguages = []
            guard let repoId = option.mlxRepoId else {
                state = .failed("Missing MLX repo ID")
                return
            }
            if !MLXDailyTTSEngine.isCached(repoId: repoId) {
                MLXDailyTTSEngine.shared.unload()
                state = .notInstalled
                appLog("tts: \(option.title) not cached yet — tap Download & Load", source: "tts")
                return
            }
            await loadMLXDailyModel(option: option)
            return

        case .phononCoreML:
            MLXDailyTTSEngine.shared.unload()
            let os = ProcessInfo.processInfo.operatingSystemVersionString
            guard #available(iOS 18.0, *) else {
                state = .systemFallback
                appLog("tts: Phonon needs iOS 18; device reports \(os) — falling back to system voice", source: "tts")
                return
            }

            if selectedLanguageCode.isEmpty {
                selectedLanguageCode = option.defaultLanguage
            }

            let dir = Self.directory(for: option.id)

            // Check prebundled model BEFORE `isInstalled(at: dir)` so updated IPAs
            // automatically replace stale Core ML bundles (e.g. v0.6.0 -> v0.10.2).
            if option.isPrebundled, let found = Self.findBundledModelDirectory() {
                state = .loading
                do {
                    let installed = try PhononModels.install(bundled: found, to: dir)
                    appLog("tts: verified prebundled \(option.id) at \(installed.path)", source: "tts")
                    await load(at: installed, modelId: option.id)
                } catch {
                    state = .failed(error.localizedDescription)
                    appLog("tts: phonon install failed — \(error.localizedDescription)", source: "tts")
                }
                return
            }

            if PhononModels.isInstalled(at: dir) {
                await load(at: dir, modelId: option.id)
                return
            }

            backend = nil
            voices = []
            state = .notInstalled
            appLog("tts: \(option.id) is not installed yet — tap Download to fetch from Hugging Face", source: "tts")
        }
    }

    private func savedMLXVoice(for option: ModelOption) -> String? {
        let saved = UserDefaults.standard.string(forKey: Key.mlxVoicePrefix + option.id)
        if let saved, option.presetVoices.contains(saved) { return saved }
        return option.presetVoices.first
    }

    private func loadMLXDailyModel(option: ModelOption) async {
        guard let repoId = option.mlxRepoId else { return }
        state = .loading
        let started = CFAbsoluteTimeGetCurrent()
        let token = AppSettings.shared.hfToken.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let sr = try await MLXDailyTTSEngine.shared.load(repoId: repoId, hfToken: token.isEmpty ? nil : token)
            voices = option.presetVoices
            selectedVoice = savedMLXVoice(for: option)
            state = .ready
            refreshAudioDiagnostics()
            appLog(String(format: "tts: MLX %@ ready in %.2fs · %d Hz · route=%@",
                          option.title,
                          CFAbsoluteTimeGetCurrent() - started,
                          sr,
                          lastOutputRoute), source: "tts")
        } catch {
            state = .failed(error.localizedDescription)
            appLog("tts: MLX load failed — \(error.localizedDescription)", source: "tts")
        }
    }

    func reloadCurrentBackend() async {
        await activate(modelId: selectedModelId)
    }

    /// Forces a clean reinstall + Core ML recompilation of the prebundled 31M model.
    func reinstallPrebundledModel() async {
        guard #available(iOS 18.0, *) else { return }
        stop()
        backend = nil
        let dir = Self.directory(for: "phonon-31m-en")
        try? FileManager.default.removeItem(at: dir)
        appLog("tts: cleared \(dir.path) for clean reinstall & Core ML compile", source: "tts")
        await activate(modelId: "phonon-31m-en")
    }

    func downloadSelectedModel() async {
        let option = selectedOption
        if option.isMLX {
            await loadMLXDailyModel(option: option)
            return
        }
        guard let url = option.downloadBaseURL else { return }
        await downloadModels(from: url, modelId: option.id)
    }

    func downloadModels(from base: URL, modelId: String? = nil) async {
        let targetId = modelId ?? selectedModelId
        guard #available(iOS 18.0, *) else {
            state = .systemFallback
            return
        }
        state = .downloading(fraction: 0)
        do {
            let dest = Self.directory(for: targetId)
            let directory = try await PhononModels.download(from: base, to: dest) { [weak self] fraction in
                Task { @MainActor in self?.state = .downloading(fraction: fraction) }
            }
            selectedModelId = targetId
            if let opt = Self.catalog.first(where: { $0.id == targetId }) {
                selectedLanguageCode = opt.defaultLanguage
            }
            state = .loading
            await load(at: directory, modelId: targetId)
        } catch {
            state = .failed(error.localizedDescription)
            appLog("tts: phonon download failed — \(error.localizedDescription)", source: "tts")
        }
    }

    func unloadCurrentMLXModel() {
        stop()
        MLXDailyTTSEngine.shared.unload()
        if selectedOption.isMLX {
            state = .notInstalled
        }
    }

    func deleteDownloadedModel(_ option: ModelOption) {
        if option.isMLX, let repoId = option.mlxRepoId {
            if selectedModelId == option.id {
                stop()
                state = .notInstalled
            }
            MLXDailyTTSEngine.shared.deleteCachedModel(repoId: repoId)
            return
        }
        guard !option.isSystem, #available(iOS 18.0, *) else { return }
        let dir = Self.directory(for: option.id)
        if selectedModelId == option.id {
            stop()
            backend = nil
            voices = []
            state = .notInstalled
        }
        try? FileManager.default.removeItem(at: dir)
        appLog("tts: deleted \(option.id)", source: "tts")
    }

    nonisolated static func findBundledModelDirectory() -> URL? {
        var candidates: [URL] = []
        for name in ["phonon-31m-en", "Models", "phonon-31m-en-coreml"] {
            if let url = Bundle.main.url(forResource: name, withExtension: nil) {
                candidates.append(url)
            }
        }
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            candidates.append(docs)
            let models = docs.appendingPathComponent("Models", isDirectory: true)
            candidates.append(models)
            if let inner = try? FileManager.default.contentsOfDirectory(
                at: models, includingPropertiesForKeys: [.isDirectoryKey]) {
                candidates.append(contentsOf: inner)
            }
        }
        return candidates.first { url in
            FileManager.default.fileExists(atPath: url.appendingPathComponent("bundle.json").path)
        }
    }

    @available(iOS 18.0, *)
    private static func phononLanguage(for code: String) -> Language {
        Language(rawValue: code) ?? .none
    }

    @available(iOS 18.0, *)
    private func load(at directory: URL, modelId: String) async {
        state = .loading
        let started = CFAbsoluteTimeGetCurrent()
        let unit: ComputeUnit = useNeuralEngine ? .neuralEngine : .cpu
        let lang = Self.phononLanguage(for: selectedLanguageCode)
        do {
            if Phonon.needsCompiling(directory) {
                appLog("tts: compiling Core ML models for \(modelId) (first run only)", source: "tts")
            }
            let engine = try await Phonon.load(models: directory, language: lang, computeUnit: unit)
            if let initialVoice = engine.voices.first {
                try? await engine.setVoice(initialVoice)
            }
            let audioPlayer = try PhononPlayer()
            backend = Backend(modelId: modelId, phonon: engine, player: audioPlayer)
            voices = engine.voices
            selectedVoice = engine.voice
            availableLanguages = engine.languages
            state = .ready
            refreshAudioDiagnostics()
            appLog(String(format: "tts: %@ ready in %.2fs · %d voices · %@ · %.0f Hz · route=%@",
                          modelId,
                          CFAbsoluteTimeGetCurrent() - started,
                          engine.voices.count,
                          useNeuralEngine ? "ANE" : "CPU",
                          Phonon.sampleRate,
                          lastOutputRoute), source: "tts")
        } catch {
            state = .failed(error.localizedDescription)
            appLog("tts: phonon load failed — \(error.localizedDescription)", source: "tts")
        }
    }

    private func applyLanguage(_ code: String) {
        if #available(iOS 18.0, *), let engine = (backend as? Backend)?.phonon {
            let lang = Self.phononLanguage(for: code)
            Task {
                try? await engine.setLanguage(lang)
            }
        }
    }

    // MARK: - Speaking, Testing & Synthesis

    func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if selectedOption.isSystem {
            testSpeech(trimmed, mode: .systemVoice)
        } else if selectedOption.isMLX || preferDirectWAVPlayer {
            testSpeech(trimmed, mode: .directWAV)
        } else {
            testSpeech(trimmed, mode: .activeEngine)
        }
    }

    /// Runs a diagnostic TTS or audio test and records route, volume, duration,
    /// peak amplitude, and any automatic fallback in `lastTestReport`.
    func testSpeech(_ text: String, mode: TestMode) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        stop()

        if mode == .toneChime {
            runAudioToneTest()
            return
        }

        guard !trimmed.isEmpty else {
            lastTestReport = "Enter test text first."
            return
        }

        if mode == .systemVoice || selectedOption.isSystem {
            speakWithSystemVoice(trimmed)
            return
        }

        if selectedOption.isMLX {
            let option = selectedOption
            isSpeaking = true
            lastTestReport = "Synthesizing with \(option.title)…"
            playback = Task { [weak self] in
                guard let self else { return }
                await self.runMLXSpeak(text: trimmed, option: option)
            }
            return
        }

        guard #available(iOS 18.0, *), let currentBackend = backend as? Backend else {
            lastTestReport = "Phonon not loaded (\(stateLabel)); using Apple System Voice."
            speakWithSystemVoice(trimmed)
            return
        }

        let forceDirectWAV = (mode == .directWAV) || preferDirectWAVPlayer
        isSpeaking = true
        lastTestReport = "Synthesizing with \(currentBackend.modelId) (\(useNeuralEngine ? "ANE" : "CPU FP32"))…"

        playback = Task { [weak self] in
            guard let self else { return }
            await self.runPhononSpeak(
                text: trimmed,
                backend: currentBackend,
                useDirectWAV: forceDirectWAV,
                allowCPURetry: self.useNeuralEngine
            )
        }
    }

    private func runMLXSpeak(text: String, option: ModelOption) async {
        guard let repoId = option.mlxRepoId else {
            speakWithSystemVoice(text)
            return
        }
        if MLXDailyTTSEngine.shared.activeRepoId != repoId {
            await loadMLXDailyModel(option: option)
        }
        guard !Task.isCancelled, MLXDailyTTSEngine.shared.activeRepoId == repoId else {
            isSpeaking = false
            return
        }

        let started = CFAbsoluteTimeGetCurrent()
        do {
            let voice = selectedVoice ?? option.presetVoices.first
            let (samples, sampleRate) = try await MLXDailyTTSEngine.shared.synthesize(
                text: text,
                voice: voice,
                language: nil
            )
            guard !Task.isCancelled else {
                isSpeaking = false
                return
            }

            let wallSec = max(0.001, CFAbsoluteTimeGetCurrent() - started)
            let durationSec = Double(samples.count) / Double(max(1, sampleRate))
            let rtf = durationSec / wallSec
            var peak: Float = 0
            for s in samples where s.isFinite {
                let a = abs(s)
                if a > peak { peak = a }
            }

            lastFirstChunkMilliseconds = wallSec * 1000.0
            lastRealtimeFactor = rtf
            refreshAudioDiagnostics()

            guard samples.count > 0, peak >= 1e-4 else {
                lastTestReport = "MLX TTS returned silent PCM (peak=\(String(format: "%.5f", peak))) — fell back to Apple System Voice"
                speakWithSystemVoice(text)
                return
            }

            let wav = Self.encodePCM16WAV(samples: samples, sampleRate: UInt32(sampleRate))
            try playWAVData(wav)
            let volPct = Int((lastOutputVolume * 100).rounded())
            let muteHint = volPct == 0 ? " (Device volume is 0%!)" : ""
            lastTestReport = String(
                format: "OK · %@ (MLX) · %.2fs · %.1fx RT · peak %.2f · %@ %d%%%@",
                option.id, durationSec, rtf, peak, lastOutputRoute, volPct, muteHint
            )
            appLog("tts: \(lastTestReport)", source: "tts")
        } catch is CancellationError {
            isSpeaking = false
        } catch {
            guard !Task.isCancelled else { return }
            appLog("tts: MLX speak failed — \(error.localizedDescription); falling back to Apple System Voice", source: "tts")
            lastTestReport = "MLX error (\(error.localizedDescription)) — fell back to Apple System Voice"
            speakWithSystemVoice(text)
        }
    }

    /// Plays a 440 Hz -> 660 Hz chime via `AVAudioPlayer` to verify iPad audio output
    /// independently of Phonon, MLX, or AVSpeechSynthesizer.
    func runAudioToneTest() {
        stop()
        if let err = activatePlaybackSession() {
            lastTestReport = "Audio session failed: \(err)"
            return
        }
        let sr = 24_000
        let count = Int(Double(sr) * 0.45)
        var samples = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / Double(sr)
            let freq = t < 0.22 ? 440.0 : 660.0
            let env = min(1.0, min(t * 40.0, (0.45 - t) * 20.0))
            samples[i] = Float(sin(2.0 * Double.pi * freq * t) * 0.35 * max(0.0, env))
        }
        let wav = Self.encodePCM16WAV(samples: samples, sampleRate: UInt32(sr))
        do {
            try playWAVData(wav)
            let volPct = Int((lastOutputVolume * 100).rounded())
            lastTestReport = "Beep played via AVAudioPlayer · route: \(lastOutputRoute) · vol: \(volPct)%"
            appLog("tts: \(lastTestReport)", source: "tts")
        } catch {
            lastTestReport = "Audio playback failed: \(error.localizedDescription)"
            appLog("tts: beep test failed — \(error.localizedDescription)", source: "tts")
        }
    }

    @available(iOS 18.0, *)
    private func runPhononSpeak(
        text: String,
        backend activeBackend: Backend,
        useDirectWAV: Bool,
        allowCPURetry: Bool
    ) async {
        let engine = activeBackend.phonon
        let player = activeBackend.player
        let started = CFAbsoluteTimeGetCurrent()

        var streamToEngine = !useDirectWAV
        if streamToEngine {
            do {
                try player.prepareForPlayback()
            } catch {
                appLog("tts: AVAudioEngine failed to start (\(error.localizedDescription)); using Direct WAV player", source: "tts")
                streamToEngine = false
            }
        }

        let collector = SampleCollector()
        do {
            let stats = try await engine.speak(text) { chunk in
                collector.append(chunk)
                if streamToEngine {
                    player.enqueue(chunk)
                }
            }
            guard !Task.isCancelled else { return }

            let (samples, peak) = collector.snapshot()
            let first = stats.timeToFirstAudio
            let firstMs = Double(first.components.seconds) * 1000
                + Double(first.components.attoseconds) / 1e15
            let durationSec = Double(samples.count) / Phonon.sampleRate
            let isDegenerateShort = durationSec < 0.2 && text.count >= 16
            let isSilentPCM = peak < 1e-4

            lastFirstChunkMilliseconds = firstMs
            lastRealtimeFactor = stats.realtimeFactor
            refreshAudioDiagnostics()

            appLog(String(
                format: "tts: %@ (%@) %.0fms ttfa · %.1fx RT · %.2fs (%d frames) · peak=%.4f · route=%@ · vol=%.0f%%",
                activeBackend.modelId,
                useNeuralEngine ? "ANE" : "CPU",
                firstMs,
                stats.realtimeFactor,
                durationSec,
                stats.frames,
                peak,
                lastOutputRoute,
                lastOutputVolume * 100
            ), source: "tts")

            // Core ML on ANE (fp16) can occasionally produce NaN-silenced frames
            // (zeroed by ptts-ffi) or 1-frame EOS. Automatically switch to CPU FP32 once.
            if (isSilentPCM || isDegenerateShort) && allowCPURetry {
                let reason = isSilentPCM
                    ? String(format: "silent PCM (peak=%.5f)", peak)
                    : String(format: "short audio (%.2fs)", durationSec)
                appLog("tts: ANE produced \(reason) — auto-retrying Phonon on CPU FP32", source: "tts")
                lastTestReport = "ANE produced \(reason) — switching to CPU FP32…"
                useNeuralEngine = false
                let dir = Self.directory(for: activeBackend.modelId)
                await load(at: dir, modelId: activeBackend.modelId)
                if !Task.isCancelled, let cpuBackend = self.backend as? Backend {
                    await runPhononSpeak(
                        text: text,
                        backend: cpuBackend,
                        useDirectWAV: true,
                        allowCPURetry: false
                    )
                    return
                }
            }

            if isSilentPCM || isDegenerateShort {
                let reason = isSilentPCM
                    ? String(format: "silent PCM (peak=%.5f)", peak)
                    : String(format: "short audio (%.2fs)", durationSec)
                appLog("tts: Phonon still produced \(reason); falling back to Apple System Voice", source: "tts")
                lastTestReport = "Phonon produced \(reason) — fell back to Apple System Voice"
                speakWithSystemVoice(text)
                return
            }

            if !streamToEngine {
                if let err = activatePlaybackSession() {
                    lastTestReport = "Synthesized \(String(format: "%.2fs", durationSec)) but audio session failed: \(err)"
                    isSpeaking = false
                    return
                }
                let wav = Self.encodePCM16WAV(samples: samples, sampleRate: UInt32(Phonon.sampleRate))
                try playWAVData(wav)
            } else {
                let remaining = max(0.1, durationSec - (CFAbsoluteTimeGetCurrent() - started))
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(remaining))
                    self?.isSpeaking = false
                }
            }

            let volPct = Int((lastOutputVolume * 100).rounded())
            let modeLabel = streamToEngine ? "AVAudioEngine" : "AVAudioPlayer"
            let unitLabel = useNeuralEngine ? "ANE" : "CPU FP32"
            let muteHint = volPct == 0 ? " (Device volume is 0%!)" : ""
            lastTestReport = String(
                format: "OK · %@ (%@ · %@) · %.2fs · peak %.2f · %@ %d%%%@",
                activeBackend.modelId, unitLabel, modeLabel, durationSec, peak, lastOutputRoute, volPct, muteHint
            )
        } catch is CancellationError {
            isSpeaking = false
        } catch {
            guard !Task.isCancelled else { return }
            appLog("tts: speak failed — \(error.localizedDescription); falling back to Apple System Voice", source: "tts")
            lastTestReport = "Phonon error (\(error.localizedDescription)) — fell back to Apple System Voice"
            speakWithSystemVoice(text)
        }
    }

    func playWAVData(_ wav: Data) throws {
        _ = activatePlaybackSession()
        directPlayer?.stop()
        let player = try AVAudioPlayer(data: wav)
        player.delegate = self
        player.volume = 1.0
        player.prepareToPlay()
        guard player.play() else {
            throw NSError(domain: "PhononTTS", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "AVAudioPlayer.play() returned false (route: \(lastOutputRoute))"
            ])
        }
        directPlayer = player
        isSpeaking = true
    }

    private func speakWithSystemVoice(_ text: String) {
        _ = activatePlaybackSession()
        let synth = synthesizer ?? AVSpeechSynthesizer()
        synth.delegate = self
        synthesizer = synth
        let utterance = AVSpeechUtterance(string: text)
        if !selectedSystemVoiceId.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: selectedSystemVoiceId) {
            utterance.voice = voice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        }
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, systemRate))
        utterance.pitchMultiplier = min(2.0, max(0.5, systemPitch))
        utterance.volume = 1.0
        isSpeaking = true
        synth.speak(utterance)
        let volPct = Int((lastOutputVolume * 100).rounded())
        let voiceName = utterance.voice?.name ?? "Default"
        let muteHint = volPct == 0 ? " (Device volume is 0%!)" : ""
        lastTestReport = "Apple System Voice (\(voiceName)) · \(lastOutputRoute) \(volPct)%\(muteHint)"
        appLog("tts: \(lastTestReport)", source: "tts")
    }

    /// Synthesizes `text` into a 16-bit mono PCM WAV for the local OpenAI
    /// `/v1/audio/speech` endpoint using the active Phonon Core ML or MLX TTS backend.
    func synthesizeWAV(_ text: String, voice: String? = nil) async throws -> Data {
        if selectedOption.isMLX, let repoId = selectedOption.mlxRepoId {
            if MLXDailyTTSEngine.shared.activeRepoId != repoId {
                await loadMLXDailyModel(option: selectedOption)
            }
            let chosenVoice = (voice?.isEmpty == false ? voice : nil) ?? selectedVoice ?? selectedOption.presetVoices.first
            let (samples, sr) = try await MLXDailyTTSEngine.shared.synthesize(
                text: text,
                voice: chosenVoice,
                language: nil
            )
            return Self.encodePCM16WAV(samples: samples, sampleRate: UInt32(sr))
        }
        guard #available(iOS 18.0, *), let backend = backend as? Backend else {
            throw NSError(domain: "PhononTTS", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "TTS model is not ready. Open Settings → Speech to load or download a TTS model."
            ])
        }
        if let voice, !voice.isEmpty, backend.phonon.voices.contains(voice), backend.phonon.voice != voice {
            try await backend.phonon.setVoice(voice)
        }
        let samples = try await backend.phonon.synthesize(text)
        return Self.encodePCM16WAV(samples: samples, sampleRate: UInt32(Phonon.sampleRate))
    }

    func stop() {
        playback?.cancel()
        playback = nil
        directPlayer?.stop()
        directPlayer = nil
        if #available(iOS 18.0, *) {
            (backend as? Backend)?.player.stop()
        }
        synthesizer?.stopSpeaking(at: .immediate)
        isSpeaking = false
    }

    func setVoice(_ name: String) {
        if selectedOption.isMLX {
            selectedVoice = name
            UserDefaults.standard.set(name, forKey: Key.mlxVoicePrefix + selectedOption.id)
            return
        }
        if #available(iOS 18.0, *), let engine = (backend as? Backend)?.phonon {
            Task {
                do {
                    try await engine.setVoice(name)
                    await MainActor.run { self.selectedVoice = name }
                } catch {
                    await MainActor.run {
                        appLog("tts: voice '\(name)' rejected — \(error.localizedDescription)", source: "tts")
                    }
                }
            }
            return
        }
        selectedVoice = name
    }

    private var stateLabel: String {
        switch state {
        case .systemFallback: return "system fallback"
        case .notInstalled: return "not installed"
        case .downloading(let f): return String(format: "downloading %.0f%%", f * 100)
        case .loading: return "loading"
        case .ready: return "ready"
        case .failed(let msg): return "failed: \(msg)"
        }
    }

    // MARK: - Delegates

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            if self.directPlayer?.isPlaying != true {
                self.directPlayer = nil
                self.isSpeaking = false
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = false
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = false
        }
    }

    // MARK: - WAV Encoding

    nonisolated static func encodePCM16WAV(samples: [Float], sampleRate: UInt32) -> Data {
        let dataSize = UInt32(samples.count * 2)
        let chunkSize = 36 + dataSize
        var data = Data(capacity: Int(44 + dataSize))
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        appendLE(chunkSize)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(UInt16(1))
        appendLE(sampleRate)
        appendLE(sampleRate * 2)
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        appendLE(dataSize)
        for s in samples {
            let finite = s.isFinite ? s : 0.0
            let clamped = max(-1.0, min(1.0, finite))
            let pcm = Int16(clamped * 32767.0)
            appendLE(pcm)
        }
        return data
    }
}

/// Thread-safe PCM accumulator used during `Phonon.speak` streaming callbacks.
private final class SampleCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var peak: Float = 0

    func append(_ chunk: [Float]) {
        var localPeak: Float = 0
        for s in chunk where s.isFinite {
            let a = abs(s)
            if a > localPeak { localPeak = a }
        }
        lock.lock()
        samples.append(contentsOf: chunk)
        if localPeak > peak { peak = localPeak }
        lock.unlock()
    }

    func snapshot() -> ([Float], Float) {
        lock.lock()
        let copy = samples
        let p = peak
        lock.unlock()
        return (copy, p)
    }
}
