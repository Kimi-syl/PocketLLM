import AVFoundation
import Foundation
import MLX
import MLXAudioCore
import MLXAudioTTS
import MLXRandom

/// Long-form studio audio generator for the dedicated **Audio** tab.
///
/// Runs larger MLX TTS models (Qwen3-TTS 1.7B VoiceDesign / CustomVoice, VoxCPM2 48 kHz,
/// Orpheus 3B, Chatterbox Multilingual, Kokoro 82M, or custom HF MLX repos), splits long
/// multi-paragraph scripts at sentence boundaries, streams each chunk directly into a
/// disk-backed 16-bit PCM `.wav` in `Documents/GeneratedAudio/`, clears MLX GPU cache
/// between chunks so RAM stays flat, and supports optional saved Voice Profiles for
/// long-form voice cloning.
@MainActor
final class AudioStudioEngine: NSObject, ObservableObject, AVAudioPlayerDelegate {

    static let shared = AudioStudioEngine()

    enum VoiceInputMode: Hashable {
        case presetList([String])
        case customVoiceWithStyle([String])
        case voiceDesignPrompt
        case optionalClone
    }

    struct StudioModelOption: Identifiable, Hashable {
        let id: String
        let title: String
        let subtitle: String
        let repoId: String
        let sizeLabel: String
        let voiceMode: VoiceInputMode
        let supportsMultilingual: Bool
        let supportsVoiceCloning: Bool
    }

    struct SavedAudioItem: Identifiable, Hashable {
        let url: URL
        let filename: String
        let durationSeconds: Double
        let sizeBytes: Int64
        let modifiedAt: Date
        var id: String { url.path }
    }

    static let catalog: [StudioModelOption] = [
        StudioModelOption(
            id: "qwen3-voicedesign-4bit",
            title: "Qwen3-TTS 1.7B VoiceDesign (4-bit)",
            subtitle: "2.21 GB · Describe any voice in natural language · Multilingual",
            repoId: "mlx-community/Qwen3-TTS-12Hz-1.7B-VoiceDesign-4bit",
            sizeLabel: "2.21 GB",
            voiceMode: .voiceDesignPrompt,
            supportsMultilingual: true,
            supportsVoiceCloning: false
        ),
        StudioModelOption(
            id: "qwen3-customvoice-1.7b-4bit",
            title: "Qwen3-TTS 1.7B CustomVoice (4-bit)",
            subtitle: "2.21 GB · Named ZH/EN speakers + emotion & style instructions",
            repoId: "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-4bit",
            sizeLabel: "2.21 GB",
            voiceMode: .customVoiceWithStyle(["Vivian", "Serena", "Uncle_Fu", "Dylan", "Eric", "Ryan", "Aiden"]),
            supportsMultilingual: true,
            supportsVoiceCloning: false
        ),
        StudioModelOption(
            id: "qwen3-customvoice-0.6b-8bit",
            title: "Qwen3-TTS 0.6B CustomVoice (8-bit)",
            subtitle: "1.88 GB · Lighter ZH/EN speakers + emotion control",
            repoId: "mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-8bit",
            sizeLabel: "1.88 GB",
            voiceMode: .customVoiceWithStyle(["Vivian", "Serena", "Uncle_Fu", "Dylan", "Eric", "Ryan", "Aiden"]),
            supportsMultilingual: true,
            supportsVoiceCloning: false
        ),
        StudioModelOption(
            id: "omnivoice-bf16",
            title: "OmniVoice · Full bf16 (600+ Langs)",
            subtitle: "1.56 GB · Unquantized bf16 Qwen3 diffusion · strong long-form voice cloning",
            repoId: "mlx-community/OmniVoice-bf16",
            sizeLabel: "1.56 GB",
            voiceMode: .optionalClone,
            supportsMultilingual: true,
            supportsVoiceCloning: true
        ),
        StudioModelOption(
            id: "qwen3-base-1.7b-6bit",
            title: "Qwen3-TTS 1.7B Base (6-bit · Flagship Clone)",
            subtitle: "2.59 GB · Full 1.7B multilingual long-form narration with voice cloning",
            repoId: "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-6bit",
            sizeLabel: "2.59 GB",
            voiceMode: .optionalClone,
            supportsMultilingual: true,
            supportsVoiceCloning: true
        ),
        StudioModelOption(
            id: "voxcpm2-8bit",
            title: "VoxCPM2 2B (8-bit · 48 kHz Studio)",
            subtitle: "3.08 GB · Studio 48 kHz · 30+ languages · supports voice cloning",
            repoId: "mlx-community/VoxCPM2-8bit",
            sizeLabel: "3.08 GB",
            voiceMode: .optionalClone,
            supportsMultilingual: true,
            supportsVoiceCloning: true
        ),
        StudioModelOption(
            id: "voxcpm2-4bit",
            title: "VoxCPM2 2B (4-bit · 48 kHz Lighter)",
            subtitle: "2.20 GB · Studio 48 kHz · 30+ languages · supports voice cloning",
            repoId: "mlx-community/VoxCPM2-4bit",
            sizeLabel: "2.20 GB",
            voiceMode: .optionalClone,
            supportsMultilingual: true,
            supportsVoiceCloning: true
        ),
        StudioModelOption(
            id: "orpheus-3b-4bit",
            title: "Orpheus 3B Expressive (4-bit)",
            subtitle: "1.80 GB · Empathetic English · supports <laugh>, <sigh>, <gasp>",
            repoId: "mlx-community/orpheus-3b-0.1-ft-4bit",
            sizeLabel: "1.80 GB",
            voiceMode: .presetList(["tara", "leah", "jess", "leo", "dan", "mia", "zac", "zoe"]),
            supportsMultilingual: false,
            supportsVoiceCloning: false
        ),
        StudioModelOption(
            id: "chatterbox-multilingual",
            title: "Chatterbox Multilingual v3",
            subtitle: "2.59 GB · 23 languages · expressive + voice cloning",
            repoId: "mlx-community/chatterbox-multilingual-v3",
            sizeLabel: "2.59 GB",
            voiceMode: .optionalClone,
            supportsMultilingual: true,
            supportsVoiceCloning: true
        ),
        StudioModelOption(
            id: "qwen3-base-0.6b-4bit",
            title: "Qwen3-TTS 0.6B Base (4-bit)",
            subtitle: "1.63 GB · 10 languages · long-form narration with voice cloning",
            repoId: "mlx-community/Qwen3-TTS-12Hz-0.6B-Base-4bit",
            sizeLabel: "1.63 GB",
            voiceMode: .optionalClone,
            supportsMultilingual: true,
            supportsVoiceCloning: true
        ),
        StudioModelOption(
            id: "kokoro-82m-narrator",
            title: "Kokoro 82M Narrator (Fast)",
            subtitle: "371 MB · 50+ voices · ideal for very long books & articles",
            repoId: "mlx-community/Kokoro-82M-bf16",
            sizeLabel: "371 MB",
            voiceMode: .presetList([
                "af_heart", "af_bella", "af_sarah", "af_nova", "af_sky",
                "am_adam", "am_michael", "bf_emma", "bm_george",
                "jf_alpha", "zf_xiaobei", "zf_xiaoni", "zm_yunjian",
                "ff_siwis", "ef_dora", "if_sara", "pf_dora",
            ]),
            supportsMultilingual: false,
            supportsVoiceCloning: false
        ),
    ]

    static let languages: [String] = [
        "English", "Chinese", "Japanese", "Korean",
        "French", "German", "Spanish", "Portuguese",
        "Italian", "Russian",
    ]

    enum LoadState: Equatable {
        case unloaded
        case loading(String)
        case ready(String)
        case failed(String)
    }

    @Published var selectedModelId: String {
        didSet { UserDefaults.standard.set(selectedModelId, forKey: Key.modelId) }
    }
    @Published var customRepoId: String = ""
    @Published var useCustomRepo: Bool = false
    /// Fixed PRNG seed applied to every chunk in a long-audio job so voice timbre stays consistent.
    @Published var useFixedSeed: Bool = true
    @Published var seedText: String = "42"
    /// Caches one speaker embedding across all chunks (reusing a profile's embedding once, or
    /// locking Chunk 1's narrator voice on cloning-capable models when no profile is selected).
    @Published var lockNarratorVoice: Bool = true

    @Published private(set) var loadState: LoadState = .unloaded
    @Published private(set) var isGenerating: Bool = false
    @Published private(set) var currentChunkIndex: Int = 0
    @Published private(set) var totalChunks: Int = 0
    @Published private(set) var generatedSeconds: Double = 0
    @Published private(set) var statusMessage: String = ""
    @Published private(set) var lastError: String?

    @Published private(set) var savedRecordings: [SavedAudioItem] = []
    @Published private(set) var activePlaybackURL: URL?
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var playbackTime: Double = 0
    @Published private(set) var playbackDuration: Double = 0

    let outputDir: URL

    private enum Key {
        static let modelId = "audioStudio.selectedModelId"
    }

    private var loadedModel: (any SpeechGenerationModel)?
    private var loadedRepoId: String?
    private var generationTask: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var playbackTimer: Timer?

    var selectedOption: StudioModelOption {
        Self.catalog.first { $0.id == selectedModelId } ?? Self.catalog[0]
    }

    var effectiveRepoId: String {
        if useCustomRepo {
            return customRepoId.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return selectedOption.repoId
    }

    var isCurrentModelLoaded: Bool {
        loadedModel != nil && loadedRepoId == effectiveRepoId
    }

    override init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        outputDir = docs.appendingPathComponent("GeneratedAudio", isDirectory: true)
        selectedModelId = UserDefaults.standard.string(forKey: Key.modelId) ?? "qwen3-voicedesign-4bit"
        super.init()

        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        refreshSavedRecordings()

        ComputeCoordinator.shared.registerTextEngine(.audioStudio) { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.unloadModel() }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { self?.unloadModel() }
                }
            }
        }
    }

    // MARK: - Model Lifecycle

    func loadSelectedModel() async {
        if case .loading = loadState { return }
        let repo = effectiveRepoId
        guard !repo.isEmpty else {
            lastError = "Enter a valid Hugging Face MLX repository ID."
            return
        }
        if loadedModel != nil, loadedRepoId == repo {
            loadState = .ready(useCustomRepo ? repo : selectedOption.title)
            return
        }

        unloadModel()
        // Free other MLX audio / image engines first so 8 GB iPad stays well below Jetsam.
        MLXDailyTTSEngine.shared.unload()
        VoiceCloneEngine.shared.unloadModel()
        ComputeCoordinator.shared.freeImageEngine()

        lastError = nil
        let label = useCustomRepo ? repo : selectedOption.title
        loadState = .loading("Downloading / loading \(label)…")
        appLog("audio-studio: loading \(repo)", source: "tts")

        let token = AppSettings.shared.hfToken.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let model = try await TTS.loadModel(modelRepo: repo, hfToken: token.isEmpty ? nil : token)
            Memory.cacheLimit = 256 * 1024 * 1024
            loadedModel = model
            loadedRepoId = repo
            loadState = .ready(label)
            statusMessage = "\(label) ready (\(model.sampleRate) Hz)"
            appLog("audio-studio: ready \(repo) @ \(model.sampleRate) Hz", source: "tts")
        } catch {
            loadedModel = nil
            loadedRepoId = nil
            loadState = .failed(error.localizedDescription)
            lastError = error.localizedDescription
            appLog("audio-studio: load failed — \(error.localizedDescription)", source: "tts")
        }
    }

    func unloadModel() {
        generationTask?.cancel()
        generationTask = nil
        if loadedModel != nil {
            loadedModel = nil
            loadedRepoId = nil
            Memory.clearCache()
            appLog("audio-studio: unloaded model from RAM", source: "tts")
        }
        loadState = .unloaded
        isGenerating = false
    }

    func deleteSelectedModelCache() {
        let repo = effectiveRepoId
        if loadedRepoId == repo {
            unloadModel()
        }
        if !repo.isEmpty, let dir = MLXDailyTTSEngine.cacheDirectory(for: repo) {
            try? FileManager.default.removeItem(at: dir)
            statusMessage = "Deleted cached weights for \(repo)."
            appLog("audio-studio: deleted cache for \(repo)", source: "tts")
        }
    }

    func randomizeSeed() {
        seedText = String(UInt64.random(in: 1...999_999))
    }

    // MARK: - Long Audio Generation

    func generateLongAudio(
        text: String,
        title: String,
        voiceArgument: String?,
        language: String?,
        cloneProfile: VoiceCloneEngine.VoiceProfile?,
        maxChunkChars: Int = 260,
        sentencePause: Double = 0.25,
        paragraphPause: Double = 0.55
    ) {
        let chunks = LongTextChunker.split(text, maxChars: max(120, min(500, maxChunkChars)))
        guard !chunks.isEmpty else {
            lastError = "Enter or import text to generate audio."
            return
        }

        stopPlayback()
        generationTask?.cancel()
        lastError = nil
        isGenerating = true
        currentChunkIndex = 0
        totalChunks = chunks.count
        generatedSeconds = 0

        let jobSeed: UInt64 = {
            if useFixedSeed, let parsed = UInt64(seedText.trimmingCharacters(in: .whitespacesAndNewlines)), parsed > 0 {
                return parsed
            }
            return UInt64.random(in: 1...999_999)
        }()
        let shouldLockNarrator = lockNarratorVoice

        let cleanTitle = Self.sanitizedFilename(title)
        let stamp = Self.timestampString()
        let outFilename = cleanTitle.isEmpty ? "audio-\(stamp).wav" : "\(cleanTitle)-\(stamp).wav"
        let outURL = outputDir.appendingPathComponent(outFilename)
        let option = selectedOption
        let modelDisplayName = useCustomRepo ? effectiveRepoId : option.title
        let cloneClipURL = cloneProfile.map { VoiceCloneEngine.shared.clipURL(for: $0) }
        let cloneRefText = cloneProfile?.refText.trimmingCharacters(in: .whitespacesAndNewlines)

        PocketLiveActivityManager.shared.startModelRun(
            engineKind: "Audio",
            targetTab: "audio",
            modelName: modelDisplayName,
            metricPrimary: "0/\(chunks.count)",
            metricSecondary: "seed \(jobSeed)",
            progress: 0,
            detail: "Preparing speaker embedding…"
        )

        generationTask = Task { [weak self] in
            guard let self else { return }
            if !self.isCurrentModelLoaded {
                await self.loadSelectedModel()
            }
            guard !Task.isCancelled, let model = self.loadedModel else {
                self.isGenerating = false
                PocketLiveActivityManager.shared.endModelRun(
                    status: "failed",
                    modelName: modelDisplayName,
                    metricPrimary: "Failed",
                    metricSecondary: "\(PocketLiveActivityManager.freeMemoryMB()) MB free",
                    detail: self.lastError ?? "Model not loaded"
                )
                return
            }

            let sampleRate = model.sampleRate
            let writer: DiskPCM16WAVWriter
            do {
                writer = try DiskPCM16WAVWriter(url: outURL, sampleRate: UInt32(sampleRate))
            } catch {
                self.isGenerating = false
                self.lastError = "Could not create output WAV: \(error.localizedDescription)"
                PocketLiveActivityManager.shared.endModelRun(
                    status: "failed",
                    modelName: modelDisplayName,
                    metricPrimary: "Failed",
                    metricSecondary: "\(PocketLiveActivityManager.freeMemoryMB()) MB free",
                    detail: error.localizedDescription
                )
                return
            }

            let startedAll = CFAbsoluteTimeGetCurrent()
            var writtenChunks = 0
            var totalSamplesWritten: Int = 0
            let langArg: String? = (option.supportsMultilingual || self.useCustomRepo) ? language : nil

            // Cache ONE speaker embedding / decoded reference clip before the chunk loop.
            var cachedRefSamples: [Float]?
            var cachedRefText: String? = (cloneRefText?.isEmpty == false) ? cloneRefText : nil
            var cachedQwenConditioning: Qwen3TTSModel.Qwen3TTSReferenceConditioning?
            var speakerCachedLabel = ""

            do {
                if let clipURL = cloneClipURL {
                    self.statusMessage = "Caching speaker embedding (seed \(jobSeed))…"
                    let (_, refArr) = try loadAudioArray(from: clipURL, sampleRate: sampleRate)
                    let maxRefSamples = sampleRate * 12
                    let rawSamples = refArr.asArray(Float.self)
                    cachedRefSamples = rawSamples.count > maxRefSamples
                        ? Array(rawSamples.prefix(maxRefSamples))
                        : rawSamples

                    if let qwenModel = model as? Qwen3TTSModel,
                       let refSamples = cachedRefSamples,
                       let refTextVal = cachedRefText, !refTextVal.isEmpty {
                        let cond = try qwenModel.prepareReferenceConditioning(
                            refAudio: MLXArray(refSamples),
                            refText: refTextVal,
                            language: langArg
                        )
                        eval([cond.speakerEmbedding, cond.referenceSpeechCodes, cond.referenceTextTokenIDs].compactMap { $0 })
                        cachedQwenConditioning = cond
                        speakerCachedLabel = " · cached speaker emb"
                    } else {
                        speakerCachedLabel = " · cached ref audio"
                    }
                }

                for (idx, chunk) in chunks.enumerated() {
                    if Task.isCancelled { break }
                    self.currentChunkIndex = idx + 1
                    let frac = Double(idx) / Double(max(1, chunks.count))
                    self.statusMessage = String(
                        format: "Chunk %d/%d · %.1fs · seed %llu%@",
                        idx + 1, chunks.count, self.generatedSeconds, jobSeed, speakerCachedLabel
                    )
                    PocketLiveActivityManager.shared.updateModelRun(
                        modelName: modelDisplayName,
                        metricPrimary: "Chunk \(idx + 1)/\(chunks.count)",
                        metricSecondary: String(format: "%.1fs · %d MB free", self.generatedSeconds, PocketLiveActivityManager.freeMemoryMB()),
                        progress: frac,
                        detail: "seed \(jobSeed)\(speakerCachedLabel)",
                        force: true
                    )

                    // Apply the same fixed job seed before every chunk for consistent voice timbre.
                    MLXRandom.seed(jobSeed)

                    let output: MLXArray
                    if let qwenModel = model as? Qwen3TTSModel, let cachedCond = cachedQwenConditioning {
                        output = try await qwenModel.generate(
                            text: chunk.text,
                            conditioning: cachedCond,
                            generationParameters: qwenModel.defaultGenerationParameters
                        )
                    } else {
                        let refAudio: MLXArray? = cachedRefSamples.map { MLXArray($0) }
                        let voiceArg: String? = {
                            if refAudio != nil { return nil }
                            guard let v = voiceArgument?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else {
                                return nil
                            }
                            return v
                        }()
                        output = try await model.generate(
                            text: chunk.text,
                            voice: voiceArg,
                            refAudio: refAudio,
                            refText: refAudio != nil ? cachedRefText : nil,
                            language: langArg
                        )
                    }

                    var samples = output.asArray(Float.self)
                    Memory.clearCache()

                    guard !samples.isEmpty else { continue }

                    // When narrating without a saved voice profile on a cloning-capable model,
                    // lock & cache Chunk 1's voice as the job's single speaker embedding for Chunks 2..N.
                    if shouldLockNarrator && idx == 0 && cachedRefSamples == nil && option.supportsVoiceCloning {
                        let minLockSamples = sampleRate * 2
                        if samples.count >= minLockSamples {
                            let maxLockSamples = sampleRate * 10
                            let lockedSlice = samples.count > maxLockSamples
                                ? Array(samples.prefix(maxLockSamples))
                                : samples
                            cachedRefSamples = lockedSlice
                            cachedRefText = chunk.text
                            if let qwenModel = model as? Qwen3TTSModel,
                               let cond = try? qwenModel.prepareReferenceConditioning(
                                   refAudio: MLXArray(lockedSlice),
                                   refText: chunk.text,
                                   language: langArg
                               ) {
                                eval([cond.speakerEmbedding, cond.referenceSpeechCodes, cond.referenceTextTokenIDs].compactMap { $0 })
                                cachedQwenConditioning = cond
                                speakerCachedLabel = " · voice locked (emb)"
                            } else {
                                speakerCachedLabel = " · voice locked"
                            }
                        }
                    }

                    Self.applyEdgeFade(&samples, sampleRate: sampleRate, fadeMs: 5.0)
                    try writer.append(samples: samples)
                    totalSamplesWritten += samples.count
                    writtenChunks += 1

                    if idx + 1 < chunks.count {
                        let pauseSec = chunk.endsParagraph ? paragraphPause : sentencePause
                        let silenceCount = Int(Double(sampleRate) * max(0, pauseSec))
                        if silenceCount > 0 {
                            try writer.appendSilence(sampleCount: silenceCount)
                            totalSamplesWritten += silenceCount
                        }
                    }

                    self.generatedSeconds = Double(totalSamplesWritten) / Double(max(1, sampleRate))
                }

                try writer.finalize()
                let wallSec = max(0.001, CFAbsoluteTimeGetCurrent() - startedAll)
                let finalDuration = Double(totalSamplesWritten) / Double(max(1, sampleRate))
                let rtf = finalDuration / wallSec

                if writtenChunks == 0 {
                    try? FileManager.default.removeItem(at: outURL)
                    self.isGenerating = false
                    self.lastError = Task.isCancelled ? nil : "Model produced no audio samples."
                    self.statusMessage = Task.isCancelled ? "Cancelled." : ""
                    PocketLiveActivityManager.shared.endModelRun(
                        status: "failed",
                        modelName: modelDisplayName,
                        metricPrimary: "Empty",
                        metricSecondary: "\(PocketLiveActivityManager.freeMemoryMB()) MB free",
                        detail: self.lastError ?? "Cancelled"
                    )
                    return
                }

                self.isGenerating = false
                self.refreshSavedRecordings()
                let cancelSuffix = Task.isCancelled ? " (partial — cancelled)" : ""
                self.statusMessage = String(
                    format: "Saved %@ · %.1fs (%d/%d chunks · %.1fx RT · seed %llu%@)%@",
                    outFilename, finalDuration, writtenChunks, chunks.count, rtf, jobSeed, speakerCachedLabel, cancelSuffix
                )
                appLog("audio-studio: \(self.statusMessage)", source: "tts")
                PocketLiveActivityManager.shared.endModelRun(
                    status: "completed",
                    modelName: modelDisplayName,
                    metricPrimary: String(format: "%.1fs WAV", finalDuration),
                    metricSecondary: String(format: "%.1fx RT · seed %llu", rtf, jobSeed),
                    progress: 1.0,
                    detail: outFilename
                )
                try? self.play(url: outURL)
            } catch is CancellationError {
                try? writer.finalize()
                if writtenChunks == 0 {
                    try? FileManager.default.removeItem(at: outURL)
                } else {
                    self.refreshSavedRecordings()
                }
                self.isGenerating = false
                self.statusMessage = writtenChunks > 0
                    ? "Cancelled — saved partial audio (\(String(format: "%.1fs", self.generatedSeconds)))."
                    : "Cancelled."
                PocketLiveActivityManager.shared.endModelRun(
                    status: "completed",
                    modelName: modelDisplayName,
                    metricPrimary: String(format: "%.1fs partial", self.generatedSeconds),
                    metricSecondary: "\(writtenChunks)/\(chunks.count) chunks",
                    progress: Double(writtenChunks) / Double(max(1, chunks.count)),
                    detail: "Cancelled"
                )
            } catch {
                try? writer.finalize()
                if writtenChunks == 0 {
                    try? FileManager.default.removeItem(at: outURL)
                } else {
                    self.refreshSavedRecordings()
                }
                self.isGenerating = false
                self.lastError = error.localizedDescription
                appLog("audio-studio: generation failed at chunk \(self.currentChunkIndex) — \(error.localizedDescription)", source: "tts")
                PocketLiveActivityManager.shared.endModelRun(
                    status: "failed",
                    modelName: modelDisplayName,
                    metricPrimary: "Chunk \(self.currentChunkIndex) err",
                    metricSecondary: "\(PocketLiveActivityManager.freeMemoryMB()) MB free",
                    detail: error.localizedDescription
                )
            }
        }
    }

    func cancelGeneration() {
        generationTask?.cancel()
        generationTask = nil
    }

    func reportError(_ message: String) {
        lastError = message
        appLog("audio-studio: \(message)", source: "tts")
    }

    // MARK: - Playback & Library

    func refreshSavedRecordings() {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(
            at: outputDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        let mapped: [SavedAudioItem] = items.compactMap { url in
            guard url.pathExtension.lowercased() == "wav" else { return nil }
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(vals?.fileSize ?? 0)
            guard size > 44 else { return nil }
            let mod = vals?.contentModificationDate ?? Date.distantPast
            let duration: Double = {
                if let file = try? AVAudioFile(forReading: url) {
                    return Double(file.length) / max(1.0, file.processingFormat.sampleRate)
                }
                return 0
            }()
            return SavedAudioItem(
                url: url,
                filename: url.lastPathComponent,
                durationSeconds: duration,
                sizeBytes: size,
                modifiedAt: mod
            )
        }
        savedRecordings = mapped.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    func play(url: URL) throws {
        if activePlaybackURL == url, let p = player {
            if p.isPlaying {
                p.pause()
                isPlaying = false
            } else {
                p.play()
                isPlaying = true
                startPlaybackTimer()
            }
            return
        }

        stopPlayback()
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
        #endif

        let p = try AVAudioPlayer(contentsOf: url)
        p.delegate = self
        p.volume = 1.0
        p.prepareToPlay()
        guard p.play() else {
            throw NSError(domain: "AudioStudio", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "AVAudioPlayer could not start playback."
            ])
        }
        player = p
        activePlaybackURL = url
        playbackDuration = p.duration
        playbackTime = 0
        isPlaying = true
        startPlaybackTimer()
    }

    func seek(to seconds: Double) {
        guard let p = player else { return }
        let clamped = min(max(0, seconds), p.duration)
        p.currentTime = clamped
        playbackTime = clamped
    }

    func stopPlayback() {
        playbackTimer?.invalidate()
        playbackTimer = nil
        player?.stop()
        player = nil
        isPlaying = false
        playbackTime = 0
        playbackDuration = 0
        activePlaybackURL = nil
    }

    func deleteRecording(_ item: SavedAudioItem) {
        if activePlaybackURL == item.url {
            stopPlayback()
        }
        try? FileManager.default.removeItem(at: item.url)
        refreshSavedRecordings()
    }

    private func startPlaybackTimer() {
        playbackTimer?.invalidate()
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let p = self.player else { return }
                self.playbackTime = p.currentTime
                self.playbackDuration = p.duration
                if !p.isPlaying {
                    self.isPlaying = false
                }
            }
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            if self.player?.isPlaying != true {
                self.playbackTimer?.invalidate()
                self.playbackTimer = nil
                self.isPlaying = false
                self.playbackTime = self.playbackDuration
            }
        }
    }

    // MARK: - Helpers

    private static func applyEdgeFade(_ samples: inout [Float], sampleRate: Int, fadeMs: Double) {
        let n = min(samples.count / 2, Int(Double(sampleRate) * fadeMs / 1000.0))
        guard n > 1 else { return }
        for i in 0..<n {
            let gain = Float(i) / Float(n)
            samples[i] *= gain
            samples[samples.count - 1 - i] *= gain
        }
    }

    private static func sanitizedFilename(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let filtered = trimmed.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(filtered).replacingOccurrences(of: " ", with: "-")
        return String(collapsed.prefix(40))
    }

    private static func timestampString() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        return df.string(from: Date())
    }
}

// MARK: - Smart Long-Form Text Chunker (English + CJK)

struct TextChunk {
    let text: String
    let endsParagraph: Bool
}

enum LongTextChunker {
    private static let sentenceTerminators: Set<Character> = [".", "!", "?", "。", "！", "？", "；", ";"]
    private static let clauseTerminators: Set<Character> = [",", "，", "、", ":", "："]

    static func split(_ raw: String, maxChars: Int = 260) -> [TextChunk] {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let paragraphs = normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var result: [TextChunk] = []
        for para in paragraphs {
            let lines = para
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            var sentences: [String] = []
            for line in lines {
                sentences.append(contentsOf: splitIntoSentences(line))
            }

            var current = ""
            var paraChunks: [String] = []

            for sentence in sentences {
                if sentence.count > maxChars {
                    if !current.isEmpty {
                        paraChunks.append(current)
                        current = ""
                    }
                    paraChunks.append(contentsOf: splitOverlong(sentence, maxChars: maxChars))
                } else if current.isEmpty {
                    current = sentence
                } else if current.count + 1 + sentence.count <= maxChars {
                    current += " " + sentence
                } else {
                    paraChunks.append(current)
                    current = sentence
                }
            }
            if !current.isEmpty {
                paraChunks.append(current)
            }

            for (i, chunkText) in paraChunks.enumerated() {
                result.append(TextChunk(text: chunkText, endsParagraph: i == paraChunks.count - 1))
            }
        }
        return result
    }

    private static func splitIntoSentences(_ text: String) -> [String] {
        var out: [String] = []
        var buf = ""
        for ch in text {
            buf.append(ch)
            if sentenceTerminators.contains(ch) {
                let t = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { out.append(t) }
                buf = ""
            }
        }
        let rem = buf.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rem.isEmpty { out.append(rem) }
        return out
    }

    private static func splitOverlong(_ text: String, maxChars: Int) -> [String] {
        var clauses: [String] = []
        var buf = ""
        for ch in text {
            buf.append(ch)
            if clauseTerminators.contains(ch) {
                let t = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { clauses.append(t) }
                buf = ""
            }
        }
        let rem = buf.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rem.isEmpty { clauses.append(rem) }

        var packed: [String] = []
        var cur = ""
        for clause in clauses {
            if clause.count > maxChars {
                if !cur.isEmpty {
                    packed.append(cur)
                    cur = ""
                }
                // Hard wrap on spaces or character boundaries for very long unbroken spans.
                var slice = ""
                for word in clause.split(separator: " ", omittingEmptySubsequences: false) {
                    let w = String(word)
                    if slice.isEmpty {
                        if w.count <= maxChars {
                            slice = w
                        } else {
                            var start = w.startIndex
                            while start < w.endIndex {
                                let end = w.index(start, offsetBy: maxChars, limitedBy: w.endIndex) ?? w.endIndex
                                packed.append(String(w[start..<end]))
                                start = end
                            }
                        }
                    } else if slice.count + 1 + w.count <= maxChars {
                        slice += " " + w
                    } else {
                        packed.append(slice)
                        slice = w
                    }
                }
                if !slice.isEmpty { packed.append(slice) }
            } else if cur.isEmpty {
                cur = clause
            } else if cur.count + 1 + clause.count <= maxChars {
                cur += " " + clause
            } else {
                packed.append(cur)
                cur = clause
            }
        }
        if !cur.isEmpty { packed.append(cur) }
        return packed
    }
}

// MARK: - Disk-Backed Streaming 16-bit PCM WAV Writer

private final class DiskPCM16WAVWriter {
    private let handle: FileHandle
    private let sampleRate: UInt32
    private var dataBytesWritten: UInt32 = 0
    private var finalized = false

    init(url: URL, sampleRate: UInt32) throws {
        self.sampleRate = sampleRate
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        guard fm.createFile(atPath: url.path, contents: nil) else {
            throw NSError(domain: "DiskPCM16WAVWriter", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create WAV file at \(url.lastPathComponent)"
            ])
        }
        self.handle = try FileHandle(forWritingTo: url)
        try writeHeader(dataSize: 0)
    }

    deinit {
        if !finalized {
            try? finalize()
        }
    }

    func append(samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        var bytes = Data(capacity: samples.count * 2)
        for s in samples {
            let finite = s.isFinite ? s : 0.0
            let clamped = max(-1.0, min(1.0, finite))
            var pcm = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: &pcm) { bytes.append(contentsOf: $0) }
        }
        try handle.write(contentsOf: bytes)
        dataBytesWritten &+= UInt32(bytes.count)
    }

    func appendSilence(sampleCount: Int) throws {
        guard sampleCount > 0 else { return }
        let byteCount = sampleCount * 2
        try handle.write(contentsOf: Data(count: byteCount))
        dataBytesWritten &+= UInt32(byteCount)
    }

    func finalize() throws {
        guard !finalized else { return }
        finalized = true
        try handle.seek(toOffset: 0)
        try writeHeader(dataSize: dataBytesWritten)
        try? handle.synchronize()
        try? handle.close()
    }

    private func writeHeader(dataSize: UInt32) throws {
        let chunkSize = 36 &+ dataSize
        var hdr = Data(capacity: 44)
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { hdr.append(contentsOf: $0) }
        }
        hdr.append(contentsOf: Array("RIFF".utf8))
        appendLE(chunkSize)
        hdr.append(contentsOf: Array("WAVEfmt ".utf8))
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(UInt16(1))
        appendLE(sampleRate)
        appendLE(sampleRate * 2)
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        hdr.append(contentsOf: Array("data".utf8))
        appendLE(dataSize)
        try handle.write(contentsOf: hdr)
    }
}
