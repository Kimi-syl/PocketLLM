import AVFoundation
import SwiftUI
import UIKit

/// Inference, prompt, speech (TTS), local OpenAI API server, and account settings.
///
/// Experimental PocketMoE / Qwen4 / background agent tuning lives in the unified
/// Agent tab so Settings stays clean and focused.
struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var speech: PhononTTSEngine
    @EnvironmentObject var localServer: LocalOpenAIServer
    @StateObject private var voiceCloner = VoiceCloneEngine.shared
    @StateObject private var storage = StorageInspector.shared
    @State private var customTTSURL = ""
    @State private var copiedEndpoint = false
    @State private var ttsTestText = "PocketLLM is running entirely on this device with on-device speech synthesis."
    @State private var ttsTestMode: PhononTTSEngine.TestMode = .activeEngine

    private var maxTokensBinding: Binding<Double> {
        Binding(
            get: { Double(min(AppSettings.maxTokensMax, max(AppSettings.maxTokensMin, settings.maxTokens))) },
            set: { settings.maxTokens = Int($0.rounded()) }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                inferenceSection
                storageSection
                localOpenAIServerSection
                speechSection
                voiceCloningSection
                promptSection
                remoteServerSection
                accountSection
            }
            .navigationTitle("Settings")
        }
    }

    private var inferenceSection: some View {
        Section {
            Picker("Context length", selection: $settings.contextSize) {
                ForEach(AppSettings.contextChoices, id: \.self) { size in
                    Text(size >= 1024 ? "\(size / 1024)k (\(size))" : "\(size)").tag(size)
                }
            }
            Picker("KV cache quant", selection: $settings.kvCacheType) {
                ForEach(AppSettings.kvCacheChoices, id: \.id) { choice in
                    Text(choice.label).tag(choice.id)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Max tokens")
                    Spacer()
                    Text(settings.unlimitedMaxTokens ? "Unlimited (until EOS / ctx)" : "\(settings.maxTokens)")
                        .font(.callout.monospacedDigit().weight(.semibold))
                        .foregroundStyle(settings.unlimitedMaxTokens ? Color.accentColor : Color.primary)
                    Button {
                        settings.unlimitedMaxTokens.toggle()
                    } label: {
                        Label("Unlimited", systemImage: "infinity")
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
                HStack(spacing: 8) {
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
            VStack(alignment: .leading) {
                Text("Temperature: \(settings.temperature, specifier: "%.2f")")
                Slider(value: $settings.temperature, in: 0...2, step: 0.05)
            }
            VStack(alignment: .leading) {
                Text("Top-p: \(settings.topP, specifier: "%.2f")")
                Slider(value: $settings.topP, in: 0...1, step: 0.01)
            }
            Stepper("Top-k: \(settings.topK)", value: $settings.topK, in: 1...200)
            Stepper("Threads: \(settings.threads)", value: $settings.threads, in: 1...8)
            Toggle("Metal GPU offload", isOn: $settings.gpuOffload)

            Text("Context length, threads and Metal offload apply when the model is loaded. Experimental PocketMoE, DFlash2 and background agent controls live in the Agent Dashboard tab.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("Inference")
        }
    }

    private var storageSection: some View {
        Section {
            NavigationLink {
                StorageInspectorView()
            } label: {
                HStack {
                    Label("Inspect Storage", systemImage: "internaldrive")
                    Spacer()
                    if let snap = storage.snapshot {
                        Text("\(StorageInspector.formatBytes(snap.totalAppBytes)) · \(StorageInspector.formatBytes(snap.deviceAvailableBytes)) free")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Tap to scan")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack {
                Button(role: .destructive) {
                    Task { await storage.cleanAllSafeCaches() }
                } label: {
                    Label(
                        storage.isCleaning
                            ? "Cleaning Cache…"
                            : "Clean Cache" + (storage.snapshot.map { " (\(StorageInspector.formatBytes($0.totalCleanableCacheBytes)))" } ?? ""),
                        systemImage: "trash"
                    )
                }
                .disabled(storage.isCleaning || (storage.snapshot?.totalCleanableCacheBytes ?? 1) == 0)

                Spacer()

                if storage.isScanning || storage.isCleaning {
                    ProgressView()
                }
            }

            if !storage.lastActionMessage.isEmpty {
                Text(storage.lastActionMessage)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Storage & Cache")
        } footer: {
            Text("Inspect downloaded models, Linux images, audio files, and caches, or safely purge MLX audio/Hub/shader/temp caches without deleting installed models.")
                .font(.footnote)
        }
        .task {
            if storage.snapshot == nil {
                await storage.refresh()
            }
        }
    }

    private var localOpenAIServerSection: some View {
        Section {
            Toggle(
                "Enable Local OpenAI Endpoint",
                isOn: Binding(
                    get: { localServer.isRunning },
                    set: { on in
                        if on { localServer.start() } else { localServer.stop() }
                    }
                )
            )

            Stepper("Port: \(settings.openAIServerPort)", value: $settings.openAIServerPort, in: 1024...65535)
                .disabled(localServer.isRunning)
            Toggle("Allow LAN access (0.0.0.0)", isOn: $settings.openAIServerAllowLAN)
                .disabled(localServer.isRunning)
            Toggle("Keep alive in background", isOn: $settings.openAIServerKeepAlive)

            SecureField("Optional Bearer API key", text: $settings.openAIServerAPIKey)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            if localServer.isRunning {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(localServer.baseURLString)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        Text("Active: \(localServer.activeRequests) · Total: \(localServer.totalRequests)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(copiedEndpoint ? "Copied" : "Copy") {
                        UIPasteboard.general.string = localServer.baseURLString
                        copiedEndpoint = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedEndpoint = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if let err = localServer.lastError {
                Text(err).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("Local OpenAI API Server")
        } footer: {
            Text("Exposes GET /v1/models, POST /v1/chat/completions (streaming SSE + non-streaming), and POST /v1/audio/speech (Phonon WAV) to local apps or devices on your Wi-Fi network.")
                .font(.footnote)
        }
    }

    private var speechSection: some View {
        Section {
            Picker(
                "Speech Engine",
                selection: Binding(
                    get: { speech.selectedModelId },
                    set: { newId in
                        Task { await speech.activate(modelId: newId) }
                    }
                )
            ) {
                ForEach(PhononTTSEngine.catalog) { option in
                    let badge = option.isSystem ? "" : (speech.isInstalled(option) ? " ✓" : " ⬇")
                    Text("\(option.title)\(badge)").tag(option.id)
                }
            }

            Text(speech.selectedOption.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)

            if speech.selectedOption.isSystem {
                Picker("System Voice", selection: $speech.selectedSystemVoiceId) {
                    ForEach(speech.systemVoices, id: \.identifier) { v in
                        let tier = v.quality == .premium ? " ★" : (v.quality == .enhanced ? " +" : "")
                        Text("\(v.name) (\(v.language))\(tier)").tag(v.identifier)
                    }
                }
                VStack(alignment: .leading) {
                    Text("Rate: \(speech.systemRate, specifier: "%.2f")")
                        .font(.caption)
                    Slider(value: $speech.systemRate, in: 0.35...0.65, step: 0.01)
                }
                VStack(alignment: .leading) {
                    Text("Pitch: \(speech.systemPitch, specifier: "%.2f")")
                        .font(.caption)
                    Slider(value: $speech.systemPitch, in: 0.75...1.25, step: 0.05)
                }
            } else {
                switch speech.state {
                case .systemFallback:
                    LabeledContent("Status", value: "System fallback (needs iOS 18+)")
                case .notInstalled:
                    LabeledContent("Status", value: speech.selectedOption.isMLX ? "Not loaded (\(speech.selectedOption.sizeLabel))" : "Not downloaded")
                    if speech.selectedOption.isMLX || speech.selectedOption.downloadBaseURL != nil {
                        Button {
                            Task { await speech.downloadSelectedModel() }
                        } label: {
                            Label(
                                speech.selectedOption.isMLX
                                    ? (speech.isInstalled(speech.selectedOption) ? "Load \(speech.selectedOption.title)" : "Download & Load (\(speech.selectedOption.sizeLabel))")
                                    : "Download \(speech.selectedOption.title)",
                                systemImage: "arrow.down.circle"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                    }
                case .downloading(let fraction):
                    LabeledContent("Downloading", value: String(format: "%.0f%%", fraction * 100))
                    ProgressView(value: fraction)
                case .loading:
                    HStack {
                        Text(speech.selectedOption.isMLX ? "Downloading / loading MLX TTS…" : "Loading / compiling Core ML…")
                        Spacer()
                        ProgressView()
                    }
                case .ready:
                    LabeledContent(
                        "Status",
                        value: speech.selectedOption.isMLX
                            ? "Ready · MLX GPU (\(speech.selectedOption.sizeLabel))"
                            : (speech.useNeuralEngine ? "Ready · Neural Engine" : "Ready · CPU FP32")
                    )
                    if !speech.voices.isEmpty {
                        Picker("Voice", selection: Binding(
                            get: { speech.selectedVoice ?? speech.voices[0] },
                            set: { speech.setVoice($0) }
                        )) {
                            ForEach(speech.voices, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    if !speech.selectedOption.isMLX {
                        Picker("Normalization", selection: $speech.selectedLanguageCode) {
                            ForEach(PhononTTSEngine.languageChoices, id: \.code) { item in
                                Text(item.label).tag(item.code)
                            }
                        }
                        Toggle("Use Apple Neural Engine (ANE)", isOn: Binding(
                            get: { speech.useNeuralEngine },
                            set: { val in
                                speech.useNeuralEngine = val
                                Task { await speech.reloadCurrentBackend() }
                            }
                        ))
                        Toggle("Direct WAV Playback (Recommended for LiveContainer)", isOn: $speech.preferDirectWAVPlayer)
                    }
                    if let ms = speech.lastFirstChunkMilliseconds {
                        LabeledContent("First audio", value: String(format: "%.0f ms", ms))
                    }
                    if let realtime = speech.lastRealtimeFactor {
                        LabeledContent("Speed", value: String(format: "%.1f× real time", realtime))
                    }
                    if speech.selectedOption.isMLX {
                        HStack {
                            Button("Unload from RAM") {
                                speech.unloadCurrentMLXModel()
                            }
                            .font(.footnote)
                            Spacer()
                            Button("Delete cached model", role: .destructive) {
                                speech.deleteDownloadedModel(speech.selectedOption)
                            }
                            .font(.footnote)
                        }
                    } else if speech.selectedOption.isPrebundled {
                        Button("Reinstall & Recompile Prebundled 31M") {
                            Task { await speech.reinstallPrebundledModel() }
                        }
                        .font(.footnote)
                    } else {
                        Button("Delete downloaded bundle", role: .destructive) {
                            speech.deleteDownloadedModel(speech.selectedOption)
                        }
                        .font(.footnote)
                    }
                case .failed(let message):
                    LabeledContent("Status", value: "Failed")
                    Text(message).font(.caption).foregroundStyle(.red)
                    if speech.selectedOption.isMLX || speech.selectedOption.downloadBaseURL != nil {
                        Button("Retry Download / Load") {
                            Task { await speech.downloadSelectedModel() }
                        }
                    }
                }

                if !speech.selectedOption.isMLX {
                    DisclosureGroup("Download custom Phonon Core ML URL") {
                        TextField("https://huggingface.co/.../resolve/main/", text: $customTTSURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .font(.caption)
                        Button("Fetch bundle.json") {
                            if let url = URL(string: customTTSURL.trimmingCharacters(in: .whitespacesAndNewlines)) {
                                Task { await speech.downloadModels(from: url, modelId: "custom-phonon") }
                            }
                        }
                        .disabled(URL(string: customTTSURL.trimmingCharacters(in: .whitespacesAndNewlines)) == nil)
                    }
                    .font(.footnote)
                }
            }

            // Dedicated TTS & Audio Test (replaces the old blind "Speak a sample" button)
            VStack(alignment: .leading, spacing: 8) {
                Text("TTS Audio Test")
                    .font(.subheadline.weight(.semibold))
                TextField("Test text…", text: $ttsTestText, axis: .vertical)
                    .lineLimit(2...4)
                    .font(.callout)
                Picker("Test Mode", selection: $ttsTestMode) {
                    ForEach(PhononTTSEngine.TestMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.menu)

                HStack {
                    Button {
                        speech.testSpeech(ttsTestText, mode: ttsTestMode)
                    } label: {
                        Label(speech.isSpeaking ? "Speaking…" : "Run Test", systemImage: "speaker.wave.2.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Spacer()

                    Button("Stop") { speech.stop() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                LabeledContent(
                    "Audio Output",
                    value: "\(speech.lastOutputRoute) · \(Int((speech.lastOutputVolume * 100).rounded()))%"
                )
                .font(.caption)
                .onAppear { speech.refreshAudioDiagnostics() }

                if !speech.lastTestReport.isEmpty {
                    Text(speech.lastTestReport)
                        .font(.caption2.monospaced())
                        .foregroundStyle(speech.lastTestReport.hasPrefix("OK") ? Color.secondary : Color.orange)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("Daily Speech (TTS)")
        } footer: {
            Text("Lightweight daily engines: Prebundled Phonon 31M (Core ML), Kokoro 82M (50+ voices), Chatterbox Turbo 4-bit, MOSS-TTS-Nano (ZH/EN), Pocket-TTS, Soprano 80M, KittenTTS Nano, or Apple System Voice. For long-form audio generation, big studio models, and Voice Cloning, open the Audio tab.")
                .font(.footnote)
        }
    }

    private var voiceCloningSection: some View {
        Section {
            NavigationLink {
                VoiceCloneView()
            } label: {
                HStack {
                    Label("Voice Cloning Studio", systemImage: "waveform.and.mic")
                    Spacer()
                    Text("\(voiceCloner.profiles.count) saved")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Audio Studio & Voice Cloning")
        } footer: {
            Text("Full long-form narration (Qwen3-TTS 1.7B VoiceDesign / CustomVoice, VoxCPM2 48 kHz, Orpheus 3B, Chatterbox) and Voice Cloning live in the dedicated Audio tab.")
                .font(.footnote)
        }
    }

    private var promptSection: some View {
        Section {
            TextField("You are a helpful assistant…", text: $settings.systemPrompt, axis: .vertical)
                .lineLimit(3...8)
                .autocorrectionDisabled()
            Text("Prepended to every reply, on all local and remote backends. Not shown in the conversation.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("System prompt")
        }
    }

    private var remoteServerSection: some View {
        Section {
            TextField("http://192.168.1.100:8080/", text: $settings.serverURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Text("Remote OpenAI-compatible client target (e.g. desktop CLI `pocketllm serve` or another device on your LAN).")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("Remote server client")
        }
    }

    private var accountSection: some View {
        Section {
            SecureField("hf_…", text: $settings.hfToken)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Text("Only needed for gated Hugging Face repositories. Public models download without it.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("Hugging Face access token")
        }
    }
}
