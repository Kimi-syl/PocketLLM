#if POCKETMOE_STANDALONE
import Foundation
import UIKit

/// Owns one synchronous Rust session. The queue serializes all access except
/// cancellation and pressure notices, both safe during active generation.
final class PocketMoEEngine {
    private let handle: OpaquePointer
    private let queue = DispatchQueue(label: "ai.pocketllm.pocketmoe", qos: .userInitiated)
    let capacity: Int
    let cacheMiB: Int
    private var memoryObserver: NSObjectProtocol?
    private let probeLock = NSLock()
    private var requestedProbe: UUID?
    private var executingProbe = false
    let draftName: String?
    let isPacked: Bool

    static var requested: Bool {
        UserDefaults.standard.bool(forKey: "settings.standalonePocketMoE")
    }

    private static func error() -> NSError {
        NSError(domain: "PocketMoE", code: 1, userInfo: [
            NSLocalizedDescriptionKey: pmoe_error().map { String(cString: $0) } ?? "PocketMoE failed"
        ])
    }

    static func packExperts(_ source: URL, replaceOriginal: Bool = false) -> String {
        let destination = source.deletingPathExtension().appendingPathExtension("pmoe")
        do {
            let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let volume = try source.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            if let free = volume.volumeAvailableCapacityForImportantUsage, free < Int64(size) + 536_870_912 {
                return "Free at least \(ByteCountFormatter.string(fromByteCount: Int64(size) + 536_870_912, countStyle: .file)) before packing."
            }
        } catch { return error.localizedDescription }
        guard pmoe_pack(source.path, destination.path) == PMOE_OK else {
            return Self.error().localizedDescription
        }
        if replaceOriginal {
            guard pmoe_compare(source.path, destination.path) == PMOE_OK else {
                return "Packed, but comparison failed; kept original GGUF. \(Self.error().localizedDescription)"
            }
            do {
                try FileManager.default.removeItem(at: source)
                return "Verified .pmoe and removed duplicate shard 1 GGUF. Reload to use packed experts."
            } catch {
                return "Verified .pmoe, but could not remove original GGUF: \(error.localizedDescription)"
            }
        }
        return "Verified. Reload shard 1 to use packed experts."
    }

    static func compactPLE(_ second: URL, bits: UInt32 = 1, removeSource: Bool = true) -> Result<URL, Error> {
        let ext = bits == 1 ? "ple1" : (bits == 3 ? "ple3" : "ple")
        let destination = second.deletingPathExtension().appendingPathExtension(ext)
        let needed: Int64 = bits == 1 ? 3_200_000_000 : (bits == 3 ? 9_400_000_000 : 6_800_000_000)
        do {
            let volume = try second.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            if let free = volume.volumeAvailableCapacityForImportantUsage, free < needed {
                let req = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
                return .failure(NSError(domain: "PocketMoE", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "Free at least \(req) of temporary space to compact shard 2 into .\(ext)."
                ]))
            }
        } catch {
            return .failure(error)
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.removeItem(at: destination)
        }
        guard pmoe_compact_ple(second.path, destination.path, bits) == PMOE_OK else {
            return .failure(Self.error())
        }
        guard FileManager.default.fileExists(atPath: destination.path) else {
            return .failure(NSError(domain: "PocketMoE", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Compact .\(ext) file missing after conversion."
            ]))
        }
        if removeSource {
            try? FileManager.default.removeItem(at: second)
        }
        return .success(destination)
    }

    init(url: URL, draft: URL?, context: Int, cacheMiB: Int, draftMax: Int) throws {
        let filename = url.lastPathComponent
        let isDirectPmoe = filename.hasSuffix("-00001-of-00002.pmoe")
        guard filename.hasSuffix("-00001-of-00002.gguf") || isDirectPmoe else {
            throw NSError(domain: "PocketMoE", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Select Qwen4 shard 1 (.gguf or packed .pmoe)."])
        }
        guard let second = ModelStore.qwen4Continuation(for: url) else {
            throw NSError(domain: "PocketMoE", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Missing or incomplete Qwen4 shard 2. Place the GGUF or compact PLE (.ple1/.ple/.ple3) file beside shard 1."])
        }
        let packed = url.deletingPathExtension().appendingPathExtension("pmoe")
        let file = isDirectPmoe ? url : (FileManager.default.fileExists(atPath: packed.path) ? packed : url)
        self.isPacked = file.pathExtension.lowercased() == "pmoe"
        appLog("Qwen4 shard1=\(file.lastPathComponent) continuation=\(second.lastPathComponent)", source: "PocketMoE")
        let stateKey = url.deletingPathExtension().lastPathComponent + ".gguf"
        let state = try FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("PocketMoE", isDirectory: true)
            .appendingPathComponent(stateKey, isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var directory = state
        try directory.setResourceValues(excluded)
        self.capacity = min(max(context, 1024), 98304)
        // The Rust budget is sampled after loading the dense and draft
        // weights, and again as KV pages grow. A minimal ring is required
        // even when the llama.cpp cache preference is Off.
        self.cacheMiB = cacheMiB < 0 ? 2816 : max(64, cacheMiB)
        self.draftName = draft?.lastPathComponent
        let firstPath = strdup(file.path)
        let secondPath = strdup(second.path)
        let draftPath = draft.flatMap { strdup($0.path) }
        let statePath = strdup(state.path)
        defer { free(firstPath); free(secondPath); free(draftPath); free(statePath) }
        var config = PmoeConfig()
        config.abi = PMOE_ABI
        config.capacity = UInt32(self.capacity)
        config.cache_mib = UInt32(self.cacheMiB)
        config.io_workers = 4
        config.flags = PMOE_METAL | PMOE_PROMPT_LOOKUP
        if cacheMiB != 0 { config.flags |= PMOE_PREFETCH }
        if cacheMiB < 0 { config.flags |= PMOE_AUTO_CACHE }
        config.draft_max = UInt32(min(6, max(0, draftMax)))
        config.first = UnsafePointer(firstPath)
        config.ple = UnsafePointer(secondPath)
        config.draft = UnsafePointer(draftPath)
        config.checkpoint_dir = UnsafePointer(statePath)
        guard let pointer = pmoe_open(&config) else { throw Self.error() }
        handle = pointer
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { [weak self] _ in
            // Avoid queuing behind the entire decode. The FFI only attempts
            // the session lock and falls back to an atomic notice if busy.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                pmoe_memory_pressure(self.handle)
                appLog("Requested expert cache trim after memory warning", source: "PocketMoE")
            }
        }
        if FileManager.default.fileExists(atPath: state.appendingPathComponent("pmoe-state-v1/current.pstate").path),
           pmoe_restore(pointer) != PMOE_OK {
            appLog("Starting a fresh session. \(Self.error().localizedDescription)", source: "PocketMoE")
        }
    }

    deinit {
        if let memoryObserver { NotificationCenter.default.removeObserver(memoryObserver) }
        pmoe_close(handle)
    }

    /// Read between turns only. The handle owns the live expert allocations.
    func cacheReport() -> PmoeCache? {
        var report = PmoeCache()
        guard pmoe_cache_status(handle, &report) == PMOE_OK else { return nil }
        return report
    }
    func stop() {
        probeLock.withLock {
            requestedProbe = nil
            pmoe_stop(handle)
        }
    }

    /// Cancelling a waiting trial must not interrupt an unrelated chat.
    func cancelProbe() {
        probeLock.withLock {
            requestedProbe = nil
            if executingProbe { pmoe_stop(handle) }
        }
    }

    func compareDecode(copy: Bool, onTrial: @escaping (PocketMoESample) -> Void,
                       finished: @escaping (String?) -> Void) {
        let ticket = UUID()
        let admitted = probeLock.withLock { () -> Bool in
            guard requestedProbe == nil, !executingProbe else { return false }
            requestedProbe = ticket
            return true
        }
        guard admitted else {
            finished("Another test is running.")
            return
        }
        queue.async {
            let modes: [(mode: UInt32, adaptive: Bool, history: Bool)] = self.draftName == nil
                ? [(PMOE_PROBE_DIRECT, false, false), (PMOE_PROBE_HISTORY, false, true),
                   (PMOE_PROBE_HISTORY, false, true), (PMOE_PROBE_DIRECT, false, false)]
                : [(PMOE_PROBE_DIRECT, false, false), (PMOE_PROBE_ADAPTIVE, true, false),
                   (PMOE_PROBE_ADAPTIVE, true, false), (PMOE_PROBE_DIRECT, false, false)]
            var issue: String?
            for (i, trial) in modes.enumerated() {
                let allowed = self.probeLock.withLock { () -> Bool in
                    guard self.requestedProbe == ticket else { return false }
                    self.executingProbe = true
                    return true
                }
                guard allowed else { issue = "Stopped."; break }
                var report = PmoeProbe()
                let thermal = ProcessInfo.processInfo.thermalState.rawValue
                let code = pmoe_probe(self.handle, trial.mode,
                                      copy ? PMOE_PROBE_COPY : PMOE_PROBE_AGENT, &report)
                let cancelled = self.probeLock.withLock {
                    self.executingProbe = false
                    return self.requestedProbe != ticket
                }
                if cancelled || report.stopped != 0 { issue = "Stopped."; break }
                guard code == PMOE_OK else { issue = Self.error().localizedDescription; break }
                guard report.generated > 0, report.decode_us > 0 else {
                    issue = "The model ended the test before generating tokens."
                    break
                }
                let sample = PocketMoESample(trial: i + 1, copy: copy,
                                              adaptive: trial.adaptive, history: trial.history,
                                              startThermal: thermal, report: report,
                                              cache: self.cacheReport())
                appLog(sample.logLine, source: "PocketMoE")
                DispatchQueue.main.async { onTrial(sample) }
            }
            self.probeLock.withLock {
                if self.requestedProbe == ticket { self.requestedProbe = nil }
            }
            let message = issue
            DispatchQueue.main.async { finished(message) }
        }
    }

    func clear() {
        stop()
        queue.sync {
            if pmoe_reset(handle) != PMOE_OK || pmoe_checkpoint(handle) != PMOE_OK {
                appLog(Self.error().localizedDescription, source: "PocketMoE")
            }
        }
    }
    func drain() { stop(); queue.sync {} }
    /// Saves state once the current turn finishes (or immediately if idle),
    /// without aborting an active prompt prefill or generation.
    func checkpointIfIdle() {
        queue.async {
            if pmoe_checkpoint(self.handle) != PMOE_OK {
                appLog(Self.error().localizedDescription, source: "PocketMoE")
            }
        }
    }

    func checkpointOnExpiration() {
        stop()
        queue.async {
            if pmoe_checkpoint(self.handle) != PMOE_OK {
                appLog(Self.error().localizedDescription, source: "PocketMoE")
            }
        }
    }

    static func template(_ pairs: [[String]]) -> String {
        var prompt = ""
        for pair in pairs where pair.count == 2 {
            let role = ["user", "system", "assistant"].contains(pair[0]) ? pair[0] : "user"
            let text = pair[1].replacingOccurrences(of: "<|", with: "<\u{2060}|")
            prompt += "<|im_start|>\(role)\n\(text)<|im_end|>\n"
        }
        return prompt + "<|im_start|>assistant\n"
    }

    private final class Sink {
        var bytes = Data()
        var text = ""
        let emit: (String) -> Void
        init(_ emit: @escaping (String) -> Void) { self.emit = emit }
        func flush(final: Bool = false) {
            guard !bytes.isEmpty else { return }
            guard let piece = String(data: bytes, encoding: .utf8) else {
                if final || bytes.count > 8 {
                    let piece = String(decoding: bytes, as: UTF8.self)
                    text += piece; emit(piece); bytes.removeAll(keepingCapacity: true)
                }
                return
            }
            text += piece
            emit(piece)
            bytes.removeAll(keepingCapacity: true)
        }
    }

    private func evaluate(_ prompt: String, maxTokens: Int, compact: Bool,
                          emit: @escaping (String) -> Void) -> LocalEngine.AgentTurnResult {
        var stats = PmoeStats()
        let sink = Sink(emit)
        let opaque = Unmanaged.passUnretained(sink).toOpaque()
        let flags = PMOE_PARSE_CONTROL | (compact ? PMOE_ALLOW_COMPACT : 0)
        let status = Array(prompt.utf8).withUnsafeBufferPointer { input in
            pmoe_run(handle, input.baseAddress, input.count, UInt32(clamping: maxTokens),
                     flags, { ctx, _, data, count in
                guard let ctx, let data else { return 0 }
                let target = Unmanaged<Sink>.fromOpaque(ctx).takeUnretainedValue()
                target.bytes.append(data, count: count)
                target.flush()
                return 1
            }, opaque, &stats)
        }
        let failure = status < 0 ? Self.error().localizedDescription : nil
        sink.flush(final: true)
        if let failure { appLog(failure, source: "PocketMoE") }
        let cache = cacheReport()
        if status == PMOE_OK {
            var profile = PmoeProfile()
            if pmoe_profile(handle, &profile) == PMOE_OK {
                appLog("prompt=\(stats.prompt) cached=\(stats.cached) prefill_us=\(stats.prefill_us) first_token_us=\(stats.first_token_us) prefill_commands=\(profile.prefill_commands) prefill_gpu_us=\(profile.prefill_gpu_us)", source: "PocketMoE")
                appLog("decode_commands=\(profile.decode_commands) gpu_us=\(profile.decode_gpu_us) dispatch_us=\(profile.decode_dispatch_us) attention_us=\(profile.decode_attention_us) expert_us=\(profile.decode_expert_us) expert_ready_us=\(profile.decode_ready_us) gpu_failures=\(profile.failures)", source: "PocketMoE")
                if profile.failures > 0, let diagnostic = pmoe_gpu_diagnostic() {
                    appLog("Recovered on CPU. Last Metal failure \(String(cString: diagnostic))", source: "PocketMoE")
                }
            }
            var demandLoads: UInt64 = 0
            var speculativeLoads: UInt64 = 0
            var predictionHits: UInt64 = 0
            for layer in UInt32(0)..<40 {
                var row = PmoeLayer()
                if pmoe_layer(handle, layer, &row) == PMOE_OK {
                    demandLoads += row.requests - min(row.requests, row.hits)
                    speculativeLoads += row.prefetched
                    predictionHits += row.prefetch_hits
                    appLog("layer=\(layer) total_us=\(row.total_us) io_us=\(row.read_us) metal_us=\(row.metal_us) hits=\(row.hits)/\(row.requests) prefetch_hits=\(row.prefetch_hits)/\(row.prefetched) free_bytes=\(row.free_bytes)", source: "PocketMoE")
                }
            }
            // Lookahead is issued by the preceding layer. Compare totals across layers.
            if let cache {
                appLog("expert_resident_mib=\(cache.resident_bytes >> 20) budget_mib=\(cache.budget_bytes >> 20) ceiling_mib=\(cache.max_bytes >> 20) trims=\(cache.trims)", source: "PocketMoE")
            }
            appLog("configured_mib=\(cacheMiB) demand_loads=\(demandLoads) speculative_loads=\(speculativeLoads) prediction_hits=\(predictionHits)", source: "PocketMoE")
            let rate = stats.decode_us > 0 ? Double(stats.generated) * 1_000_000 / Double(stats.decode_us) : 0
            appLog("epoch=\(stats.epoch) prompt=\(stats.prompt) cached=\(stats.cached) evaluated=\(stats.prompt - min(stats.prompt, stats.cached)) tokens=\(stats.generated) accepted=\(stats.accepted)/\(stats.proposed) decode_us=\(stats.decode_us) decode_tok_s=\(String(format: "%.2f", rate))", source: "PocketMoE")
        }
        let snapshot = stats
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            LocalEngine.shared.publishPocketStats(snapshot, cache: cache, from: self)
        }
        return LocalEngine.AgentTurnResult(ok: status == PMOE_OK, text: sink.text,
            promptTokens: Int(stats.prompt), cachedTokens: Int(stats.cached),
            generatedTokens: Int(stats.generated), stopped: stats.stopped != 0,
            overflow: status == PMOE_OVERFLOW, error: failure)
    }

    func agent(_ prompt: String, maxTokens: Int, emit: @escaping (String) -> Void) -> LocalEngine.AgentTurnResult {
        cancelProbe()
        return queue.sync { evaluate(prompt, maxTokens: maxTokens, compact: false, emit: emit) }
    }

    func chat(_ prompt: String, maxTokens: Int, emit: @escaping (String) -> Void, done: @escaping () -> Void) {
        cancelProbe()
        queue.async {
            let result = self.evaluate(prompt, maxTokens: maxTokens, compact: true, emit: emit)
            if let error = result.error { emit(error) }
            done()
        }
    }
}
#endif
