import AVFoundation
import Foundation
import MLX
import MLXAudioCore
import MLXAudioTTS

/// Dedicated on-device voice cloning engine powered by `mlx-audio-swift` (MLX GPU).
///
/// Kept completely separate from `PhononTTSEngine` (built-in Core ML TTS) so users
/// can record or import reference voice clips, manage saved voice profiles, and
/// synthesize cloned speech on demand without keeping extra model weights in RAM
/// alongside Qwen4-35B-A3B.
@MainActor
final class VoiceCloneEngine: NSObject, ObservableObject, AVAudioPlayerDelegate, AVAudioRecorderDelegate {

    static let shared = VoiceCloneEngine()

    struct CloneModelOption: Identifiable, Hashable {
        let id: String
        let title: String
        let subtitle: String
        let repoId: String
        let approxSizeLabel: String
        let supportsMultilingual: Bool
        let prefersRefText: Bool
    }

    struct VoiceProfile: Identifiable, Codable, Hashable {
        let id: UUID
        var name: String
        var filename: String
        var refText: String
        var language: String
        var durationSeconds: Double
        var createdAt: Date
    }

    enum LoadState: Equatable {
        case unloaded
        case loading(String)
        case ready(String)
        case failed(String)
    }

    static let catalog: [CloneModelOption] = [
        CloneModelOption(
            id: "omnivoice-bf16",
            title: "OmniVoice · Full bf16 (600+ Langs)",
            subtitle: "1.56 GB · Unquantized bf16 Qwen3 diffusion + HiggsAudioV2 codec · top likeness for 8 GB iPad",
            repoId: "mlx-community/OmniVoice-bf16",
            approxSizeLabel: "1.56 GB",
            supportsMultilingual: true,
            prefersRefText: true
        ),
        CloneModelOption(
            id: "qwen3-tts-1.7b-6bit",
            title: "Qwen3-TTS 1.7B Base (6-bit) · Flagship",
            subtitle: "2.59 GB · Full 1.7B multilingual (EN/ZH/JA/KO/EU) · add transcript for ICL cloning",
            repoId: "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-6bit",
            approxSizeLabel: "2.59 GB",
            supportsMultilingual: true,
            prefersRefText: true
        ),
        CloneModelOption(
            id: "qwen3-tts-1.7b-8bit",
            title: "Qwen3-TTS 1.7B Base (8-bit) · Max Quality",
            subtitle: "2.96 GB · Highest-fidelity 1.7B Qwen3 cloning (close Qwen4 LLM first on 8 GB iPad)",
            repoId: "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit",
            approxSizeLabel: "2.96 GB",
            supportsMultilingual: true,
            prefersRefText: true
        ),
        CloneModelOption(
            id: "voxcpm2-8bit",
            title: "VoxCPM2 2B (8-bit · 48 kHz Studio)",
            subtitle: "3.08 GB · 48 kHz Chinese / English / 30+ languages · rich timbre & prosody",
            repoId: "mlx-community/VoxCPM2-8bit",
            approxSizeLabel: "3.08 GB",
            supportsMultilingual: true,
            prefersRefText: true
        ),
        CloneModelOption(
            id: "chatterbox-multilingual-v3",
            title: "Chatterbox Multilingual v3 (Full fp16)",
            subtitle: "2.59 GB · Full 520M LLaMA fp16 · 23 languages · expressive zero-shot cloning",
            repoId: "mlx-community/chatterbox-multilingual-v3",
            approxSizeLabel: "2.59 GB",
            supportsMultilingual: true,
            prefersRefText: false
        ),
        CloneModelOption(
            id: "chatterbox-fp16",
            title: "Chatterbox English (Full fp16)",
            subtitle: "2.46 GB · Unquantized fp16 Resemble AI cloning · far stronger than Turbo 4-bit",
            repoId: "mlx-community/chatterbox-fp16",
            approxSizeLabel: "2.46 GB",
            supportsMultilingual: false,
            prefersRefText: false
        ),
        CloneModelOption(
            id: "spark-tts-0.5b-bf16",
            title: "Spark-TTS 0.5B (Full bf16)",
            subtitle: "2.79 GB · Unquantized BiCodec + ECAPA-TDNN + Wav2Vec2 · strong ZH/EN cloning",
            repoId: "mlx-community/Spark-TTS-0.5B-bf16",
            approxSizeLabel: "2.79 GB",
            supportsMultilingual: false,
            prefersRefText: true
        ),
        CloneModelOption(
            id: "irodori-tts-v5-fp16",
            title: "Irodori-TTS v5 Small (fp16)",
            subtitle: "2.68 GB · Unquantized fp16 · expressive Japanese & English cloning",
            repoId: "mlx-community/Irodori-TTS-v5-Small-fp16",
            approxSizeLabel: "2.68 GB",
            supportsMultilingual: false,
            prefersRefText: false
        ),
        CloneModelOption(
            id: "qwen3-tts-0.6b-8bit",
            title: "Qwen3-TTS 0.6B Base (8-bit · Lighter)",
            subtitle: "1.90 GB · Lighter multilingual cloning",
            repoId: "mlx-community/Qwen3-TTS-12Hz-0.6B-Base-8bit",
            approxSizeLabel: "1.90 GB",
            supportsMultilingual: true,
            prefersRefText: true
        ),
        CloneModelOption(
            id: "pocket-tts",
            title: "Pocket-TTS 100M (Lightweight)",
            subtitle: "229 MB · Fast basic English cloning",
            repoId: "mlx-community/pocket-tts",
            approxSizeLabel: "229 MB",
            supportsMultilingual: false,
            prefersRefText: false
        ),
    ]

    static let supportedLanguages: [String] = [
        "English",
        "Chinese",
        "Japanese",
        "Korean",
        "French",
        "German",
        "Spanish",
        "Portuguese",
        "Italian",
        "Russian",
    ]

    @Published var selectedModelId: String {
        didSet { UserDefaults.standard.set(selectedModelId, forKey: Key.modelId) }
    }
    @Published var useCustomRepo: Bool = false
    @Published var customRepoId: String = ""
    @Published private(set) var loadState: LoadState = .unloaded
    @Published private(set) var profiles: [VoiceProfile] = []
    @Published var selectedProfileId: UUID?

    @Published private(set) var isRecording = false
    @Published private(set) var recordingSeconds: Double = 0
    @Published private(set) var isGenerating = false
    @Published private(set) var isPlaying = false
    @Published private(set) var lastOutputURL: URL?
    @Published private(set) var lastStatus: String = ""
    @Published private(set) var lastError: String?

    private enum Key {
        static let modelId = "voiceClone.selectedModelId"
    }

    private var loadedModel: (any SpeechGenerationModel)?
    private var loadedModelId: String?
    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?
    private var recordingTimer: Timer?
    private var player: AVAudioPlayer?
    private var generationTask: Task<Void, Never>?

    let rootDir: URL
    let clipsDir: URL
    let outputsDir: URL
    private let profilesURL: URL

    var selectedModelOption: CloneModelOption {
        Self.catalog.first { $0.id == selectedModelId } ?? Self.catalog[0]
    }

    var effectiveRepoId: String {
        if useCustomRepo {
            return customRepoId.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return selectedModelOption.repoId
    }

    var selectedProfile: VoiceProfile? {
        profiles.first { $0.id == selectedProfileId }
    }

    var isModelLoaded: Bool {
        loadedModel != nil && loadedModelId == effectiveRepoId
    }

    override init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        rootDir = appSupport.appendingPathComponent("VoiceClones", isDirectory: true)
        clipsDir = rootDir.appendingPathComponent("clips", isDirectory: true)
        outputsDir = rootDir.appendingPathComponent("outputs", isDirectory: true)
        profilesURL = rootDir.appendingPathComponent("profiles.json")
        selectedModelId = UserDefaults.standard.string(forKey: Key.modelId) ?? "omnivoice-bf16"
        super.init()

        try? FileManager.default.createDirectory(at: clipsDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: outputsDir, withIntermediateDirectories: true)
        loadProfiles()

        ComputeCoordinator.shared.registerTextEngine(.voiceClone) { [weak self] in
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
        let displayTitle = useCustomRepo ? repo : selectedModelOption.title
        if loadedModel != nil, loadedModelId == repo {
            loadState = .ready(displayTitle)
            return
        }

        unloadModel()
        MLXDailyTTSEngine.shared.unload()
        AudioStudioEngine.shared.unloadModel()
        ComputeCoordinator.shared.freeImageEngine()
        lastError = nil
        loadState = .loading("Downloading / loading \(displayTitle)…")
        appLog("voice-clone: loading \(repo)", source: "tts")

        let token = AppSettings.shared.hfToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let hfToken: String? = token.isEmpty ? nil : token

        do {
            let model = try await TTS.loadModel(modelRepo: repo, hfToken: hfToken)
            Memory.cacheLimit = 256 * 1024 * 1024
            loadedModel = model
            loadedModelId = repo
            loadState = .ready(displayTitle)
            lastStatus = "\(displayTitle) ready (\(model.sampleRate) Hz)"
            appLog("voice-clone: ready \(repo) @ \(model.sampleRate) Hz", source: "tts")
        } catch {
            loadedModel = nil
            loadedModelId = nil
            loadState = .failed(error.localizedDescription)
            lastError = error.localizedDescription
            appLog("voice-clone: load failed — \(error.localizedDescription)", source: "tts")
        }
    }

    func unloadModel() {
        generationTask?.cancel()
        generationTask = nil
        if loadedModel != nil {
            loadedModel = nil
            loadedModelId = nil
            Memory.clearCache()
            appLog("voice-clone: unloaded model from RAM", source: "tts")
        }
        loadState = .unloaded
        isGenerating = false
    }

    /// Deletes only the currently selected model's cached weights to reclaim iPad storage.
    func deleteSelectedModelCache() {
        let repo = effectiveRepoId
        if loadedModelId == repo {
            unloadModel()
        }
        if !repo.isEmpty, let dir = MLXDailyTTSEngine.cacheDirectory(for: repo) {
            try? FileManager.default.removeItem(at: dir)
            lastStatus = "Deleted cached weights for \(repo)."
            appLog("voice-clone: deleted cache for \(repo)", source: "tts")
        } else {
            lastStatus = "No cached weights found for \(repo)."
        }
    }

    /// Removes all downloaded MLX audio model caches from Caches to free iPad storage.
    func clearDownloadedModelCache() {
        unloadModel()
        let fm = FileManager.default
        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let mlxAudioCache = caches.appendingPathComponent("huggingface/mlx-audio", isDirectory: true)
            if fm.fileExists(atPath: mlxAudioCache.path) {
                try? fm.removeItem(at: mlxAudioCache)
                lastStatus = "Cleared cached voice-cloning model weights."
                appLog("voice-clone: cleared \(mlxAudioCache.path)", source: "tts")
            } else {
                lastStatus = "No cached voice-cloning model weights found."
            }
        }
    }

    // MARK: - Reference Clip Recording & Import

    func startRecording() async {
        stopPlayback()
        lastError = nil

        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else {
            lastError = "Microphone permission denied. Enable Microphone access in iPad Settings or import an audio file."
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)

            let filename = "rec-\(UUID().uuidString.prefix(8)).wav"
            let url = clipsDir.appendingPathComponent(filename)
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: 24_000.0,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            let rec = try AVAudioRecorder(url: url, settings: settings)
            rec.delegate = self
            guard rec.record() else {
                lastError = "Failed to start microphone recording."
                restorePlaybackSession()
                return
            }
            recorder = rec
            recordingURL = url
            recordingSeconds = 0
            isRecording = true
            lastStatus = "Recording reference sample (aim for 5–10 seconds)…"

            recordingTimer?.invalidate()
            recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let rec = self.recorder, rec.isRecording else { return }
                    self.recordingSeconds = rec.currentTime
                }
            }
        } catch {
            lastError = "Recording failed: \(error.localizedDescription)"
            restorePlaybackSession()
        }
    }

    func stopRecording(profileName: String, refText: String, language: String) {
        recordingTimer?.invalidate()
        recordingTimer = nil
        let duration = recorder?.currentTime ?? recordingSeconds
        recorder?.stop()
        recorder = nil
        isRecording = false
        restorePlaybackSession()

        guard let url = recordingURL else { return }
        recordingURL = nil

        if duration < 1.5 {
            try? FileManager.default.removeItem(at: url)
            lastError = "Recording too short (\(String(format: "%.1fs", duration))). Record at least 3–10 seconds."
            return
        }

        let cleanName = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = VoiceProfile(
            id: UUID(),
            name: cleanName.isEmpty ? "Voice \(profiles.count + 1)" : cleanName,
            filename: url.lastPathComponent,
            refText: refText.trimmingCharacters(in: .whitespacesAndNewlines),
            language: language,
            durationSeconds: duration,
            createdAt: Date()
        )
        profiles.insert(profile, at: 0)
        selectedProfileId = profile.id
        saveProfiles()
        lastStatus = String(format: "Saved voice '%@' (%.1fs)", profile.name, duration)
        appLog("voice-clone: recorded profile '\(profile.name)' (\(String(format: "%.1fs", duration)))", source: "tts")
    }

    func importReferenceAudio(from sourceURL: URL, profileName: String, refText: String, language: String) {
        lastError = nil
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        do {
            let ext = sourceURL.pathExtension.isEmpty ? "wav" : sourceURL.pathExtension.lowercased()
            let filename = "import-\(UUID().uuidString.prefix(8)).\(ext)"
            let dest = clipsDir.appendingPathComponent(filename)
            try FileManager.default.copyItem(at: sourceURL, to: dest)

            let audioFile = try AVAudioFile(forReading: dest)
            let duration = Double(audioFile.length) / max(1.0, audioFile.processingFormat.sampleRate)
            guard duration >= 1.5 else {
                try? FileManager.default.removeItem(at: dest)
                lastError = "Audio clip is too short (\(String(format: "%.1fs", duration))). Use at least 3 seconds of speech."
                return
            }

            let baseName = sourceURL.deletingPathExtension().lastPathComponent
            let cleanName = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
            let profile = VoiceProfile(
                id: UUID(),
                name: cleanName.isEmpty ? baseName : cleanName,
                filename: filename,
                refText: refText.trimmingCharacters(in: .whitespacesAndNewlines),
                language: language,
                durationSeconds: duration,
                createdAt: Date()
            )
            profiles.insert(profile, at: 0)
            selectedProfileId = profile.id
            saveProfiles()
            lastStatus = String(format: "Imported '%@' (%.1fs)", profile.name, duration)
            appLog("voice-clone: imported profile '\(profile.name)' (\(String(format: "%.1fs", duration)))", source: "tts")
        } catch {
            lastError = "Import failed: \(error.localizedDescription)"
        }
    }

    func updateProfile(_ profile: VoiceProfile) {
        guard let idx = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[idx] = profile
        saveProfiles()
    }

    func deleteProfile(_ profile: VoiceProfile) {
        stopPlayback()
        try? FileManager.default.removeItem(at: clipURL(for: profile))
        profiles.removeAll { $0.id == profile.id }
        if selectedProfileId == profile.id {
            selectedProfileId = profiles.first?.id
        }
        saveProfiles()
    }

    func clipURL(for profile: VoiceProfile) -> URL {
        clipsDir.appendingPathComponent(profile.filename)
    }

    // MARK: - Voice Cloning Synthesis

    func synthesizeClonedSpeech(text: String, language: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastError = "Enter text to synthesize."
            return
        }
        guard let profile = selectedProfile else {
            lastError = "Record or import a reference voice clip first."
            return
        }

        stopPlayback()
        generationTask?.cancel()
        lastError = nil
        isGenerating = true

        let clipFile = clipURL(for: profile)
        let refTextTrimmed = profile.refText.trimmingCharacters(in: .whitespacesAndNewlines)
        let option = selectedModelOption

        generationTask = Task { [weak self] in
            guard let self else { return }
            if !self.isModelLoaded {
                await self.loadSelectedModel()
            }
            guard !Task.isCancelled, let model = self.loadedModel else {
                self.isGenerating = false
                return
            }

            let started = CFAbsoluteTimeGetCurrent()
            let modelName = self.useCustomRepo ? self.effectiveRepoId : option.title
            self.lastStatus = "Cloning '\(profile.name)' with \(modelName)…"

            do {
                let (_, refAudio) = try loadAudioArray(from: clipFile, sampleRate: model.sampleRate)
                let refTextArg: String? = refTextTrimmed.isEmpty ? nil : refTextTrimmed
                let langArg: String? = (option.supportsMultilingual || self.useCustomRepo) ? language : nil

                let outputArray = try await model.generate(
                    text: trimmed,
                    voice: nil,
                    refAudio: refAudio,
                    refText: refTextArg,
                    language: langArg
                )
                Memory.clearCache()
                guard !Task.isCancelled else {
                    self.isGenerating = false
                    return
                }

                let samples = outputArray.asArray(Float.self)
                let sampleRate = UInt32(model.sampleRate)
                let durationSec = Double(samples.count) / Double(max(1, model.sampleRate))
                let wallSec = max(0.001, CFAbsoluteTimeGetCurrent() - started)
                let rtf = durationSec / wallSec
                var peak: Float = 0
                for s in samples where s.isFinite {
                    let a = abs(s)
                    if a > peak { peak = a }
                }

                guard samples.count > 0, peak >= 1e-4 else {
                    self.isGenerating = false
                    self.lastError = "Model returned silent audio (peak=\(String(format: "%.5f", peak))). Try a clearer 5–10s reference clip."
                    return
                }

                let wavData = PhononTTSEngine.encodePCM16WAV(samples: samples, sampleRate: sampleRate)
                let outURL = self.outputsDir.appendingPathComponent("cloned-\(Int(Date().timeIntervalSince1970)).wav")
                try wavData.write(to: outURL, options: .atomic)

                self.lastOutputURL = outURL
                self.isGenerating = false
                self.lastStatus = String(
                    format: "Cloned %.2fs in %.2fs (%.1fx RT) · peak %.2f",
                    durationSec, wallSec, rtf, peak
                )
                appLog("voice-clone: \(self.lastStatus)", source: "tts")
                try self.playAudioFile(at: outURL)
            } catch is CancellationError {
                self.isGenerating = false
                self.lastStatus = "Cancelled."
            } catch {
                self.isGenerating = false
                self.lastError = error.localizedDescription
                appLog("voice-clone: synthesis failed — \(error.localizedDescription)", source: "tts")
            }
        }
    }

    // MARK: - Playback

    func playAudioFile(at url: URL) throws {
        stopPlayback()
        restorePlaybackSession()
        let p = try AVAudioPlayer(contentsOf: url)
        p.delegate = self
        p.volume = 1.0
        p.prepareToPlay()
        guard p.play() else {
            throw NSError(domain: "VoiceClone", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "AVAudioPlayer failed to start playback."
            ])
        }
        player = p
        isPlaying = true
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        isPlaying = false
    }

    func cancelGeneration() {
        generationTask?.cancel()
        generationTask = nil
        isGenerating = false
    }

    private func restorePlaybackSession() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
        #endif
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            if self.player?.isPlaying != true {
                self.player = nil
                self.isPlaying = false
            }
        }
    }

    // MARK: - Persistence

    private func loadProfiles() {
        guard let data = try? Data(contentsOf: profilesURL),
              let decoded = try? JSONDecoder().decode([VoiceProfile].self, from: data) else {
            return
        }
        profiles = decoded.filter { FileManager.default.fileExists(atPath: clipURL(for: $0).path) }
        if selectedProfileId == nil {
            selectedProfileId = profiles.first?.id
        }
    }

    private func saveProfiles() {
        if let data = try? JSONEncoder().encode(profiles) {
            try? data.write(to: profilesURL, options: .atomic)
        }
    }
}
