import AVFoundation
import Foundation

/// On-device text-to-speech manager supporting:
/// - **Prebundled Phonon 31M** (`gradium/phonon-31m-en`, Apache-2.0, Core ML on Apple Neural Engine)
/// - **Downloadable Phonon 40M** HuggingFace Core ML packs (Multilingual EN/FR/DE/ES/PT + single-language HQ packs)
/// - **Apple System Voices** (`AVSpeechSynthesizer` across all installed iOS/iPadOS languages, rates & pitches)
@MainActor
final class PhononTTSEngine: ObservableObject {

    static let shared = PhononTTSEngine()

    struct ModelOption: Identifiable, Hashable {
        let id: String
        let title: String
        let subtitle: String
        let defaultLanguage: String
        let isSystem: Bool
        let isPrebundled: Bool
        let downloadBaseURL: URL?
    }

    /// Verified Core ML Phonon bundles + Apple System Voice.
    static let catalog: [ModelOption] = [
        ModelOption(
            id: "phonon-31m-en",
            title: "Phonon 31M · English (Prebundled)",
            subtitle: "Apache-2.0 · 31M Core ML · ANE streaming",
            defaultLanguage: "en",
            isSystem: false,
            isPrebundled: true,
            downloadBaseURL: URL(string: "https://huggingface.co/mosiah/phonon-31m-en-coreml/resolve/main/")
        ),
        ModelOption(
            id: "phonon-40m-multilingual",
            title: "Phonon 40M · Multilingual (HF)",
            subtitle: "EN / FR / DE / ES / PT · 40M Core ML",
            defaultLanguage: "en",
            isSystem: false,
            isPrebundled: false,
            downloadBaseURL: URL(string: "https://huggingface.co/itsmechico/phonon-40m-multilingual-coreml/resolve/main/")
        ),
        ModelOption(
            id: "phonon-40m-en",
            title: "Phonon 40M · English HQ (HF)",
            subtitle: "40M English · Core ML ANE",
            defaultLanguage: "en",
            isSystem: false,
            isPrebundled: false,
            downloadBaseURL: URL(string: "https://huggingface.co/itsmechico/phonon-40m-en-coreml/resolve/main/")
        ),
        ModelOption(
            id: "phonon-40m-fr",
            title: "Phonon 40M · French (HF)",
            subtitle: "40M Français · Core ML ANE",
            defaultLanguage: "fr",
            isSystem: false,
            isPrebundled: false,
            downloadBaseURL: URL(string: "https://huggingface.co/itsmechico/phonon-40m-fr-coreml/resolve/main/")
        ),
        ModelOption(
            id: "phonon-40m-de",
            title: "Phonon 40M · German (HF)",
            subtitle: "40M Deutsch · Core ML ANE",
            defaultLanguage: "de",
            isSystem: false,
            isPrebundled: false,
            downloadBaseURL: URL(string: "https://huggingface.co/itsmechico/phonon-40m-de-coreml/resolve/main/")
        ),
        ModelOption(
            id: "phonon-40m-es",
            title: "Phonon 40M · Spanish (HF)",
            subtitle: "40M Español · Core ML ANE",
            defaultLanguage: "es",
            isSystem: false,
            isPrebundled: false,
            downloadBaseURL: URL(string: "https://huggingface.co/itsmechico/phonon-40m-es-coreml/resolve/main/")
        ),
        ModelOption(
            id: "phonon-40m-pt",
            title: "Phonon 40M · Portuguese (HF)",
            subtitle: "40M Português · Core ML ANE",
            defaultLanguage: "pt",
            isSystem: false,
            isPrebundled: false,
            downloadBaseURL: URL(string: "https://huggingface.co/itsmechico/phonon-40m-pt-coreml/resolve/main/")
        ),
        ModelOption(
            id: "apple-system",
            title: "Apple System Voice (AVSpeech)",
            subtitle: "All iOS/iPadOS voices (EN/ZH/JA/KO/…)",
            defaultLanguage: "en",
            isSystem: true,
            isPrebundled: true,
            downloadBaseURL: nil
        ),
    ]

    static let languageChoices: [(code: String, label: String)] = [
        ("en", "English"),
        ("fr", "French"),
        ("de", "German"),
        ("es", "Spanish"),
        ("pt", "Portuguese"),
        ("it", "Italian"),
        ("ja", "Japanese"),
        ("zh", "Chinese"),
        ("ko", "Korean"),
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
        static let language = "tts.languageCode"
        static let systemVoice = "tts.systemVoiceId"
        static let systemRate = "tts.systemRate"
        static let systemPitch = "tts.systemPitch"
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

    init() {
        let d = UserDefaults.standard
        selectedModelId = d.string(forKey: Key.modelId) ?? "phonon-31m-en"
        useNeuralEngine = d.object(forKey: Key.useANE) as? Bool ?? true
        selectedLanguageCode = d.string(forKey: Key.language) ?? "en"
        selectedSystemVoiceId = d.string(forKey: Key.systemVoice)
            ?? AVSpeechSynthesisVoice(language: "en-US")?.identifier ?? ""
        systemRate = d.object(forKey: Key.systemRate) as? Float ?? AVSpeechUtteranceDefaultSpeechRate
        systemPitch = d.object(forKey: Key.systemPitch) as? Float ?? 1.0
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
        if option.isSystem { return true }
        guard #available(iOS 18.0, *) else { return false }
        if PhononModels.isInstalled(at: Self.directory(for: option.id)) { return true }
        if option.isPrebundled, Self.findBundledModelDirectory() != nil { return true }
        return false
    }

    // MARK: - Lifecycle

    func prepare() async {
        await activate(modelId: selectedModelId)
    }

    func activate(modelId: String) async {
        selectedModelId = modelId
        let option = selectedOption
        if option.isSystem {
            stop()
            backend = nil
            voices = []
            availableLanguages = []
            state = .systemFallback
            appLog("tts: using Apple System Voice", source: "tts")
            return
        }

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
        if PhononModels.isInstalled(at: dir) {
            await load(at: dir, modelId: option.id)
            return
        }

        if option.isPrebundled, let found = Self.findBundledModelDirectory() {
            appLog("tts: installing prebundled \(option.id) from \(found.path)", source: "tts")
            state = .loading
            do {
                let installed = try PhononModels.install(bundled: found, to: dir)
                await load(at: installed, modelId: option.id)
            } catch {
                state = .failed(error.localizedDescription)
                appLog("tts: phonon install failed — \(error.localizedDescription)", source: "tts")
            }
            return
        }

        backend = nil
        voices = []
        state = .notInstalled
        appLog("tts: \(option.id) is not installed yet — tap Download to fetch from Hugging Face", source: "tts")
    }

    func reloadCurrentBackend() async {
        await activate(modelId: selectedModelId)
    }

    func downloadSelectedModel() async {
        guard let url = selectedOption.downloadBaseURL else { return }
        await downloadModels(from: url, modelId: selectedOption.id)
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

    func deleteDownloadedModel(_ option: ModelOption) {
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
            appLog(String(format: "tts: %@ ready in %.2fs · %d voices · %@ · %.0f Hz",
                          modelId,
                          CFAbsoluteTimeGetCurrent() - started,
                          engine.voices.count,
                          useNeuralEngine ? "ANE" : "CPU",
                          Phonon.sampleRate), source: "tts")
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

    // MARK: - Speaking & Synthesis

    func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stop()

        if !selectedOption.isSystem, #available(iOS 18.0, *), let backend = backend as? Backend {
            let engine = backend.phonon
            let player = backend.player
            player.ensureRunning()
            playback = Task { [weak self] in
                do {
                    let stats = try await engine.speak(trimmed) { chunk in
                        player.enqueue(chunk)
                    }
                    guard !Task.isCancelled else { return }
                    let first = stats.timeToFirstAudio
                    let firstMs = Double(first.components.seconds) * 1000
                        + Double(first.components.attoseconds) / 1e15
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        self?.lastFirstChunkMilliseconds = firstMs
                        self?.lastRealtimeFactor = stats.realtimeFactor
                        appLog(String(format: "tts: first audio %.0f ms · %.1fx realtime · %.1fs audio (%d frames)",
                                      firstMs, stats.realtimeFactor, stats.audioSeconds, stats.frames), source: "tts")
                        // Guard against degenerate single-frame EOS on Core ML: fall back so speech is audible.
                        if stats.audioSeconds < 0.2 && trimmed.count >= 16 {
                            appLog("tts: Phonon produced degenerate short audio (\(String(format: "%.2fs", stats.audioSeconds))); falling back to Apple System Voice", source: "tts")
                            self?.speakWithSystemVoice(trimmed)
                        }
                    }
                } catch is CancellationError {
                    // User stopped playback.
                } catch {
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        appLog("tts: speak failed — \(error.localizedDescription); falling back to Apple System Voice", source: "tts")
                        self?.speakWithSystemVoice(trimmed)
                    }
                }
            }
            return
        }

        speakWithSystemVoice(trimmed)
    }

    private func speakWithSystemVoice(_ text: String) {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.mixWithOthers])
        try? session.setActive(true)
        #endif
        let synth = synthesizer ?? AVSpeechSynthesizer()
        synthesizer = synth
        let utterance = AVSpeechUtterance(string: text)
        if !selectedSystemVoiceId.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: selectedSystemVoiceId) {
            utterance.voice = voice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        }
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, systemRate))
        utterance.pitchMultiplier = min(2.0, max(0.5, systemPitch))
        synth.speak(utterance)
    }

    /// Synthesizes `text` into a 24 kHz 16-bit mono PCM WAV for the local OpenAI
    /// `/v1/audio/speech` endpoint using the active Phonon Core ML backend.
    func synthesizeWAV(_ text: String, voice: String? = nil) async throws -> Data {
        guard #available(iOS 18.0, *), let backend = backend as? Backend else {
            throw NSError(domain: "PhononTTS", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Phonon TTS model is not ready. Open Settings → Speech to load or download a Phonon bundle."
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
        if #available(iOS 18.0, *) {
            (backend as? Backend)?.player.stop()
        }
        synthesizer?.stopSpeaking(at: .immediate)
    }

    func setVoice(_ name: String) {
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

    private static func encodePCM16WAV(samples: [Float], sampleRate: UInt32) -> Data {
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
            let clamped = max(-1.0, min(1.0, s))
            let pcm = Int16(clamped * 32767.0)
            appendLE(pcm)
        }
        return data
    }
}
