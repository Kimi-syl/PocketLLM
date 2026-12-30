import SwiftUI
import PocketLLMKit

/// Agent Dashboard for iPad / iOS:
/// - Live telemetry, State Capsule inspector, SQLite FTS5 history search, and event feed
/// - PocketMoE & Qwen4 M2 engine tuning, background survival, Kernarium Linux 6.18 VM
/// - 22-tool configuration & Kotlin ToolRouter inspector
///
/// Multi-turn agent prompting and tool calling run directly in the main **Chat** tab.
struct KimiAgentView: View {
    var onOpenChat: (() -> Void)? = nil

    #if POCKETMOE_STANDALONE
    @AppStorage("settings.standalonePocketMoE") private var standalone = false
    @AppStorage("settings.fixedPocketDraft") private var fixedDraft = false
    @ObservedObject private var packStore = ModelStore.shared
    @State private var packing = false
    @State private var replaceAfterPack = true
    @State private var packStatus = ""
    #endif
    @ObservedObject private var agent = KimiAgentEngine.shared
    @ObservedObject private var local = LocalEngine.shared
    @ObservedObject private var bg = AgentBackgroundCoordinator.shared
    @ObservedObject private var linux = KernariumLinuxEngine.shared
    @EnvironmentObject var settings: AppSettings

    @State private var searchQuery = ""
    @State private var showHistory = false
    @State private var showTerminal = false
    @State private var showToolsList = false
    @State private var showToolRouter = false
    @State private var customImageRef = ""
    @State private var shellInput = ""
    @State private var shellTranscript = "$ uname -a\nReady. Commands run in Kernarium Linux 6.18 when booted, or POSIX Mini-Shell (0 MB RAM) over Documents/AgentWorkspace."
    @State private var routerInput = ""
    @State private var routerEnabled: Set<String> = Set(Self.agentKitTools)
    @State private var routerResult: String?

    private static let agentKitTools = [
        "web_search", "read_url", "calculate", "datetime", "run_code", "write_file"
    ]

    private var activeToolCount: Int {
        AgentToolExecutor.catalog.filter { $0.id == "update_state" || !settings.disabledAgentTools.contains($0.id) }.count
    }

    private var maxTokensBinding: Binding<Double> {
        Binding(
            get: { Double(min(AppSettings.maxTokensMax, max(AppSettings.maxTokensMin, settings.maxTokens))) },
            set: { settings.maxTokens = Int($0.rounded()) }
        )
    }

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
                                HStack(spacing: 4) {
                                    Text(s.title)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    if agent.chatSessionId == s.id {
                                        Text("CHAT")
                                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Color.accentColor.opacity(0.18), in: Capsule())
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                Text("epoch \(s.epoch) · rev \(s.capsule_revision) · \(s.status)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section {
                    #if POCKETMOE_STANDALONE
                    Toggle("Standalone PocketMoE (Experimental)", isOn: $standalone)
                    if standalone {
                        if let source = packStore.optimisedQwen4URL {
                            if source.pathExtension.lowercased() == "pmoe"
                                || FileManager.default.fileExists(atPath: source.deletingPathExtension().appendingPathExtension("pmoe").path) {
                                Text("Packed .pmoe experts active (1 sequential SSD read per miss). Reload shard 1 if you just packed.")
                                    .font(.caption)
                            } else {
                                Toggle("Replace Shard 1 .gguf after verified pack", isOn: $replaceAfterPack)
                                    .font(.caption)
                                Button(packing ? "Packing and verifying…" : "Pack Qwen4 experts → .pmoe") {
                                    packing = true
                                    packStatus = "Keep the app open while packing."
                                    let replace = replaceAfterPack
                                    DispatchQueue.global(qos: .utility).async {
                                        let result = PocketMoEEngine.packExperts(source, replaceOriginal: replace)
                                        DispatchQueue.main.async {
                                            packStatus = result
                                            packing = false
                                            packStore.refresh()
                                        }
                                    }
                                }
                                .disabled(packing)
                                Text("Temporarily needs ~11 GB free during packing. With Replace ON, removes the duplicate .gguf after bit-exact verification.")
                                    .font(.caption2)
                                if !packStatus.isEmpty { Text(packStatus).font(.caption) }
                            }
                        }
                        Text("Reload a two-shard Qwen4 text model to run the standalone Rust + Metal engine with batched DFlash2 and disk-backed epoch checkpoints. Vision models stay on llama.cpp.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if settings.enableDFlash {
                            Toggle("Override adaptive draft length", isOn: $fixedDraft)
                            Text(fixedDraft ? "Fixed draft length up to 6 tokens." : "Adaptive mode tries 1–6 draft tokens and pauses drafting when direct decoding is faster.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    #endif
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
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Max Output Tokens")
                                .font(.caption)
                            Spacer()
                            Text(settings.unlimitedMaxTokens ? "∞ Unlimited" : "\(settings.maxTokens)")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(settings.unlimitedMaxTokens ? Color.accentColor : Color.primary)
                            Button {
                                settings.unlimitedMaxTokens.toggle()
                            } label: {
                                Label("Unlimit", systemImage: "infinity")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .tint(settings.unlimitedMaxTokens ? .accentColor : .secondary)
                        }
                        Slider(
                            value: maxTokensBinding,
                            in: Double(AppSettings.maxTokensMin)...Double(AppSettings.maxTokensMax),
                            step: Double(AppSettings.maxTokensStep)
                        )
                        .disabled(settings.unlimitedMaxTokens)
                        .opacity(settings.unlimitedMaxTokens ? 0.45 : 1.0)
                        HStack(spacing: 6) {
                            ForEach(AppSettings.maxTokensPresets, id: \.self) { preset in
                                Button("\(preset / 1024)k") {
                                    settings.unlimitedMaxTokens = false
                                    settings.maxTokens = preset
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .tint(!settings.unlimitedMaxTokens && settings.maxTokens == preset ? .accentColor : .secondary)
                            }
                            Button("∞") {
                                settings.unlimitedMaxTokens = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .tint(settings.unlimitedMaxTokens ? .accentColor : .secondary)
                        }
                    }
                    Picker("MoE Expert Cache", selection: $settings.moeCacheMB) {
                        ForEach(AppSettings.moeCacheChoices, id: \.mb) { choice in
                            Text(choice.label).tag(choice.mb)
                        }
                    }
                    #if POCKETMOE_STANDALONE
                    if local.usesPocketMoE || standalone {
                        Text(settings.moeCacheMB == 0
                             ? "PocketMoE uses a minimal 64 MiB buffer with prefetch off."
                             : "Auto adjusts the expert cache as the conversation grows. Memory warnings release unused experts before clearing any conversation history.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    #endif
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
                    Text("Engine, KV, lazy mmap, DFlash & PocketMoE cache apply next time you load a model.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("PocketMoE Engine & Context")
                }

                Section("Background Survival & Live Activity") {
                    Toggle("Silent Audio Keep-Alive", isOn: $settings.keepAliveAudio)
                    Text("Combines ProcessInfo priority assertion, auto-renewing background tasks, Jetsam memory-pressure checkpoints, Live Activities, and optional silent audio keep-alive so long agent runs survive backgrounding.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if !bg.lastBackgroundNote.isEmpty {
                        Text(bg.lastBackgroundNote)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Linux Environment (Kernarium)") {
                    HStack {
                        Text("Shell Backend")
                            .font(.caption)
                        Spacer()
                        Text(linux.isRunning ? "Linux 6.18 VM" : "POSIX Mini-Shell")
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundStyle(linux.isRunning ? .green : .secondary)
                    }
                    HStack {
                        Text("Kernarium Runtime")
                            .font(.caption)
                        Spacer()
                        Text(linux.state.rawValue)
                            .font(.caption2.monospaced())
                            .foregroundStyle(linux.runtimeAvailable ? .primary : .secondary)
                    }
                    Picker("Guest RAM", selection: $linux.guestMemoryMB) {
                        Text("512 MB (Min · 8 GB iPad)").tag(512)
                        Text("640 MB").tag(640)
                        Text("768 MB").tag(768)
                        Text("1024 MB").tag(1024)
                    }
                    .font(.caption)

                    if !linux.installedImages.isEmpty {
                        Picker("Rootfs Image", selection: $linux.selectedImageName) {
                            ForEach(linux.installedImages, id: \.lastPathComponent) { url in
                                Text(url.lastPathComponent).tag(url.lastPathComponent)
                            }
                        }
                        .font(.caption)
                    }

                    HStack(spacing: 8) {
                        if linux.isRunning {
                            Button("Suspend") { linux.quiesceForBackground() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            Button("Stop", role: .destructive) { linux.stop() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        } else if linux.state == .quiesced {
                            Button("Resume VM") { linux.resumeFromBackground() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        } else {
                            Button("Boot Linux 6.18") { linux.boot() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(!linux.runtimeAvailable || linux.installedImages.isEmpty || linux.state == .booting)
                        }
                        Button(showTerminal ? "Hide Shell" : "Open Shell") {
                            showTerminal.toggle()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    // 1-click OCI/Docker arm64 image pulls (referencing Kimi-syl/Kernarium DockerPull)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Pull Small arm64 Linux Image (OCI)")
                            .font(.caption.weight(.semibold))
                        ForEach(KernariumDockerPull.presets, id: \.ref) { preset in
                            Button {
                                linux.pullOCIImage(preset.ref)
                            } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(preset.label)
                                        .font(.caption.weight(.medium))
                                    Text(preset.note)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .disabled(linux.isPullingImage)
                        }
                        HStack {
                            TextField("docker pull alpine:latest", text: $customImageRef)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                            Button("Pull") {
                                let ref = customImageRef
                                customImageRef = ""
                                linux.pullOCIImage(ref)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(linux.isPullingImage || customImageRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        if linux.isPullingImage || !linux.pullStatus.isEmpty {
                            Text(linux.pullStatus)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        if let err = linux.lastError {
                            Text(err)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                    Text("Uses Kimi-syl/Kernarium KRuntime_6_18_4K.framework when embedded; automatically runs 35+ POSIX commands & JS in-process with 0 MB extra RAM otherwise.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("Agent Tools (\(activeToolCount)/\(AgentToolExecutor.catalog.count))") {
                    DisclosureGroup("Configure All \(AgentToolExecutor.catalog.count) Tools", isExpanded: $showToolsList) {
                        ForEach(["Linux & Code", "Web & Network", "Compute & Device", "Workspace Files", "Session Memory"], id: \.self) { category in
                            Text(category)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.top, 4)
                            ForEach(AgentToolExecutor.catalog.filter { $0.category == category }) { tool in
                                Toggle(isOn: Binding(
                                    get: { tool.id == "update_state" || !settings.disabledAgentTools.contains(tool.id) },
                                    set: { enabled in
                                        guard tool.id != "update_state" else { return }
                                        if enabled {
                                            settings.disabledAgentTools.remove(tool.id)
                                        } else {
                                            settings.disabledAgentTools.insert(tool.id)
                                        }
                                        agent.syncToolRegistry()
                                    }
                                )) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(tool.id)
                                            .font(.caption.monospaced().weight(.medium))
                                        Text(tool.summary)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .disabled(tool.id == "update_state")
                            }
                        }
                    }
                    .font(.footnote)

                    DisclosureGroup("Inspect Kotlin ToolRouter", isExpanded: $showToolRouter) {
                        TextField("e.g. What is 23*7+4?", text: $routerInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                        Button("Route Message") { runToolRouter() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        ForEach(Self.agentKitTools, id: \.self) { tool in
                            Toggle(tool, isOn: Binding(
                                get: { routerEnabled.contains(tool) },
                                set: { if $0 { routerEnabled.insert(tool) } else { routerEnabled.remove(tool) } }
                            ))
                            .font(.caption)
                        }
                        if let routerResult {
                            Text(routerResult)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.footnote)
                }
            }
            .navigationTitle("Agent Dashboard")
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
                    dashboardHeaderCard
                    telemetryStrip
                    #if POCKETMOE_STANDALONE
                    if let engine = local.standalone {
                        PocketMoEBenchmarkCard(engineID: ObjectIdentifier(engine), agentBusy: agent.isRunning)
                            .id(ObjectIdentifier(engine))
                    }
                    #endif
                    if let err = agent.lastError {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }
                    capsuleCard
                    if showTerminal { miniTerminalCard }
                    if agent.isRunning || !agent.liveOutput.isEmpty {
                        outputCard
                    }
                    if showHistory { historyCard }
                    eventsCard
                }
                .padding()
            }
            .navigationTitle(agent.status?.title ?? "Agent Dashboard")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Compact") {
                        agent.compactNow(reason: "manual")
                    }
                    .disabled(agent.activeSessionId == nil || agent.isRunning)

                    Button {
                        showTerminal.toggle()
                    } label: {
                        Image(systemName: "terminal")
                    }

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
            metricTile("Tools", "\(activeToolCount) active")
            metricTile("Shell", linux.isRunning ? "Linux 6.18" : "POSIX 0M")
        }
    }

    private var miniTerminalCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(linux.isRunning ? "Kernarium Linux 6.18 Shell" : "POSIX Mini-Shell (/workspace)", systemImage: "terminal")
                    .font(.headline)
                Spacer()
                Button("Clear") { shellTranscript = "" }
                    .font(.caption)
            }
            ScrollView {
                Text(linux.isRunning && !linux.consoleLog.isEmpty ? linux.consoleLog : shellTranscript)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 110, maxHeight: 220)
            .padding(8)
            .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

            HStack {
                TextField("ls -la, uname -a, js -e '2+2', curl -I https://example.com", text: $shellInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospaced())
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit { runShellSnippet() }
                Button("Run") { runShellSnippet() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(shellInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private func runShellSnippet() {
        let cmd = shellInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        shellInput = ""
        DispatchQueue.global(qos: .userInitiated).async {
            let res = AgentToolExecutor.shared.runInteractiveShell(cmd)
            let entry = "\n$ \(cmd)\n\(res.output.isEmpty ? "(exit \(res.exitCode))" : res.output)"
            DispatchQueue.main.async {
                shellTranscript.append(entry)
                if shellTranscript.count > 16_000 {
                    shellTranscript = String(shellTranscript.suffix(12_000))
                }
            }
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

    private var dashboardHeaderCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(
                    agent.isRunning ? "Agent Turn Active" : "Agent Dashboard",
                    systemImage: agent.isRunning ? "bolt.circle.fill" : "gauge.with.dots.needle.67percent"
                )
                .font(.headline)
                .foregroundStyle(agent.isRunning ? Color.green : Color.primary)
                Spacer()
                if agent.isRunning {
                    Button("Stop", role: .destructive) {
                        agent.stop()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            Text("Multi-turn tool calling now runs directly in the main Chat tab (toggle Agent Tools in Chat). Use this dashboard to monitor live metrics, state capsules, Linux VM, tools, and session history.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                if let onOpenChat {
                    Button {
                        onOpenChat()
                    } label: {
                        Label("Open Chat", systemImage: "bubble.left.and.bubble.right.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                if let sid = agent.activeSessionId, agent.chatSessionId != sid {
                    Button {
                        agent.chatSessionId = sid
                        onOpenChat?()
                    } label: {
                        Label("Attach Session to Chat", systemImage: "arrow.turn.up.right")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button("Compact") {
                    agent.compactNow(reason: "manual")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(agent.activeSessionId == nil || agent.isRunning)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private var outputCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Live Agent Stream")
                    .font(.headline)
                Spacer()
                if agent.isRunning {
                    ProgressView()
                        .scaleEffect(0.8)
                }
            }
            Text(agent.liveOutput.isEmpty ? "Idle." : agent.liveOutput)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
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

    private func runToolRouter() {
        let router = ToolRouter()
        let category = router.route(
            userMessage: routerInput,
            enabledTools: Set(routerEnabled)
        )
        if let category {
            let tools = (category.tools as? [String])?.joined(separator: ", ") ?? "?"
            routerResult = "routed tools: \(tools)\n\nhint:\n\(category.hint)"
        } else {
            routerResult = "no route — the agent answers directly"
        }
    }
}
