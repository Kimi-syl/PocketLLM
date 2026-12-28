import Foundation
import MLX
import MLXAudioCore
import MLXAudioTTS

/// Lightweight MLX neural TTS runner backing daily-use models in `PhononTTSEngine`
/// (Kokoro 82M, Chatterbox Turbo 4-bit, MOSS-TTS-Nano 100M, Pocket-TTS, Soprano 80M, KittenTTS).
///
/// Kept in its own file so `MLXAudioCore`/`MLXAudioTTS` types never collide with
/// `MLXLMCommon` imports elsewhere in the app.
@MainActor
final class MLXDailyTTSEngine {

    static let shared = MLXDailyTTSEngine()

    private var model: (any SpeechGenerationModel)?
    private var loadedRepoId: String?

    var activeRepoId: String? { loadedRepoId }
    var isLoaded: Bool { model != nil }

    private init() {
        ComputeCoordinator.shared.registerTextEngine(.mlxTTS) { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.unload() }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { self?.unload() }
                }
            }
        }
    }

    func load(repoId: String, hfToken: String?) async throws -> Int {
        if let existing = model, loadedRepoId == repoId {
            return existing.sampleRate
        }
        unload()
        ComputeCoordinator.shared.freeImageEngine()
        let loaded = try await TTS.loadModel(modelRepo: repoId, hfToken: hfToken)
        Memory.cacheLimit = 256 * 1024 * 1024
        model = loaded
        loadedRepoId = repoId
        return loaded.sampleRate
    }

    func synthesize(text: String, voice: String?, language: String?) async throws -> (samples: [Float], sampleRate: Int) {
        guard let model else {
            throw NSError(domain: "MLXDailyTTS", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "MLX TTS model is not loaded."
            ])
        }
        let voiceArg: String? = {
            guard let v = voice?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty, v != "default" else {
                return nil
            }
            return v
        }()
        let langArg: String? = {
            guard let l = language?.trimmingCharacters(in: .whitespacesAndNewlines), !l.isEmpty, l != "none" else {
                return nil
            }
            return l
        }()
        let output = try await model.generate(
            text: text,
            voice: voiceArg,
            refAudio: nil,
            refText: nil,
            language: langArg
        )
        let samples = output.asArray(Float.self)
        Memory.clearCache()
        return (samples, model.sampleRate)
    }

    func unload() {
        if model != nil {
            model = nil
            loadedRepoId = nil
            Memory.clearCache()
            appLog("tts: unloaded daily MLX TTS model from RAM", source: "tts")
        }
    }

    /// Checks whether the `mlx-audio` cache directory already contains weights for `repoId`.
    static func isCached(repoId: String) -> Bool {
        guard let dir = cacheDirectory(for: repoId) else { return false }
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.appendingPathComponent("config.json").path) else { return false }
        let items = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        return items.contains { $0.hasSuffix(".safetensors") }
    }

    static func cacheDirectory(for repoId: String) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let slug = repoId.replacingOccurrences(of: "/", with: "_")
        return caches
            .appendingPathComponent("huggingface/mlx-audio", isDirectory: true)
            .appendingPathComponent(slug, isDirectory: true)
    }

    func deleteCachedModel(repoId: String) {
        if loadedRepoId == repoId {
            unload()
        }
        if let dir = Self.cacheDirectory(for: repoId) {
            try? FileManager.default.removeItem(at: dir)
            appLog("tts: deleted cached MLX model \(repoId)", source: "tts")
        }
    }
}
