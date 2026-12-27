import SwiftUI

/// iPad-adaptive console for the embedded Kimi Harness agent:
/// displays live prefix-cache hit rates, KV quantization, epoch rollovers,
/// state capsule, available Jetsam RAM, and local SQLite FTS5 history search.
struct KimiAgentView: View {
    @ObservedObject private var agent = KimiAgentEngine.shared
    @ObservedObject private var local = LocalEngine.shared
    @ObservedObject private var bg = AgentBackgroundCoordinator.shared
    @EnvironmentObject var settings: AppSettings

    @State private var taskText = ""
    @State private var searchQuery = ""
    @State private var showHistory = false

    var body: some View {
        NavigationSplitView {
            List {
                Section("Sessions") {
                    if agent.sessions.isEmpty {
                        Text("No sessions yet")
                            .foregroundStyle(.secondary)
                            .font(.footnote)
                    }
                    ForEach(agent.sessions) { s in
                        Button {
                            agent.refreshStatus(sessionId: s.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(s.title)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Text("epoch \(s.epoch) · rev \(s.capsule_revision) · \(s.status)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("Cache & Context") {
                    Button("Apply PocketMoE M2 96k Preset") {
                        settings.applyQwen4iPadSafePreset()
                    }
                    .font(.footnote.weight(.semibold))
                    Picker("KV Cache", selection: $settings.kvCacheType) {
                        ForEach(AppSettings.kvCacheChoices, id: \.id) { choice in
                            Text(choice.label).tag(choice.id)
                        }
                    }
                    Picker("Context Window", selection: $settings.contextSize) {
                        ForEach(AppSettings.contextChoices, id: \.self) { size in
                            Text("\(size / 1024)k").tag(size)
                        }
                    }
                    Picker("MoE Expert Cache", selection: $settings.moeCacheMB) {
                        ForEach(AppSettings.moeCacheChoices, id: \.mb) { choice in
                            Text(choice.label).tag(choice.mb)
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("CPU/GPU Miss Share: \(Int(settings.moeCacheCpuShare * 100))%")
                            .font(.caption)
                        Slider(value: $settings.moeCacheCpuShare, in: 0...0.5, step: 0.05)
                    }
                    Toggle("DFlash Speculative", isOn: $settings.enableDFlash)
                    if settings.enableDFlash {
                        Stepper("Draft tokens: \(settings.draftMax)", value: $settings.draftMax, in: 1...8)
                    }
                    Toggle("Lazy mmap (PLE on demand)", isOn: $settings.lazyMode)
                    Toggle("Keep PLE table on CPU", isOn: $settings.pleOnCpu)
                    Toggle("Load MTP head (+2B RAM)", isOn: $settings.loadMtp)
                    Stepper("Auto-compact: \(settings.autoCompactPct)%", value: $settings.autoCompactPct, in: 40...95, step: 5)
                    Text("KV, lazy mmap, DFlash & PocketMoE cache apply next time you load a model in Chat.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("Background & Live Activity") {
                    Toggle("Silent Audio Keep-Alive", isOn: $settings.keepAliveAudio)
                    Text("Live Activities show status & deep-link resume, but do NOT prevent iPadOS suspension or Jetsam. When background time expires, the agent auto-checkpoints its state capsule to SQLite. Audio keep-alive is opt-in to extend background runtime.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if !bg.lastBackgroundNote.isEmpty {
                        Text(bg.lastBackgroundNote)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Kimi Agent")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        agent.refreshSessions()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    telemetryStrip
                    if let err = agent.lastError {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }
                    capsuleCard
                    outputCard
                    composerCard
                    if showHistory { historyCard }
                    eventsCard
                }
                .padding()
            }
            .navigationTitle(agent.status?.title ?? "Cache-Aware Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Compact") {
                        agent.compactNow(reason: "manual")
                    }
                    .disabled(agent.activeSessionId == nil || agent.isRunning)

                    Button {
                        showHistory.toggle()
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                }
            }
        }
        .onAppear {
            agent.refreshSessions()
            agent.refreshMemoryReading()
        }
    }

    private var telemetryStrip: some View {
        let hitPct: String = {
            if let rate = agent.status?.usage?.cache_hit_rate {
                return String(format: "%.0f%%", rate * 100)
            }
            return "—"
        }()
        let est = agent.status?.prompt_estimate ?? 0
        let limit = agent.status?.input_limit ?? settings.contextSize
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 8)], spacing: 8) {
            metricTile("Model", local.isReady ? (local.isQwen4Model ? "Qwen4 · \(local.kvCacheLabel)" : "KV \(local.kvCacheLabel)") : "unloaded")
            metricTile("Epoch", "\(agent.status?.epoch ?? 0) · rev \(agent.status?.capsule_revision ?? 0)")
            metricTile("KV Hit", "\(hitPct) (\(local.lastCachedTokens)t)")
            metricTile("Context", "\(est) / \(limit)")
            metricTile("Free RAM", "\(agent.availableMemoryMB) MB")
            metricTile("Speed", String(format: "%.1f tok/s", local.lastTokensPerSecond))
            metricTile("MoE / CPU", local.activeMoeCacheMB > 0 ? "\(local.activeMoeCacheMB)M · \(Int(local.activeMoeCpuShare * 100))%" : "off")
            metricTile("DFlash", local.usingDFlash ? String(format: "ON (%.2f×)", local.lastDraftAcceptLen) : "off")
            metricTile("Live Act.", bg.liveActivityActive ? "ON" : "idle")
            metricTile("BG Task", bg.backgroundTaskActive ? (bg.keepAliveAudioActive ? "Task+Audio" : "Task") : "idle")
        }
    }

    private func metricTile(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospaced().weight(.semibold))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }

    private var capsuleCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("State Capsule")
                .font(.headline)
            if let cap = agent.status?.capsule {
                row("Goal", cap.goal)
                row("Progress", cap.progress)
                row("Step", cap.current_step)
                row("Next", cap.next_step)
                if !cap.decisions.isEmpty {
                    row("Decisions", cap.decisions.joined(separator: " • "))
                }
                if !cap.blockers.isEmpty {
                    row("Blockers", cap.blockers.joined(separator: " • "))
                }
            } else {
                Text("Start a task to initialize the state capsule and SQLite history.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private func row(_ key: String, _ val: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(key)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 68, alignment: .leading)
            Text(val.isEmpty ? "—" : val)
                .font(.caption)
                .textSelection(.enabled)
        }
    }

    private var outputCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Output")
                    .font(.headline)
                Spacer()
                if agent.isRunning {
                    ProgressView()
                        .scaleEffect(0.8)
                }
            }
            Text(agent.liveOutput.isEmpty ? "No active output yet." : agent.liveOutput)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private var composerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Task or follow-up (workspace: Documents/AgentWorkspace)…", text: $taskText, axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.roundedBorder)
            HStack {
                Button("Run New Task") {
                    let t = taskText
                    taskText = ""
                    agent.runTask(t)
                }
                .buttonStyle(.borderedProminent)
                .disabled(agent.isRunning || taskText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if let sid = agent.activeSessionId {
                    Button("Resume / Follow-up") {
                        let t = taskText
                        taskText = ""
                        agent.resume(sessionId: sid, followUp: t.isEmpty ? nil : t)
                    }
                    .buttonStyle(.bordered)
                    .disabled(agent.isRunning)
                }

                Spacer()

                if agent.isRunning {
                    Button("Stop", role: .destructive) {
                        agent.stop()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("SQLite FTS5 History Search")
                .font(.headline)
            HStack {
                TextField("Search archived tool outputs & turns…", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                Button("Search") {
                    agent.searchHistory(query: searchQuery)
                }
                .buttonStyle(.bordered)
            }
            ForEach(agent.historyHits) { hit in
                VStack(alignment: .leading, spacing: 2) {
                    Text("#\(hit.seq) · \(hit.kind) / \(hit.role ?? "-")")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    Text(hit.excerpt)
                        .font(.caption)
                }
                .padding(.vertical, 4)
            }
        }
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private var eventsCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Events")
                .font(.headline)
            if agent.lastEvents.isEmpty {
                Text("No events yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(agent.lastEvents.prefix(12).enumerated()), id: \.offset) { _, ev in
                    Text(ev)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}
