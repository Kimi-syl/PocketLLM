import Foundation

/// Scans PocketLLM's on-device storage footprint and provides safe cache cleanup
/// without touching installed models, saved voice profiles, or generated media.
@MainActor
final class StorageInspector: ObservableObject {

    static let shared = StorageInspector()

    enum CacheBucket: String, CaseIterable, Identifiable {
        case mlxAudioCache = "MLX Audio & Voice-Clone Cache"
        case hfHubCache = "Hugging Face Hub Cache"
        case incompleteDownloads = "Incomplete Model Download Temps"
        case shaderAndTempCache = "Shader, URL & Temp Caches"
        case coreMLCompiledCache = "Compiled Core ML (.mlmodelc) Cache"

        var id: String { rawValue }

        var subtitle: String {
            switch self {
            case .mlxAudioCache:
                return "Downloaded MLX TTS / Audio Studio / Voice Clone weights in Caches"
            case .hfHubCache:
                return "Hugging Face Hub metadata & cached blobs"
            case .incompleteDownloads:
                return "Leftover .joining / .part* files from interrupted downloads"
            case .shaderAndTempCache:
                return "Mesa shader cache, URLCache, tmp files, and resized photo copies"
            case .coreMLCompiledCache:
                return "Compiled Phonon .mlmodelc files (recompiled automatically on next load)"
            }
        }
    }

    struct CategoryEntry: Identifiable, Hashable {
        let id: String
        let title: String
        let subtitle: String
        let bytes: Int64
        let itemCount: Int
    }

    struct CacheEntry: Identifiable, Hashable {
        let bucket: CacheBucket
        let bytes: Int64
        let itemCount: Int
        var id: String { bucket.id }
    }

    struct LargeItem: Identifiable, Hashable {
        let url: URL
        let name: String
        let bytes: Int64
        var id: String { url.path }
    }

    struct Snapshot {
        let deviceTotalBytes: Int64
        let deviceAvailableBytes: Int64
        let dataCategories: [CategoryEntry]
        let cacheEntries: [CacheEntry]
        let largestModels: [LargeItem]

        var totalDataBytes: Int64 { dataCategories.reduce(0) { $0 + $1.bytes } }
        var totalCleanableCacheBytes: Int64 { cacheEntries.reduce(0) { $0 + $1.bytes } }
        var totalAppBytes: Int64 { totalDataBytes + totalCleanableCacheBytes }
    }

    @Published private(set) var isScanning = false
    @Published private(set) var isCleaning = false
    @Published private(set) var snapshot: Snapshot?
    @Published var lastActionMessage: String = ""

    private init() {}

    func refresh() async {
        guard !isScanning else { return }
        isScanning = true
        let snap = await Task.detached(priority: .utility) {
            Self.scanDisk()
        }.value
        snapshot = snap
        isScanning = false
    }

    /// Cleans one specific cache bucket and refreshes storage metrics.
    func clean(bucket: CacheBucket) async {
        guard !isCleaning else { return }
        isCleaning = true
        defer { isCleaning = false }

        if bucket == .incompleteDownloads {
            let hasInFlight = ModelStore.shared.downloads.contains { $0.failure == nil }
            if hasInFlight {
                lastActionMessage = "Skipped incomplete temps while a model download is active."
                return
            }
        }
        if bucket == .mlxAudioCache {
            MLXDailyTTSEngine.shared.unload()
            AudioStudioEngine.shared.unloadModel()
            VoiceCloneEngine.shared.unloadModel()
        }
        if bucket == .coreMLCompiledCache {
            PhononTTSEngine.shared.stop()
        }

        let freed = await Task.detached(priority: .utility) {
            Self.cleanBucketOffMain(bucket)
        }.value

        if bucket == .shaderAndTempCache {
            URLCache.shared.removeAllCachedResponses()
        }

        lastActionMessage = freed > 0
            ? "Cleaned \(bucket.rawValue) — freed \(Self.formatBytes(freed))."
            : "\(bucket.rawValue) is already empty."
        appLog("storage: \(lastActionMessage)", source: "app")
        await refresh()
    }

    /// Cleans all safe caches in one tap (excluding active downloads, installed models,
    /// saved voice profiles, generated audio, and workspace files).
    func cleanAllSafeCaches() async {
        guard !isCleaning else { return }
        isCleaning = true
        defer { isCleaning = false }

        let hasInFlightDownload = ModelStore.shared.downloads.contains { $0.failure == nil }
        MLXDailyTTSEngine.shared.unload()
        AudioStudioEngine.shared.unloadModel()
        VoiceCloneEngine.shared.unloadModel()
        PhononTTSEngine.shared.stop()

        let buckets: [CacheBucket] = CacheBucket.allCases.filter { bucket in
            if bucket == .incompleteDownloads && hasInFlightDownload { return false }
            return true
        }

        let freed = await Task.detached(priority: .utility) {
            var total: Int64 = 0
            for bucket in buckets {
                total += Self.cleanBucketOffMain(bucket)
            }
            return total
        }.value

        URLCache.shared.removeAllCachedResponses()

        lastActionMessage = freed > 0
            ? "Cleaned caches — freed \(Self.formatBytes(freed))."
            : "Caches are already clean."
        appLog("storage: \(lastActionMessage)", source: "app")
        await refresh()
    }

    nonisolated static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    // MARK: - Off-Main Disk Scanning & Cleanup

    private nonisolated static func scanDisk() -> Snapshot {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]

        var deviceTotal: Int64 = 0
        var deviceAvail: Int64 = 0
        if let vals = try? docs.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ]) {
            deviceTotal = Int64(vals.volumeTotalCapacity ?? 0)
            if let important = vals.volumeAvailableCapacityForImportantUsage, important > 0 {
                deviceAvail = important
            } else {
                deviceAvail = Int64(vals.volumeAvailableCapacity ?? 0)
            }
        }

        // 1. Scan cleanable caches first so we don't double-count temp files inside Documents/Models.
        let mlxAudioDir = caches.appendingPathComponent("huggingface/mlx-audio", isDirectory: true)
        let mlxAudioStats = dirSize(mlxAudioDir)

        let hfHubDir = caches.appendingPathComponent("huggingface/hub", isDirectory: true)
        let hfModelsDir = caches.appendingPathComponent("models", isDirectory: true)
        let hfHubStats = addStats(dirSize(hfHubDir), dirSize(hfModelsDir))

        let modelsDir = docs.appendingPathComponent("Models", isDirectory: true)
        let incompleteTempFiles = findIncompleteDownloadFiles(in: modelsDir)
        let incompleteStats = filesSize(incompleteTempFiles)

        let mesaDir = caches.appendingPathComponent("mesa_shader_cache", isDirectory: true)
        let photosDir = docs.appendingPathComponent("Photos", isDirectory: true)
        let visionTempFiles = findVisionTempPhotos(in: photosDir)
        let visionTempStats = filesSize(visionTempFiles)
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let urlCacheBytes = Int64(URLCache.shared.currentDiskUsage)
        let shaderTempRaw = addStats(addStats(dirSize(mesaDir), visionTempStats), dirSize(tmpDir))
        let shaderTempStats = (bytes: shaderTempRaw.bytes + urlCacheBytes, count: shaderTempRaw.count)

        let phononDir = appSupport.appendingPathComponent("PhononTTS", isDirectory: true)
        let mlmodelcDirs = findCompiledCoreMLDirs(in: phononDir)
        let coreMLStats = dirsSize(mlmodelcDirs)

        let cacheEntries: [CacheEntry] = [
            CacheEntry(bucket: .mlxAudioCache, bytes: mlxAudioStats.bytes, itemCount: mlxAudioStats.count),
            CacheEntry(bucket: .hfHubCache, bytes: hfHubStats.bytes, itemCount: hfHubStats.count),
            CacheEntry(bucket: .incompleteDownloads, bytes: incompleteStats.bytes, itemCount: incompleteStats.count),
            CacheEntry(bucket: .shaderAndTempCache, bytes: shaderTempStats.bytes, itemCount: shaderTempStats.count),
            CacheEntry(bucket: .coreMLCompiledCache, bytes: coreMLStats.bytes, itemCount: coreMLStats.count),
        ]

        // 2. Scan persistent app data categories.
        let modelsAll = dirSize(modelsDir)
        let modelsCleanBytes = max(0, modelsAll.bytes - incompleteStats.bytes)
        let genAudioStats = dirSize(docs.appendingPathComponent("GeneratedAudio", isDirectory: true))
        let voiceClonesStats = dirSize(appSupport.appendingPathComponent("VoiceClones", isDirectory: true))
        let linuxStats = addStats(
            dirSize(docs.appendingPathComponent("LinuxImages", isDirectory: true)),
            dirSize(docs.appendingPathComponent("LinuxOverlays", isDirectory: true))
        )
        let agentStats = addStats(
            dirSize(docs.appendingPathComponent("AgentWorkspace", isDirectory: true)),
            dirSize(docs.appendingPathComponent("KimiHarnessData", isDirectory: true))
        )
        let phononAll = dirSize(phononDir)
        let phononBaseBytes = max(0, phononAll.bytes - coreMLStats.bytes)
        let galleryRaw = addStats(
            dirSize(docs.appendingPathComponent("Gallery", isDirectory: true)),
            dirSize(docs.appendingPathComponent("Images", isDirectory: true))
        )
        let photosAll = dirSize(photosDir)
        let userPhotosBytes = max(0, photosAll.bytes - visionTempStats.bytes)
        let userPhotosCount = max(0, photosAll.count - visionTempStats.count)
        let galleryStats = (bytes: galleryRaw.bytes + userPhotosBytes, count: galleryRaw.count + userPhotosCount)

        let dataCategories: [CategoryEntry] = [
            CategoryEntry(id: "models", title: "LLM & Image Models", subtitle: "Documents/Models (GGUF, .pmoe, .ple1, MLX)", bytes: modelsCleanBytes, itemCount: modelsAll.count),
            CategoryEntry(id: "audio", title: "Generated Audio & Voice Clones", subtitle: "Documents/GeneratedAudio + VoiceClones", bytes: genAudioStats.bytes + voiceClonesStats.bytes, itemCount: genAudioStats.count + voiceClonesStats.count),
            CategoryEntry(id: "linux", title: "Linux Images & Overlays", subtitle: "Documents/LinuxImages + LinuxOverlays", bytes: linuxStats.bytes, itemCount: linuxStats.count),
            CategoryEntry(id: "phonon", title: "Phonon TTS Bundles", subtitle: "Application Support/PhononTTS (excluding compiled cache)", bytes: phononBaseBytes, itemCount: phononAll.count),
            CategoryEntry(id: "agent", title: "Agent Workspace & History DB", subtitle: "Documents/AgentWorkspace + KimiHarnessData", bytes: agentStats.bytes, itemCount: agentStats.count),
            CategoryEntry(id: "gallery", title: "Generated Images & Chat Photos", subtitle: "Documents/Gallery + Documents/Photos", bytes: galleryStats.bytes, itemCount: galleryStats.count),
        ].filter { $0.bytes > 0 || $0.id == "models" }

        // 3. List largest model files/subfolders inside Documents/Models for quick inspection.
        let largestModels = topModelItems(in: modelsDir, limit: 10)

        return Snapshot(
            deviceTotalBytes: deviceTotal,
            deviceAvailableBytes: deviceAvail,
            dataCategories: dataCategories,
            cacheEntries: cacheEntries,
            largestModels: largestModels
        )
    }

    private nonisolated static func cleanBucketOffMain(_ bucket: CacheBucket) -> Int64 {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]

        switch bucket {
        case .mlxAudioCache:
            let dir = caches.appendingPathComponent("huggingface/mlx-audio", isDirectory: true)
            let bytes = dirSize(dir).bytes
            try? fm.removeItem(at: dir)
            return bytes

        case .hfHubCache:
            let hub = caches.appendingPathComponent("huggingface/hub", isDirectory: true)
            let models = caches.appendingPathComponent("models", isDirectory: true)
            let bytes = dirSize(hub).bytes + dirSize(models).bytes
            try? fm.removeItem(at: hub)
            try? fm.removeItem(at: models)
            return bytes

        case .incompleteDownloads:
            let modelsDir = docs.appendingPathComponent("Models", isDirectory: true)
            let files = findIncompleteDownloadFiles(in: modelsDir)
            var freed: Int64 = 0
            for url in files {
                let sz = fileSize(url)
                if (try? fm.removeItem(at: url)) != nil {
                    freed += sz
                }
            }
            return freed

        case .shaderAndTempCache:
            var freed: Int64 = 0
            let mesaDir = caches.appendingPathComponent("mesa_shader_cache", isDirectory: true)
            let mesaSize = dirSize(mesaDir).bytes
            if (try? fm.removeItem(at: mesaDir)) != nil {
                freed += mesaSize
            }
            // Only remove temporary `vision-*` resized copies, preserving user-attached chat photos.
            let photosDir = docs.appendingPathComponent("Photos", isDirectory: true)
            for tempPhoto in findVisionTempPhotos(in: photosDir) {
                let sz = fileSize(tempPhoto)
                if (try? fm.removeItem(at: tempPhoto)) != nil {
                    freed += sz
                }
            }
            let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            if let items = try? fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) {
                for item in items {
                    let sz = dirOrFileSize(item)
                    if (try? fm.removeItem(at: item)) != nil {
                        freed += sz
                    }
                }
            }
            freed += Int64(URLCache.shared.currentDiskUsage)
            return freed

        case .coreMLCompiledCache:
            let phononDir = appSupport.appendingPathComponent("PhononTTS", isDirectory: true)
            let dirs = findCompiledCoreMLDirs(in: phononDir)
            var freed: Int64 = 0
            for dir in dirs {
                let sz = dirSize(dir).bytes
                if (try? fm.removeItem(at: dir)) != nil {
                    freed += sz
                }
            }
            return freed
        }
    }

    private nonisolated static func findVisionTempPhotos(in root: URL) -> [URL] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return []
        }
        return items.filter { $0.lastPathComponent.lowercased().hasPrefix("vision-") }
    }

    private nonisolated static func findIncompleteDownloadFiles(in root: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var out: [URL] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent.lowercased()
            if name.hasSuffix(".joining")
                || name.hasSuffix(".joining.state")
                || name.range(of: #"\.part\d+$"#, options: .regularExpression) != nil
            {
                out.append(url)
            }
        }
        return out
    }

    private nonisolated static func findCompiledCoreMLDirs(in root: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var out: [URL] = []
        for case let url as URL in enumerator {
            if url.pathExtension.lowercased() == "mlmodelc" {
                out.append(url)
                enumerator.skipDescendants()
            }
        }
        return out
    }

    private nonisolated static func topModelItems(in root: URL, limit: Int) -> [LargeItem] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var items: [LargeItem] = []
        for case let url as URL in enumerator {
            let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey])
            guard vals?.isRegularFile == true else { continue }
            let sz = Int64(vals?.totalFileAllocatedSize ?? vals?.fileSize ?? 0)
            guard sz >= 10 * 1024 * 1024 else { continue }
            items.append(LargeItem(url: url, name: url.lastPathComponent, bytes: sz))
        }
        return Array(items.sorted { $0.bytes > $1.bytes }.prefix(limit))
    }

    private nonisolated static func addStats(_ a: (bytes: Int64, count: Int), _ b: (bytes: Int64, count: Int)) -> (bytes: Int64, count: Int) {
        (a.bytes + b.bytes, a.count + b.count)
    }

    private nonisolated static func fileSize(_ url: URL) -> Int64 {
        let vals = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
        return Int64(vals?.totalFileAllocatedSize ?? vals?.fileSize ?? 0)
    }

    private nonisolated static func filesSize(_ urls: [URL]) -> (bytes: Int64, count: Int) {
        var total: Int64 = 0
        for u in urls { total += fileSize(u) }
        return (total, urls.count)
    }

    private nonisolated static func dirsSize(_ dirs: [URL]) -> (bytes: Int64, count: Int) {
        var total: Int64 = 0
        for d in dirs { total += dirSize(d).bytes }
        return (total, dirs.count)
    }

    private nonisolated static func dirOrFileSize(_ url: URL) -> Int64 {
        let vals = try? url.resourceValues(forKeys: [.isDirectoryKey])
        if vals?.isDirectory == true {
            return dirSize(url).bytes
        }
        return fileSize(url)
    }

    private nonisolated static func dirSize(_ url: URL) -> (bytes: Int64, count: Int) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return (0, 0) }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        ) else { return (0, 0) }
        var total: Int64 = 0
        var count = 0
        for case let fileURL as URL in enumerator {
            let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey])
            guard vals?.isRegularFile == true else { continue }
            total += Int64(vals?.totalFileAllocatedSize ?? vals?.fileSize ?? 0)
            count += 1
        }
        return (total, count)
    }
}
