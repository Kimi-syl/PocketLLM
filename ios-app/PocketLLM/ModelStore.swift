import Foundation

/// The on-device model library: what is installed, what is downloading, and what
/// the Hugging Face Hub has to offer.
///
/// Models live in `Documents/Models`, which survives app updates and is reachable
/// through the Files app. The llama.cpp bridge mmaps whatever path it is handed,
/// and files the app wrote itself need no security scope, so a downloaded model
/// loads exactly like an imported one.
///
/// Not `@MainActor`: the downloader's delegate fires on a background queue, and
/// every `@Published` mutation here is dispatched to the main thread instead.
final class ModelStore: ObservableObject {

    static let shared = ModelStore()

    enum Kind: String, Hashable, CaseIterable {
        case gguf
        case mlx
        /// Text-to-image repositories. Not a file format: the browser still shows
        /// the repository as a tree, but only weight files are offered, and the
        /// bundle matcher decides which slot each one takes.
        case image

        /// Hub library tags narrowing a search by format. Several are sent
        /// together and the Hub ANDs them: MLX repositories are converted from
        /// transformers checkpoints and carry both tags, so asking for `mlx`
        /// alone misses the ones that were not tagged that way.
        var searchFilters: [String] {
            switch self {
            case .gguf: return ["gguf"]
            case .mlx: return ["mlx", "transformers"]
            case .image: return []
            }
        }

        /// Pipeline tags to search, one request each.
        ///
        /// The Hub ANDs repeated filters and a repository carries exactly one
        /// pipeline tag, so text and vision models cannot be asked for in a
        /// single request — their union needs separate calls. Both are included
        /// because llama.cpp and MLX load text and vision models alike; the
        /// vision-only switch drops the text tag rather than switching category.
        var pipelineTags: [String] {
            switch self {
            case .gguf, .mlx: return ["text-generation", "image-text-to-text"]
            case .image: return ["text-to-image"]
            }
        }

        var label: String {
            switch self {
            case .gguf: return "GGUF (llama.cpp)"
            case .mlx: return "MLX (Apple)"
            case .image: return "Image"
            }
        }

        /// What the browser should offer from a repository. Image repos are
        /// filtered to weights: configs and READMEs are not slots the engine reads.
        func accepts(path: String) -> Bool {
            let lower = path.lowercased()
            switch self {
            case .gguf:
                return lower.hasSuffix(".gguf")
            case .mlx:
                return ModelStore.mlxExtensions.contains { lower.hasSuffix($0) }
            case .image:
                // .pth/.pt are here for ESRGAN upscalers, which only ship in
                // those formats; the diffusion weights themselves are GGUF or
                // safetensors.
                return [".gguf", ".safetensors", ".sft", ".pth", ".pt"].contains {
                    lower.hasSuffix($0)
                }
            }
        }
    }

    struct InstalledModel: Identifiable, Hashable {
        let url: URL
        let kind: Kind
        let size: Int64

        var id: String { url.path }
        var name: String { url.lastPathComponent }
    }

    struct ActiveDownload: Identifiable, Hashable {
        /// `repoId::path`, so a row in the browser can find its own progress.
        let id: String
        let label: String
        var progress: Double = 0
        var failure: String?
    }

    @Published private(set) var installed: [InstalledModel] = []
    /// Repositories whose downloaded files matched a loadable slot set.
    @Published private(set) var bundles: [ModelBundle] = []
    /// Image repositories that are recognisably image models but lack a
    /// conditioner or a VAE. Listed with what to fetch instead of vanishing
    /// until every file happens to arrive.
    @Published private(set) var incomplete: [ModelBundle] = []
    /// Which bundle was last applied to the image engine, so the row can say so.
    @Published private(set) var appliedBundleId: String?
    @Published private(set) var downloads: [ActiveDownload] = []
    @Published private(set) var results: [HuggingFaceClient.SearchResult] = []
    /// Narrows results to vision models; the plain search covers both tags.
    @Published var visionOnly = false
    @Published private(set) var isSearching = false
    @Published var notice: String?
    /// Live status banner while on-device `.ple1` shard-2 compaction runs.
    @Published var compactingQwen4Status: String? {
        didSet { syncDownloadLiveActivity() }
    }

    private struct PendingCompactDownload {
        let quant: Qwen4Quant
        let includeDFlash: Bool
        let useLightDraft: Bool
        let shard2DownloadId: String
    }
    private var pendingCompactQwen4: PendingCompactDownload?

    let root: URL
    /// Built per access so a token saved in Settings applies to the next
    /// request without relaunching the app.
    var client: HuggingFaceClient {
        HuggingFaceClient(token: AppSettings.shared.hfToken)
    }

    /// What an MLX model directory needs to load: weights plus the config and
    /// tokenizer files that go with them.
    static let mlxExtensions = [
        ".safetensors", ".json", ".model", ".txt", ".jinja",
    ]

    /// Selectable official Unsloth Qwen4-35B-A3B quant tiers for 8 GB iPad Air M2.
    enum Qwen4Quant: String, CaseIterable, Identifiable {
        case iq1M = "UD-IQ1_M"
        case iq1S = "UD-IQ1_S"

        var id: String { rawValue }
        var shard1: String { "\(rawValue)/Qwen4-35B-A3B-\(rawValue)-00001-of-00002.gguf" }
        var shard1Pmoe: String { "\(rawValue)/Qwen4-35B-A3B-\(rawValue)-00001-of-00002.pmoe" }
        var shard2: String { "\(rawValue)/Qwen4-35B-A3B-\(rawValue)-00002-of-00002.gguf" }
        var compactPLE1TotalGB: String { self == .iq1M ? "13.71" : "12.63" }
        var fullTotalGB: String { self == .iq1M ? "22.35" : "21.27" }
        var shard1GB: String { self == .iq1M ? "10.83" : "9.75" }
        var shortLabel: String {
            self == .iq1M ? "UD-IQ1_M (13.7 GB)" : "UD-IQ1_S (12.6 GB)"
        }
    }

    /// Curated 1-click optimised Qwen4-35B-A3B bundle tuned for 8 GB iPad Air M2
    /// (UD-IQ1_M / UD-IQ1_S + optional 1-bit .ple1 compaction + DFlash2 drafter).
    enum Qwen4Optimised {
        static let repoId = "unsloth/Qwen4-35B-A3B-GGUF"
        static let shard1 = Qwen4Quant.iq1M.shard1
        static let shard1Pmoe = Qwen4Quant.iq1M.shard1Pmoe
        static let shard2 = Qwen4Quant.iq1M.shard2
        static let shard2Ple1 = "UD-IQ1_M/Qwen4-35B-A3B-UD-IQ1_M-00002-of-00002.ple1"
        static let dflashQ8 = "MTP/dflash-Qwen4-35B-A3B-Q8_0.gguf"
        static let dflashQ4 = "MTP/dflash-Qwen4-35B-A3B-Q4_K_M.gguf"

        /// Pre-packed `.pmoe` (10.83 GB) + 1-bit `.ple1` (2.88 GB) hosted on the
        /// public `Kimi-syl/PocketMoE` GitHub Release in <2 GB streamed parts.
        static let releaseBase = "https://github.com/Kimi-syl/PocketMoE/releases/download/qwen4-ud-iq1m-v1"
        static let pmoePartCount = 6
        static let pmoePartSizes: [Int64] = [
            1_850_000_000, 1_850_000_000, 1_850_000_000,
            1_850_000_000, 1_850_000_000, 1_576_485_760,
        ]
        static let pmoeMaxPartBytes: Int64 = 1_850_000_000
        static let pmoeBytes: Int64 = 10_826_485_760
        static let ple1PartCount = 2
        static let ple1PartSizes: [Int64] = [
            1_500_000_000, 1_380_064_576,
        ]
        static let ple1MaxPartBytes: Int64 = 1_500_000_000
        static let ple1Bytes: Int64 = 2_880_064_576
        static let dflashQ4ApproxBytes: Int64 = 452_000_000
        static let dflashQ8ApproxBytes: Int64 = 950_000_000
    }

    /// Always prefer original weights when both formats are installed.
    static func qwen4Continuation(for first: URL) -> URL? {
        let name = first.lastPathComponent
        guard name.hasSuffix("-00001-of-00002.gguf") || name.hasSuffix("-00001-of-00002.pmoe") else {
            return nil
        }
        let stem = first.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "-00001-of-", with: "-00002-of-")
        let dir = first.deletingLastPathComponent()
        let original = dir.appendingPathComponent(stem).appendingPathExtension("gguf")
        if FileManager.default.fileExists(atPath: original.path) { return original }
        #if POCKETMOE_STANDALONE
        for (ext, size) in [
            ("ple3", 8_960_200_768),
            ("ple", 6_400_143_424),
            ("ple1", 2_880_064_576),
        ] {
            let file = dir.appendingPathComponent(stem).appendingPathExtension(ext)
            if let attrs = try? file.resourceValues(forKeys: [.fileSizeKey]), attrs.fileSize == size {
                return file
            }
        }
        #endif
        return nil
    }

    /// URL of the installed optimised Qwen4 shard 1 (.gguf or packed .pmoe) if both parts are present on disk.
    var optimisedQwen4URL: URL? {
        let folder = root.appendingPathComponent(Self.repoFolderName(Qwen4Optimised.repoId), isDirectory: true)
        let fm = FileManager.default
        for quant in Qwen4Quant.allCases {
            for rel in [quant.shard1, quant.shard1Pmoe] {
                let s1 = folder.appendingPathComponent(rel)
                if fm.fileExists(atPath: s1.path), Self.qwen4Continuation(for: s1) != nil {
                    return s1
                }
            }
        }
        return nil
    }

    var isOptimisedQwen4DFlashInstalled: Bool {
        let folder = root.appendingPathComponent(Self.repoFolderName(Qwen4Optimised.repoId), isDirectory: true)
        let fm = FileManager.default
        return fm.fileExists(atPath: folder.appendingPathComponent(Qwen4Optimised.dflashQ8).path)
            || fm.fileExists(atPath: folder.appendingPathComponent(Qwen4Optimised.dflashQ4).path)
    }

    var optimisedQwen4Downloads: [ActiveDownload] {
        let prefix = "\(Qwen4Optimised.repoId)::"
        return downloads.filter { $0.id.hasPrefix(prefix) }
    }

    /// One-click download for iPad-optimised Unsloth Qwen4-35B-A3B (`UD-IQ1_M` or
    /// `UD-IQ1_S`). When `compactPLE1` is true, runs a 2-stage storage-saving
    /// pipeline: downloads Shard 2 first, stream-compacts & BLAKE3-verifies it
    /// into 2.88 GB `.ple1`, deletes the 11.52 GB Shard 2 GGUF, and then downloads
    /// Shard 1 + optional DFlash2 (peak ~14.4 GB instead of 22.35 GB).
    func downloadOptimisedQwen4(
        quant: Qwen4Quant = .iq1M,
        compactPLE1: Bool = true,
        includeDFlash: Bool = true,
        useLightDraft: Bool = false
    ) {
        let folder = root.appendingPathComponent(Self.repoFolderName(Qwen4Optimised.repoId), isDirectory: true)
        let fm = FileManager.default
        let s1Path = folder.appendingPathComponent(quant.shard1)
        let s1PmoePath = folder.appendingPathComponent(quant.shard1Pmoe)
        let s2Path = folder.appendingPathComponent(quant.shard2)
        let hasShard1 = fm.fileExists(atPath: s1PmoePath.path) || fm.fileExists(atPath: s1Path.path)
        let s1Ref = fm.fileExists(atPath: s1PmoePath.path) ? s1PmoePath : s1Path
        let continuation = Self.qwen4Continuation(for: s1Ref)
        let hasCompactPLE = continuation.map { $0.pathExtension != "gguf" } ?? false

        AppSettings.shared.applyQwen4iPadSafePreset()

        #if POCKETMOE_STANDALONE
        if compactPLE1 && quant == .iq1M {
            guard optimisedQwen4Downloads.filter({ $0.failure == nil }).isEmpty else {
                notice = "Qwen4 download is already in progress."
                return
            }
            // Stream pre-packed `.ple1` (2.88 GB) -> `.pmoe` (10.83 GB) -> optional
            // DFlash STRICTLY SEQUENTIALLY, one part at a time, deleting each part
            // immediately after appending so peak disk stays bounded to
            // `remainingFinalBytes + oneSinglePart` (never `final + all parts`).
            let ple1Dest = folder.appendingPathComponent(Qwen4Optimised.shard2Ple1)
            FileDownloader.cleanupOrphanParts(for: ple1Dest)
            FileDownloader.cleanupOrphanParts(for: s1PmoePath)

            enum DirectStep {
                case multiPart(
                    id: String,
                    label: String,
                    requests: [URLRequest],
                    destination: URL,
                    partSizes: [Int64],
                    expectedBytes: Int64
                )
                case singleHF(relPath: String)
            }

            var steps: [DirectStep] = []
            var remainingFinalBytes: Int64 = 0
            var maxSinglePartBytes: Int64 = 0

            if !hasCompactPLE && !fm.fileExists(atPath: s2Path.path) {
                let parts = (1...Qwen4Optimised.ple1PartCount).compactMap { i in
                    URL(string: "\(Qwen4Optimised.releaseBase)/Qwen4-35B-A3B-UD-IQ1_M-00002-of-00002.ple1.part\(String(format: "%02d", i))")
                }.map { URLRequest(url: $0) }
                let (_, staged) = FileDownloader.resumableStagedProgress(
                    for: ple1Dest,
                    expectedPartSizes: Qwen4Optimised.ple1PartSizes
                )
                remainingFinalBytes += max(0, Qwen4Optimised.ple1Bytes - staged)
                maxSinglePartBytes = max(maxSinglePartBytes, Qwen4Optimised.ple1MaxPartBytes)
                steps.append(.multiPart(
                    id: Self.downloadId(repoId: Qwen4Optimised.repoId, path: Qwen4Optimised.shard2Ple1),
                    label: "Qwen4 UD-IQ1_M Shard 2 (.ple1 · 2.88 GB)",
                    requests: parts,
                    destination: ple1Dest,
                    partSizes: Qwen4Optimised.ple1PartSizes,
                    expectedBytes: Qwen4Optimised.ple1Bytes
                ))
            } else if !hasCompactPLE && fm.fileExists(atPath: s2Path.path) {
                compactQwen4Shard2(s2Path, thenDownload: nil)
            }

            if !hasShard1 {
                let parts = (1...Qwen4Optimised.pmoePartCount).compactMap { i in
                    URL(string: "\(Qwen4Optimised.releaseBase)/Qwen4-35B-A3B-UD-IQ1_M-00001-of-00002.pmoe.part\(String(format: "%02d", i))")
                }.map { URLRequest(url: $0) }
                let (_, staged) = FileDownloader.resumableStagedProgress(
                    for: s1PmoePath,
                    expectedPartSizes: Qwen4Optimised.pmoePartSizes
                )
                remainingFinalBytes += max(0, Qwen4Optimised.pmoeBytes - staged)
                maxSinglePartBytes = max(maxSinglePartBytes, Qwen4Optimised.pmoeMaxPartBytes)
                steps.append(.multiPart(
                    id: Self.downloadId(repoId: Qwen4Optimised.repoId, path: Qwen4Optimised.shard1Pmoe),
                    label: "Qwen4 UD-IQ1_M Shard 1 (.pmoe · 10.83 GB)",
                    requests: parts,
                    destination: s1PmoePath,
                    partSizes: Qwen4Optimised.pmoePartSizes,
                    expectedBytes: Qwen4Optimised.pmoeBytes
                ))
            }

            if includeDFlash {
                let dflashRel = useLightDraft ? Qwen4Optimised.dflashQ4 : Qwen4Optimised.dflashQ8
                let dflashPath = folder.appendingPathComponent(dflashRel).path
                if !fm.fileExists(atPath: dflashPath) {
                    remainingFinalBytes += useLightDraft
                        ? Qwen4Optimised.dflashQ4ApproxBytes
                        : Qwen4Optimised.dflashQ8ApproxBytes
                    steps.append(.singleHF(relPath: dflashRel))
                }
            }

            if steps.isEmpty && compactingQwen4Status == nil {
                notice = "Optimised Qwen4-35B-A3B (.pmoe + .ple1) is already installed."
                refresh()
                return
            }

            // Preflight free space against final remaining size + ONE temp part (not all parts).
            let requiredBytes = remainingFinalBytes + maxSinglePartBytes
            if requiredBytes > 0, let available = FileDownloader.availableDiskBytes(at: root), available < requiredBytes {
                let finalGB = Double(remainingFinalBytes) / 1_000_000_000.0
                let partGB = Double(maxSinglePartBytes) / 1_000_000_000.0
                let totalGB = Double(requiredBytes) / 1_000_000_000.0
                let availGB = Double(available) / 1_000_000_000.0
                notice = String(
                    format: "Not enough free space for Qwen4: needs %.2f GB (%.2f GB final + %.2f GB temp part), only %.2f GB free.",
                    totalGB, finalGB, partGB, availGB
                )
                appLog("qwen4 preflight failed: \(notice ?? "")", source: "models")
                return
            }

            func runStep(_ idx: Int) {
                guard idx < steps.count else {
                    self.notice = "Qwen4-35B-A3B (.pmoe + .ple1) ready · M2 96k preset applied"
                    self.refresh()
                    return
                }
                switch steps[idx] {
                case .multiPart(let id, let label, let requests, let destination, let partSizes, let expectedBytes):
                    self.beginMultiPart(
                        id: id,
                        label: label,
                        requests: requests,
                        destination: destination,
                        expectedPartSizes: partSizes,
                        expectedBytes: expectedBytes,
                        onFinished: { succeeded in
                            if succeeded {
                                runStep(idx + 1)
                            }
                        }
                    )
                case .singleHF(let relPath):
                    guard let safePath = Self.safeRelativePath(relPath),
                          let url = HuggingFaceClient.downloadURL(repoId: Qwen4Optimised.repoId, path: safePath)
                    else {
                        runStep(idx + 1)
                        return
                    }
                    let folderName = Self.repoFolderName(Qwen4Optimised.repoId)
                    self.kindByRepo[Qwen4Optimised.repoId] = .gguf
                    self.pendingByRepo[Qwen4Optimised.repoId, default: 0] += 1
                    self.begin(
                        id: Self.downloadId(repoId: Qwen4Optimised.repoId, path: safePath),
                        label: "\(folderName)/\(safePath)",
                        request: self.client.request(for: url),
                        destination: folder.appendingPathComponent(safePath),
                        repoId: Qwen4Optimised.repoId,
                        onFinished: { succeeded in
                            if succeeded {
                                runStep(idx + 1)
                            }
                        }
                    )
                }
            }

            notice = String(
                format: "Streaming %d file(s) sequentially (%.2f GB final + %.2f GB max temp part) · M2 96k preset applied",
                steps.count,
                Double(remainingFinalBytes) / 1_000_000_000.0,
                Double(maxSinglePartBytes) / 1_000_000_000.0
            )
            runStep(0)
            return
        }
        if compactPLE1 && !hasCompactPLE {
            if fm.fileExists(atPath: s2Path.path) {
                // Shard 2 is already on disk: compact it first, then download shard 1 / DFlash.
                compactQwen4Shard2(
                    s2Path,
                    thenDownload: PendingCompactDownload(
                        quant: quant,
                        includeDFlash: includeDFlash,
                        useLightDraft: useLightDraft,
                        shard2DownloadId: Self.downloadId(repoId: Qwen4Optimised.repoId, path: quant.shard2)
                    )
                )
                return
            }
            // Stage 1: fetch ONLY shard 2 so peak disk stays ~14.4 GB instead of 22.35 GB,
            // then auto-compact 11.52 GB -> 2.88 GB .ple1 before downloading shard 1 / DFlash.
            let s2Id = Self.downloadId(repoId: Qwen4Optimised.repoId, path: quant.shard2)
            pendingCompactQwen4 = PendingCompactDownload(
                quant: quant,
                includeDFlash: includeDFlash,
                useLightDraft: useLightDraft,
                shard2DownloadId: s2Id
            )
            download(repoId: Qwen4Optimised.repoId, paths: [quant.shard2], kind: .gguf)
            notice = hasShard1
                ? "Downloading Shard 2 (will auto-compact 11.52 GB → 2.88 GB .ple1)"
                : "Stage 1/2: downloading Shard 2 (will auto-compact 11.52 GB → 2.88 GB .ple1 before downloading Shard 1)"
            return
        }
        #endif

        var desired: [String] = []
        if !hasShard1 {
            desired.append(quant.shard1)
        }
        if continuation == nil || (!compactPLE1 && continuation?.pathExtension == "gguf") {
            if !hasCompactPLE {
                desired.append(quant.shard2)
            }
        }
        if includeDFlash {
            desired.append(useLightDraft ? Qwen4Optimised.dflashQ4 : Qwen4Optimised.dflashQ8)
        }
        let missing = desired.filter { rel in
            let path = folder.appendingPathComponent(rel).path
            guard fm.fileExists(atPath: path),
                  let attrs = try? fm.attributesOfItem(atPath: path),
                  let size = attrs[.size] as? Int64, size > 1024
            else { return true }
            return false
        }
        if missing.isEmpty {
            notice = "Optimised Qwen4-35B-A3B (\(quant.rawValue)) is already installed."
            refresh()
            return
        }
        download(repoId: Qwen4Optimised.repoId, paths: missing, kind: .gguf)
        notice = "Queued \(missing.count) file(s) for Qwen4-35B-A3B (\(quant.rawValue)) · M2 96k preset applied"
    }

    #if POCKETMOE_STANDALONE
    /// Compacts an already-installed 11.52 GB Shard 2 GGUF into verified 2.88 GB `.ple1`
    /// and removes the original Shard 2 GGUF to free 8.64 GB on the iPad.
    func compactInstalledQwen4PLE(for first: URL) {
        guard let continuation = Self.qwen4Continuation(for: first),
              continuation.pathExtension.lowercased() == "gguf" else {
            notice = "Shard 2 is already compacted or missing."
            return
        }
        compactQwen4Shard2(continuation, thenDownload: nil)
    }

    private func compactQwen4Shard2(_ shard2URL: URL, thenDownload next: PendingCompactDownload?) {
        guard compactingQwen4Status == nil else { return }
        compactingQwen4Status = "Compacting Shard 2 (11.52 GB → 2.88 GB .ple1)… keep app open"
        appLog("Starting on-device 1-bit .ple1 compaction for \(shard2URL.lastPathComponent)", source: "PocketMoE")
        DispatchQueue.global(qos: .utility).async {
            let result = PocketMoEEngine.compactPLE(shard2URL, bits: 1, removeSource: true)
            DispatchQueue.main.async {
                self.compactingQwen4Status = nil
                switch result {
                case .success(let ple1URL):
                    appLog("Verified \(ple1URL.lastPathComponent) (2.88 GB) and removed 11.52 GB shard 2", source: "PocketMoE")
                    self.refresh()
                    if let next {
                        self.notice = "Stage 1/2 done (.ple1 verified, 8.64 GB saved). Starting Stage 2/2: Shard 1…"
                        self.downloadOptimisedQwen4(
                            quant: next.quant,
                            compactPLE1: true,
                            includeDFlash: next.includeDFlash,
                            useLightDraft: next.useLightDraft
                        )
                    } else {
                        self.notice = "Compacted Shard 2 → 2.88 GB .ple1 (freed 8.64 GB)."
                    }
                case .failure(let err):
                    appLog("Compact .ple1 failed: \(err.localizedDescription)", source: "PocketMoE")
                    self.notice = "Compact .ple1 failed: \(err.localizedDescription)"
                    self.refresh()
                }
            }
        }
    }
    #endif

    private static let appliedBundleKey = "models.appliedBundle"
    private static let imageReposKey = "models.imageRepos"

    /// How many files of a repository are still in flight. Used to fire the
    /// bundle scan exactly once, after the last one lands.
    private var pendingByRepo: [String: Int] = [:]
    private var kindByRepo: [String: Kind] = [:]
    /// Folder names downloaded under the Image category. A folder holding one
    /// weight file is otherwise indistinguishable from a text model, and only
    /// these are allowed to become a bundle on the strength of that file alone.
    private var imageRepos: Set<String> = []

    private init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        root = documents.appendingPathComponent("Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        appliedBundleId = UserDefaults.standard.string(forKey: Self.appliedBundleKey)
        imageRepos = Set(UserDefaults.standard.stringArray(forKey: Self.imageReposKey) ?? [])
        refresh()
    }

    // MARK: - Importing from the device

    /// Copies a picked item into the library and reports what happened.
    ///
    /// A copy rather than a reference: the security-scoped grant a file importer
    /// hands over does not survive a relaunch, and the overlay reads models
    /// across launches, so anything that only works while the picker grant is
    /// alive is not worth offering.
    ///
    /// Returns nil on success, or the reason it refused. Main thread only.
    func importModel(from url: URL) async -> String? {
        let fileManager = FileManager.default
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return "that item no longer exists"
        }

        // Something already inside the library needs no copy, and copying a
        // folder into itself would recurse until the disk ran out.
        if url.path.hasPrefix(root.path + "/") {
            refresh()
            return nil
        }

        if isDirectory.boolValue {
            return await importFolder(url)
        }
        let ext = url.pathExtension.lowercased()
        if ["pmoe", "ple", "ple1", "ple3"].contains(ext) {
            let repoFolder = root.appendingPathComponent(Self.repoFolderName(Qwen4Optimised.repoId), isDirectory: true)
            let destFolder: URL
            if let matched = Qwen4Quant.allCases.first(where: { url.lastPathComponent.contains($0.rawValue) }) {
                let target = repoFolder.appendingPathComponent(matched.rawValue, isDirectory: true)
                try? fileManager.createDirectory(at: target, withIntermediateDirectories: true)
                destFolder = target
            } else {
                destFolder = root
            }
            let destination = destFolder.appendingPathComponent(url.lastPathComponent)
            if fileManager.fileExists(atPath: destination.path) {
                return "\(url.lastPathComponent) already exists in \(destFolder.lastPathComponent)"
            }
            let failure = await performCopy(source: url, destination: destination, label: url.lastPathComponent)
            if failure == nil {
                notice = "imported \(url.lastPathComponent)"
                refresh()
            }
            return failure
        }
        guard ["gguf", "safetensors", "sft"].contains(ext) else {
            return "not a .gguf/.pmoe/.ple/.safetensors file or an MLX model folder"
        }
        // A diffusion weight is half of a model, so it is filed into a folder of
        // its own and remembered as an image repo; that is what lets the bundle
        // scan pair it with a text encoder and a VAE imported later.
        let isImage = ModelAudit.isDiffusionFile(url)
        if isImage {
            let stem = url.deletingPathExtension().lastPathComponent
            let destination = uniqueDirectory(named: stem)
            try? fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
            let failure = await performCopy(
                source: url, destination: destination.appendingPathComponent(url.lastPathComponent),
                label: url.lastPathComponent)
            if failure == nil {
                markImageRepo(destination)
                notice = imageImportReport(folder: destination)
                refresh()
            }
            return failure
        }
        guard ext == "gguf" else {
            return "\(url.lastPathComponent): 單一 safetensors 只在認得出是擴散模型時匯入"
        }
        return await importGGUFFile(url)
    }

    /// Classifies a picked directory instead of assuming MLX: a diffusion
    /// bundle (its files stay together so the slot matcher can pair them), an
    /// MLX model, or a folder of chat GGUFs the normal scan will pick up.
    private func importFolder(_ url: URL) async -> String? {
        let fileManager = FileManager.default
        let hasConfig = fileManager.fileExists(
            atPath: url.appendingPathComponent("config.json").path)
        if hasConfig && hasWeights(in: url) {
            return await importMLXFolder(url)
        }
        guard containsWeights(url) else {
            return "\(url.lastPathComponent) has no .gguf or .safetensors weights"
        }

        let destination = uniqueDirectory(named: url.lastPathComponent)
        let failure = await performCopy(source: url, destination: destination,
                                       label: url.lastPathComponent)
        guard failure == nil else { return failure }

        let bundle = ModelInspector.bundle(in: destination, evidence: true)
        if bundle.map(isImageBundle) == true || hasImageLayout(destination) {
            markImageRepo(destination)
            notice = imageImportReport(folder: destination)
        }
        refresh()
        return nil
    }

    /// A diffusers pipeline (`model_index.json`) or a folder that holds only the
    /// companions of one. Recognised from the layout, so a folder whose main
    /// weight has not arrived is still filed as an image repository rather than
    /// mistaken for a chat model.
    /// A diffusers pipeline directory: `model_index.json` plus sharded
    /// safetensors. The engine takes one file per slot, so pointing it here
    /// would fail inside init with a message about a missing tensor.
    static let diffusersProblem = "這是 diffusers 目錄（分片 safetensors），引擎只吃單檔 GGUF／safetensors；請下載 GGUF 版本"

    private func isDiffusersPipeline(_ folder: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: folder.appendingPathComponent("model_index.json").path)
    }

    private func hasImageLayout(_ folder: URL) -> Bool {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: folder.appendingPathComponent("model_index.json").path) {
            return true
        }
        guard let enumerator = fileManager.enumerator(
            at: folder, includingPropertiesForKeys: nil) else { return false }
        for case let url as URL in enumerator {
            let name = url.lastPathComponent.lowercased()
            let relative = url.path.replacingOccurrences(of: folder.path + "/", with: "").lowercased()
            if ModelAudit.isVAEName(name) || name.contains("t5xxl")
                || name.contains("clip_l") || name.contains("clip_g")
                || relative.contains("text_encoder") || relative.contains("text-encoder") {
                return true
            }
        }
        return false
    }

    /// A bundle belongs to the image engine when there are companion slots, or
    /// when its main file is a known diffusion architecture (or at least named
    /// like one).
    private func isImageBundle(_ bundle: ModelBundle) -> Bool {
        if bundle.hasConditioner || bundle.vae != nil { return true }
        if ModelAudit.isDiffusionFile(bundle.mainModel) { return true }
        if ModelAudit.isImageWeight(path: bundle.mainModel.lastPathComponent) { return true }
        return hasImageLayout(bundle.folder)
    }

    private func containsWeights(_ folder: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: nil) else { return false }
        for case let url as URL in enumerator {
            let ext = url.pathExtension.lowercased()
            if ext == "gguf" || ext == "safetensors" || ext == "sft" { return true }
        }
        return false
    }

    private func markImageRepo(_ folder: URL) {
        imageRepos.insert(folder.lastPathComponent)
        UserDefaults.standard.set(Array(imageRepos), forKey: Self.imageReposKey)
    }

    /// What to say after importing a folder the image engine may want: either
    /// the slots that were filled, or the parts still missing.
    private func imageImportReport(folder: URL) -> String {
        guard let bundle = ModelInspector.bundle(in: folder, evidence: true) else {
            return "imported \(folder.lastPathComponent): 只有 VAE／文字編碼器，主模型還沒到"
        }
        if isDiffusersPipeline(folder) { return Self.diffusersProblem }
        let missing = ModelAudit.missingParts(in: bundle)
        guard missing.isEmpty else {
            return "imported \(bundle.name)，但還缺 " + missing.map(\.label).joined(separator: "、")
        }
        configure(bundle, automatic: true)
        return "imported \(bundle.name) — \(bundle.companionSummary)"
    }

    private func importMLXFolder(_ url: URL) async -> String? {
        let fileManager = FileManager.default
        let config = url.appendingPathComponent("config.json")
        guard fileManager.fileExists(atPath: config.path) else {
            return "\(url.lastPathComponent) has no config.json, so it is not an MLX model"
        }
        guard hasWeights(in: url) else {
            return "\(url.lastPathComponent) contains no .safetensors weights"
        }

        let destination = uniqueDirectory(named: url.lastPathComponent)
        return await performCopy(source: url, destination: destination,
                                 label: url.lastPathComponent)
    }

    private func importGGUFFile(_ url: URL) async -> String? {
        let destination = uniqueDestination(named: url.lastPathComponent)
        return await performCopy(source: url, destination: destination,
                                 label: url.lastPathComponent)
    }

    /// Runs the copy off the main thread and reports the outcome. Multi-gigabyte
    /// weights take long enough that doing this on the main actor freezes the tab
    /// with no explanation, which reads as a crash.
    private func performCopy(source: URL, destination: URL, label: String) async -> String? {
        notice = "copying \(label)…"
        let failure = await Task.detached(priority: .userInitiated) { () -> String? in
            let fileManager = FileManager.default
            do {
                if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: destination)
                }
                try fileManager.copyItem(at: source, to: destination)
                return nil
            } catch {
                // Leave half a model behind and it shows up in the list as a
                // loadable entry that fails to load, so clean up on failure.
                try? fileManager.removeItem(at: destination)
                return error.localizedDescription
            }
        }.value

        if let failure {
            notice = "could not import \(label): \(failure)"
            return failure
        }
        notice = "imported \(label)"
        refresh()
        return nil
    }

    /// A name free of collisions inside the library, so importing a model that is
    /// already there keeps both copies rather than replacing one silently.
    private func uniqueDirectory(named name: String) -> URL {
        var candidate = root.appendingPathComponent(name, isDirectory: true)
        let fileManager = FileManager.default
        var index = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = root.appendingPathComponent("\(name) \(index)", isDirectory: true)
            index += 1
        }
        return candidate
    }

    // MARK: - Installed models

    /// Rescans the model directory. Main thread only.
    ///
    /// Downloads now live in `Models/<repo>/`, so GGUF files are found by
    /// walking the tree rather than by looking at the top level. A file inside a
    /// recognised image bundle is left out of `installed`: its weights are
    /// catalogued as a bundle, and offering a Qwen-Image quant as a chat model
    /// would only lead to a load failure.
    func refresh() {
        let fileManager = FileManager.default
        var found: [InstalledModel] = []
        var foundBundles: [ModelBundle] = []
        var foundIncomplete: [ModelBundle] = []

        let entries = (try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles])) ?? []

        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            guard values?.isDirectory == true else { continue }
            // An MLX model is a directory of weights plus a config.json.
            // Requiring at least one weight file too keeps a directory that
            // is still downloading out of the list — its config arrives
            // early, and loading a half-fetched model fails confusingly.
            let config = entry.appendingPathComponent("config.json")
            guard fileManager.fileExists(atPath: config.path),
                hasWeights(in: entry)
            else { continue }
            found.append(InstalledModel(url: entry, kind: .mlx, size: directorySize(entry)))
        }

        // A repository folder is a bundle candidate unless it is an MLX model
        // (config.json at its root) — that one is already an installed entry.
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            if fileManager.fileExists(
                atPath: entry.appendingPathComponent("config.json").path) { continue }
            let repoName = entry.lastPathComponent.replacingOccurrences(of: "--", with: "/")
            let listed = imageRepos.contains(entry.lastPathComponent)
            guard var bundle = ModelInspector.bundle(
                in: entry, repoId: repoName, evidence: listed) else { continue }
            if isDiffusersPipeline(bundle.folder) {
                bundle.problem = Self.diffusersProblem
            }
            // A lone GGUF is only an image bundle if it came from that
            // category; otherwise it is a text model that merely sits in its
            // own folder. Deciding this before reading tensors keeps a chat
            // model's header off the scan path.
            if bundle.isAllInOne && !listed { continue }
            if bundle.problem != nil {
                if listed { foundIncomplete.append(bundle) }
            } else if ModelAudit.missingParts(in: bundle).isEmpty {
                foundBundles.append(bundle)
            } else if listed {
                foundIncomplete.append(bundle)
            }
        }

        // Files inside a half-downloaded bundle stay out of the chat list too:
        // they are image weights, not models anyone can chat with.
        let bundleFolders = Set((foundBundles + foundIncomplete).map {
            $0.folder.standardizedFileURL.path
        })
        // Collect all GGUF and standalone packed PMOE files so split-shard models
        // show only shard 1 with the combined total size, and standalone `.pmoe`
        // archives work even when the original shard 1 `.gguf` has been removed.
        var ggufEntries: [(url: URL, size: Int64)] = []
        var ggufStems: Set<String> = []
        if let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles])
        {
            for case let url as URL in enumerator {
                let ext = url.pathExtension.lowercased()
                guard ext == "gguf" || ext == "pmoe" else { continue }
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values?.isRegularFile == true else { continue }
                let parent = url.deletingLastPathComponent().standardizedFileURL.path
                guard !bundleFolders.contains(parent) else { continue }
                let lower = url.lastPathComponent.lowercased()
                if lower.contains("mmproj") || lower.contains("projector")
                    || lower.contains("dflash") || lower.contains("dspark") { continue }
                if ext == "gguf" {
                    ggufStems.insert(url.deletingPathExtension().standardizedFileURL.path)
                }
                ggufEntries.append((url, Int64(values?.fileSize ?? 0)))
            }
        }
        // When both `foo.gguf` and `foo.pmoe` exist side by side, keep only the
        // `.gguf` row (PocketMoEEngine automatically prefers the sibling `.pmoe`).
        ggufEntries.removeAll { item in
            item.url.pathExtension.lowercased() == "pmoe"
                && ggufStems.contains(item.url.deletingPathExtension().standardizedFileURL.path)
        }
        var splitTotals: [String: Int64] = [:]
        for item in ggufEntries {
            if let shard = GGUFHeader.parseSplitShard(name: item.url.lastPathComponent) {
                let key = item.url.deletingLastPathComponent().path + "/" + shard.prefix + "|\(shard.total)"
                splitTotals[key, default: 0] += item.size
            }
        }
        for item in ggufEntries {
            if let shard = GGUFHeader.parseSplitShard(name: item.url.lastPathComponent) {
                guard shard.index == 1 else { continue }
                let key = item.url.deletingLastPathComponent().path + "/" + shard.prefix + "|\(shard.total)"
                var bytes = splitTotals[key] ?? item.size
                if let continuation = Self.qwen4Continuation(for: item.url), continuation.pathExtension != "gguf",
                   let attrs = try? continuation.resourceValues(forKeys: [.fileSizeKey]) {
                    bytes += Int64(attrs.fileSize ?? 0)
                }
                found.append(InstalledModel(url: item.url, kind: .gguf, size: bytes))
            } else {
                found.append(InstalledModel(url: item.url, kind: .gguf, size: item.size))
            }
        }

        found.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        installed = found
        bundles = foundBundles.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        incomplete = foundIncomplete.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// Records which bundle the image tab should use. The engine itself lives
    /// with `ImageGenView`, so the view mirrors this id into its slots when it
    /// changes — a publish from here would mean a second engine instance.
    func apply(_ bundle: ModelBundle) {
        configure(bundle, automatic: false)
    }

    /// Stops following a bundle without touching the slots the user has.
    func detachBundle() {
        appliedBundleId = nil
        UserDefaults.standard.removeObject(forKey: Self.appliedBundleKey)
    }

    private func configure(_ bundle: ModelBundle, automatic: Bool) {
        appliedBundleId = bundle.id
        UserDefaults.standard.set(bundle.id, forKey: Self.appliedBundleKey)
        notice = automatic ? "已自動配置 \(bundle.name)" : "已套用 \(bundle.name)"
        appLog(
            "bundle \(automatic ? "auto-configured" : "applied"): \(bundle.name) "
                + "(\(bundle.companionSummary))",
            source: "models")
    }

    func delete(_ bundle: ModelBundle) {
        do {
            try FileManager.default.removeItem(at: bundle.folder)
            if appliedBundleId == bundle.id {
                appliedBundleId = nil
                UserDefaults.standard.removeObject(forKey: Self.appliedBundleKey)
            }
            notice = "deleted \(bundle.name)"
        } catch {
            notice = "could not delete \(bundle.name): \(error.localizedDescription)"
        }
        refresh()
    }

    func delete(_ model: InstalledModel) {
        do {
            if model.kind == .gguf,
               let shard = GGUFHeader.parseSplitShard(name: model.name) {
                let dir = model.url.deletingLastPathComponent()
                let siblings = (try? FileManager.default.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: nil)) ?? []
                for sibling in siblings {
                    if let other = GGUFHeader.parseSplitShard(name: sibling.lastPathComponent),
                       other.prefix == shard.prefix && other.total == shard.total {
                        try FileManager.default.removeItem(at: sibling)
                    }
                }
                notice = "deleted \(shard.prefix) (\(shard.total) shards)"
            } else {
                try FileManager.default.removeItem(at: model.url)
                notice = "deleted \(model.name)"
            }
        } catch {
            notice = "could not delete \(model.name): \(error.localizedDescription)"
        }
        refresh()
    }

    // MARK: - Hub search

    func search(_ query: String, kind: Kind, sort: HuggingFaceClient.Sort) {
        isSearching = true
        notice = nil
        let client = self.client
        Task {
            do {
                // The vision toggle is a text-model narrowing; an image search
                // carries its own pipeline tag and must not inherit it.
                let tags: [String] =
                    (kind != .image && visionOnly) ? ["image-text-to-text"] : kind.pipelineTags
                let found = try await client.search(
                    query,
                    filters: kind.searchFilters,
                    sort: sort,
                    pipelineTags: tags)
                DispatchQueue.main.async {
                    self.results = found
                    self.isSearching = false
                    if found.isEmpty {
                        self.notice = "no \(kind.rawValue.uppercased()) repositories matched"
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.notice = error.localizedDescription
                    self.isSearching = false
                }
            }
        }
    }

    /// The repository's whole tree; the browser builds folders from the paths.
    func tree(repoId: String) async throws -> [HuggingFaceClient.FileEntry] {
        try await client.tree(repoId: repoId)
    }

    /// README text for the browser's completeness warning; nil is a normal
    /// answer (many repos have none).
    func readme(repoId: String) async -> String? {
        await client.readme(repoId: repoId)
    }

    // MARK: - Downloads

    /// Downloads the chosen files into `Models/<repo>/`, preserving the
    /// repository's own paths. When the last file of a repository lands, the
    /// folder is scanned and a matching bundle appears in the library.
    func download(repoId: String, paths: [String], kind: Kind) {
        let folderName = Self.repoFolderName(repoId)
        kindByRepo[repoId] = kind
        if kind == .image {
            imageRepos.insert(folderName)
            UserDefaults.standard.set(Array(imageRepos), forKey: Self.imageReposKey)
        }
        let folder = root.appendingPathComponent(folderName, isDirectory: true)
        var queued = 0
        for rawPath in paths {
            guard let path = Self.safeRelativePath(rawPath),
                let url = HuggingFaceClient.downloadURL(repoId: repoId, path: path)
            else { continue }
            pendingByRepo[repoId, default: 0] += 1
            begin(
                id: Self.downloadId(repoId: repoId, path: path),
                label: "\(folderName)/\(path)",
                request: client.request(for: url),
                destination: folder.appendingPathComponent(path),
                repoId: repoId)
            queued += 1
        }
        notice = queued == 0 ? "nothing to download" : "downloading \(queued) file(s)"
    }

    /// One directory per repository. Repo ids contain a slash, so it becomes
    /// the same `--` separator `downloadMLX` used before this tree existed.
    static func repoFolderName(_ repoId: String) -> String {
        repoId.replacingOccurrences(of: "/", with: "--")
    }

    /// Rejects absolute paths and `..` so an API response cannot write outside
    /// the repository's folder.
    static func safeRelativePath(_ path: String) -> String? {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard !components.isEmpty,
            !components.contains(where: { $0 == ".." || $0 == "." })
        else { return nil }
        return components.joined(separator: "/")
    }

    func downloadState(id: String) -> ActiveDownload? {
        downloads.first { $0.id == id }
    }

    static func downloadId(repoId: String, path: String) -> String {
        "\(repoId)::\(path)"
    }

    // MARK: - Internals

    private func beginMultiPart(
        id: String,
        label: String,
        requests: [URLRequest],
        destination: URL,
        expectedPartSizes: [Int64] = [],
        expectedBytes: Int64,
        onFinished: ((Bool) -> Void)? = nil
    ) {
        upsert(ActiveDownload(id: id, label: label))
        FileDownloader.shared.downloadParts(
            requests,
            to: destination,
            expectedPartSizes: expectedPartSizes,
            expectedBytes: expectedBytes,
            onProgress: { fraction in
                DispatchQueue.main.async { self.setProgress(id: id, fraction: fraction) }
            },
            onComplete: { result in
                DispatchQueue.main.async {
                    switch result {
                    case .success:
                        self.downloads.removeAll { $0.id == id }
                        self.notice = "downloaded \(label)"
                        self.syncDownloadLiveActivity()
                        self.refresh()
                        onFinished?(true)
                    case .failure(let error):
                        self.setFailure(id: id, message: error.localizedDescription)
                        onFinished?(false)
                    }
                }
            })
    }

    private func begin(
        id: String, label: String, request: URLRequest, destination: URL,
        repoId: String? = nil,
        onFinished: ((Bool) -> Void)? = nil
    ) {
        upsert(ActiveDownload(id: id, label: label))
        FileDownloader.shared.download(
            request,
            to: destination,
            onProgress: { fraction in
                DispatchQueue.main.async { self.setProgress(id: id, fraction: fraction) }
            },
            onComplete: { result in
                DispatchQueue.main.async {
                    switch result {
                    case .success:
                        self.downloads.removeAll { $0.id == id }
                        self.notice = "downloaded \(label)"
                        self.syncDownloadLiveActivity()
                        if let repoId { self.finishRepo(repoId: repoId) }
                        self.refresh()
                        #if POCKETMOE_STANDALONE
                        if let pending = self.pendingCompactQwen4, pending.shard2DownloadId == id {
                            self.pendingCompactQwen4 = nil
                            self.compactQwen4Shard2(destination, thenDownload: pending)
                        }
                        #endif
                        onFinished?(true)
                    case .failure(let error):
                        if self.pendingCompactQwen4?.shard2DownloadId == id {
                            self.pendingCompactQwen4 = nil
                        }
                        self.setFailure(id: id, message: error.localizedDescription)
                        // Still dec the count: a retry would otherwise push it
                        // past zero and the auto-configuration never fires.
                        if let repoId { self.finishRepo(repoId: repoId) }
                        onFinished?(false)
                    }
                }
            })
    }

    /// Two quantisations of the same model often share a filename across
    /// repositories, so an existing file is kept and the new one named beside it
    /// rather than silently overwriting a model the user already has.
    private func uniqueDestination(named name: String) -> URL {
        let candidate = root.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: candidate.path) else { return candidate }
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var index = 2
        while true {
            let alternative = root.appendingPathComponent("\(stem) \(index).\(ext)")
            if !FileManager.default.fileExists(atPath: alternative.path) { return alternative }
            index += 1
        }
    }

    /// Decrements the repository's in-flight count; at zero the scan has
    /// everything it needs, so the auto-configuration is decided once.
    private func finishRepo(repoId: String) {
        let remaining = max(0, (pendingByRepo[repoId] ?? 1) - 1)
        if remaining > 0 {
            pendingByRepo[repoId] = remaining
            return
        }
        pendingByRepo[repoId] = nil
        let kind = kindByRepo.removeValue(forKey: repoId)
        guard kind == .image else { return }
        let folderName = Self.repoFolderName(repoId)
        let folder = root.appendingPathComponent(folderName, isDirectory: true)
        guard let bundle = ModelInspector.bundle(
            in: folder, repoId: repoId, evidence: true) else {
            if isDiffusersPipeline(folder) {
                markImageRepo(folder)
                notice = "\(repoId): " + Self.diffusersProblem
            } else if hasImageLayout(folder) {
                markImageRepo(folder)
                notice = "\(repoId): 目前只有 VAE／文字編碼器，還缺主模型；補齊後會自動配置"
            } else {
                notice = "\(repoId): 下載完成，但找不到可用的主模型檔"
            }
            refresh()
            return
        }
        guard !isDiffusersPipeline(folder) else {
            markImageRepo(folder)
            notice = "\(repoId): " + Self.diffusersProblem
            refresh()
            return
        }
        // Do not point the engine at half a model: a bare diffusion
        // transformer loads far enough to fail inside the engine, and the
        // missing parts are a download the user can still make.
        let missing = ModelAudit.missingParts(in: bundle)
        guard missing.isEmpty else {
            notice = "\(repoId) 還缺少 " + missing.map(\.label).joined(separator: "、")
                + "；在該 repo 頁面補下載後會自動配置"
            refresh()
            return
        }
        // The repository the user just finished downloading is the one they
        // want to generate with, so the slots follow it without another tap.
        configure(bundle, automatic: true)
        refresh()
    }

    private func upsert(_ download: ActiveDownload) {
        if let index = downloads.firstIndex(where: { $0.id == download.id }) {
            downloads[index] = download
        } else {
            downloads.append(download)
        }
        syncDownloadLiveActivity()
    }

    private func setProgress(id: String, fraction: Double) {
        guard let index = downloads.firstIndex(where: { $0.id == id }) else { return }
        downloads[index].progress = fraction
        syncDownloadLiveActivity()
    }

    private func setFailure(id: String, message: String) {
        guard let index = downloads.firstIndex(where: { $0.id == id }) else { return }
        downloads[index].failure = message
        notice = message
        syncDownloadLiveActivity()
    }

    private func syncDownloadLiveActivity() {
        let items = downloads.map { ($0.label, $0.progress, $0.failure) }
        PocketLiveActivityManager.shared.updateModelDownloads(
            activeItems: items,
            compactingStatus: compactingQwen4Status
        )
    }

    private func hasWeights(in directory: URL) -> Bool {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        return entries.contains { $0.pathExtension.lowercased() == "safetensors" }
    }

    private func directorySize(_ url: URL) -> Int64 {
        var total: Int64 = 0
        guard
            let enumerator = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: [.fileSizeKey])
        else { return 0 }
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey])
            total += Int64(values?.fileSize ?? 0)
        }
        return total
    }
}
