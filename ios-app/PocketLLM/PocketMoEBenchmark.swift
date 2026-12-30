#if POCKETMOE_STANDALONE
import Foundation
import SwiftUI

/// Contains measurements and output IDs for the bundled public fixtures only.
/// Never include a user prompt, local file path, chat name or model filename.
struct PocketMoESample: Encodable, Identifiable {
    let id: Int
    let workload: String
    let mode: String
    let revision: String
    let promptTokens, prefillUs, firstTokenUs, decodeUs: UInt64
    let decodeCommands, gpuUs, dispatchUs, expertWaitUs, gpuFailures: UInt64
    let hits, requests, accepted, proposed, lookupAccepted, lookupProposed: UInt64
    let cacheBytes, cacheLimitBytes, trims: UInt64?
    let thermalStart, thermalEnd: Int
    let tokens: [UInt32]
    let tokensPerSecond: Double

    init(trial: Int, copy: Bool, adaptive: Bool, history: Bool, startThermal: Int,
         report: PmoeProbe, cache: PmoeCache?) {
        id = trial
        workload = copy ? "json" : "agent"
        mode = history ? "History" : (adaptive ? "Adaptive" : "Direct")
        revision = Bundle.main.object(forInfoDictionaryKey: "PocketMoERevision") as? String ?? "local"
        thermalStart = startThermal
        thermalEnd = ProcessInfo.processInfo.thermalState.rawValue
        promptTokens = report.prompt_tokens
        prefillUs = report.prefill_us
        firstTokenUs = report.first_token_us
        decodeUs = report.decode_us
        decodeCommands = report.profile.decode_commands
        gpuUs = report.profile.decode_gpu_us
        dispatchUs = report.profile.decode_dispatch_us
        expertWaitUs = report.profile.decode_ready_us
        gpuFailures = report.profile.failures
        hits = report.hits
        requests = report.requests
        accepted = report.accepted
        proposed = report.proposed
        lookupAccepted = report.lookup_accepted
        lookupProposed = report.lookup_proposed
        cacheBytes = cache?.resident_bytes
        cacheLimitBytes = cache?.budget_bytes
        trims = cache?.trims
        tokens = withUnsafeBytes(of: report.ids) { raw in
            Array(raw.bindMemory(to: UInt32.self).prefix(Int(report.generated)))
        }
        tokensPerSecond = Double(report.generated) * 1_000_000 / Double(report.decode_us)
    }

    var logLine: String {
        "probe=\(workload) trial=\(id) mode=\(mode) prompt=\(promptTokens) n=\(tokens.count) " +
        "decode_tok_s=\(String(format: "%.3f", tokensPerSecond)) gpu_us=\(gpuUs) " +
        "expert_wait_us=\(expertWaitUs) commands=\(decodeCommands) gpu_failures=\(gpuFailures) " +
        "accepted=\(accepted)/\(proposed) lookup=\(lookupAccepted)/\(lookupProposed) " +
        "thermal=\(thermalStart)/\(thermalEnd) revision=\(revision.prefix(8))"
    }
}

struct PocketMoEBenchmarkCard: View {
    // Keeping the previous engine alive during a reload could pin gigabytes.
    let engineID: ObjectIdentifier
    let agentBusy: Bool
    private var engine: PocketMoEEngine? {
        guard let current = LocalEngine.shared.standalone, ObjectIdentifier(current) == engineID else { return nil }
        return current
    }
    @Environment(\.scenePhase) private var scenePhase
    @State private var copy = false
    @State private var running = false
    @State private var stopping = false
    @State private var samples: [PocketMoESample] = []
    @State private var issue: String?

    private let trials = 4
    private var report: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(samples) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
    private func stop() {
        guard running else { return }
        stopping = true
        engine?.cancelProbe()
    }
    private func start() {
        guard let engine else { return }
        samples = []
        running = true
        stopping = false
        issue = nil
        engine.compareDecode(copy: copy) { sample in
            samples.append(sample)
        } finished: { message in
            issue = message
            running = false
            stopping = false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("PocketMoE speed test", systemImage: "speedometer")
                .font(.headline)
            Picker("Built-in prompt", selection: $copy) {
                Text("Agent · 16 tokens").tag(false)
                Text("JSON copy · 12 tokens").tag(true)
            }
            .pickerStyle(.segmented)
            .disabled(running)
            Text(engine?.draftName == nil
                 ? "Runs direct, history, history, then direct. History copies repeated prompt text only after Qwen verifies every token. Load DFlash2 to compare adaptive decoding."
                 : "Runs direct, adaptive, adaptive, then direct. Each trial starts with an empty conversation and shares the expert cache.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if running {
                ProgressView(value: Double(samples.count), total: Double(trials))
                Button(stopping ? "Stopping…" : "Stop test · \(samples.count) of \(trials) complete", role: .cancel) {
                    stop()
                }
                .disabled(stopping)
            } else {
                Button("Run on this iPad", action: start)
                    .buttonStyle(.borderedProminent)
                    .disabled(agentBusy || scenePhase != .active)
            }
            ForEach(samples) { row in
                HStack {
                    Text("\(row.id) · \(row.mode)")
                    Spacer()
                    Text(String(format: "%.2f tok/s", row.tokensPerSecond))
                        .fontWeight(.medium)
                    Text("\(row.firstTokenUs / 1000) ms to first")
                        .foregroundStyle(.secondary)
                }
                .font(.caption.monospacedDigit())
            }
            if let issue { Text(issue).font(.caption).foregroundStyle(.secondary) }
            if !running && !samples.isEmpty {
                if samples.contains(where: { $0.gpuFailures > 0 || $0.decodeCommands == 0 }) {
                    Label("Metal failed or was unavailable during this test.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if samples.count == trials, let first = samples.first {
                    let same = samples.allSatisfy { $0.tokens == first.tokens }
                    Label(same ? "All \(first.tokens.count) tokens matched in every trial." : "Token outputs differed across trials.",
                          systemImage: same ? "checkmark.circle" : "exclamationmark.triangle")
                }
                ShareLink(item: report) { Label("Share test results", systemImage: "square.and.arrow.up") }
                Text("Includes timings, memory, thermal state and built-in test output IDs. Your chats stay private.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        .onChange(of: scenePhase) { _, phase in if phase == .background { stop() } }
        .onDisappear { stop() }
    }
}
#endif
