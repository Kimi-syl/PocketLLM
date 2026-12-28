import SwiftUI
import UniformTypeIdentifiers

/// Dedicated top-level **Audio** tab combining:
/// 1. **Long Audio Studio**: big on-device MLX TTS models (Qwen3-TTS 1.7B VoiceDesign /
///    CustomVoice, VoxCPM2 48 kHz, Orpheus 3B, Chatterbox Multilingual, Kokoro 82M, or
///    custom HF repos) generating long multi-paragraph WAV narrations streamed to disk.
/// 2. **Voice Cloning**: record or import a 5–10s voice clip, manage saved voice profiles,
///    and synthesize speech in a cloned voice offline.
struct AudioStudioView: View {
    enum StudioTab: String, CaseIterable, Identifiable {
        case longAudio = "Long Audio"
        case voiceCloning = "Voice Cloning"
        var id: String { rawValue }
    }

    @StateObject private var studio = AudioStudioEngine.shared
    @StateObject private var cloner = VoiceCloneEngine.shared

    @State private var activeMode: StudioTab = .longAudio
    @State private var scriptTitle: String = ""
    @State private var scriptText: String = "Welcome to PocketLLM Audio Studio.\n\nPaste an article, chapter, or script here. PocketLLM automatically splits long text into natural sentences and streams each chunk directly to disk, so you can generate multi-minute speech completely offline on your iPad."
    @State private var selectedPresetVoice: String = "Vivian"
    @State private var stylePrompt: String = "calm, natural narrator"
    @State private var voiceDesignPrompt: String = "A warm, calm British documentary narrator with clear articulation."
    @State private var selectedLanguage: String = "English"
    @State private var useClonedVoiceInLongAudio: Bool = false
    @State private var maxChunkChars: Double = 260
    @State private var sentencePause: Double = 0.25
    @State private var paragraphPause: Double = 0.55
    @State private var showTextImporter: Bool = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Audio Mode", selection: $activeMode) {
                    ForEach(StudioTab.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                if activeMode == .longAudio {
                    longAudioForm
                } else {
                    VoiceCloneContentView()
                }
            }
            .navigationTitle("Audio")
            .fileImporter(
                isPresented: $showTextImporter,
                allowedContentTypes: [.plainText, .text, .utf8PlainText],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        importTextFile(url)
                    }
                case .failure(let error):
                    studio.reportError("Text import failed: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Long Audio Form

    private var longAudioForm: some View {
        Form {
            studioModelSection
            voiceConfigSection
            scriptSection
            playbackAndLibrarySection
        }
    }

    private var studioModelSection: some View {
        Section {
            Toggle("Custom Hugging Face MLX Repo", isOn: $studio.useCustomRepo)

            if studio.useCustomRepo {
                TextField("mlx-community/...", text: $studio.customRepoId)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.callout.monospaced())
            } else {
                Picker("Studio Model", selection: $studio.selectedModelId) {
                    ForEach(AudioStudioEngine.catalog) { option in
                        let cached = MLXDailyTTSEngine.isCached(repoId: option.repoId) ? " ✓" : " ⬇"
                        Text("\(option.title) (\(option.sizeLabel))\(cached)").tag(option.id)
                    }
                }
                .onChange(of: studio.selectedModelId) { _, _ in
                    syncDefaultVoiceForSelection()
                    if studio.loadState != .unloaded {
                        studio.unloadModel()
                    }
                }

                Text(studio.selectedOption.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            switch studio.loadState {
            case .unloaded:
                Button {
                    Task { await studio.loadSelectedModel() }
                } label: {
                    Label("Download / Load Studio Model", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.borderedProminent)
            case .loading(let msg):
                HStack {
                    Text(msg).font(.caption)
                    Spacer()
                    ProgressView()
                }
            case .ready(let title):
                LabeledContent("Status", value: "Loaded · \(title)")
                Button("Unload from RAM", role: .destructive) {
                    studio.unloadModel()
                }
                .font(.footnote)
            case .failed(let msg):
                Text(msg).font(.caption).foregroundStyle(.red)
                Button("Retry Load") {
                    Task { await studio.loadSelectedModel() }
                }
            }

            Button("Delete Selected Model Cache", role: .destructive) {
                studio.deleteSelectedModelCache()
            }
            .font(.footnote)
        } header: {
            Text("Studio Audio Model (MLX)")
        } footer: {
            Text("Larger studio models run on Apple Silicon GPU via MLX. Unload when finished to leave full RAM available for Qwen4-35B-A3B.")
                .font(.footnote)
        }
    }

    private var voiceConfigSection: some View {
        Section {
            if studio.selectedOption.supportsMultilingual || studio.useCustomRepo {
                Picker("Language", selection: $selectedLanguage) {
                    ForEach(AudioStudioEngine.languages, id: \.self) { lang in
                        Text(lang).tag(lang)
                    }
                }
            }

            if !studio.useCustomRepo {
                switch studio.selectedOption.voiceMode {
                case .voiceDesignPrompt:
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Voice Design Description")
                            .font(.caption.weight(.semibold))
                        TextField("Describe pitch, gender, accent, pacing, emotion…", text: $voiceDesignPrompt, axis: .vertical)
                            .lineLimit(2...4)
                    }
                case .customVoiceWithStyle(let speakers):
                    Picker("Speaker", selection: $selectedPresetVoice) {
                        ForEach(speakers, id: \.self) { Text($0).tag($0) }
                    }
                    .onAppear {
                        if !speakers.contains(selectedPresetVoice), let first = speakers.first {
                            selectedPresetVoice = first
                        }
                    }
                    TextField("Emotion / style (e.g. calm, very happy, dramatic)", text: $stylePrompt)
                case .presetList(let presets):
                    Picker("Voice", selection: $selectedPresetVoice) {
                        ForEach(presets, id: \.self) { Text($0).tag($0) }
                    }
                    .onAppear {
                        if !presets.contains(selectedPresetVoice), let first = presets.first {
                            selectedPresetVoice = first
                        }
                    }
                case .optionalClone:
                    Toggle("Narrate with a Saved Cloned Voice", isOn: $useClonedVoiceInLongAudio)
                    if useClonedVoiceInLongAudio {
                        if cloner.profiles.isEmpty {
                            Text("No saved voice profiles yet — switch to the Voice Cloning tab above to record or import one.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        } else {
                            Picker("Cloned Voice", selection: $cloner.selectedProfileId) {
                                ForEach(cloner.profiles) { profile in
                                    Text("\(profile.name) (\(String(format: "%.1fs", profile.durationSeconds)))")
                                        .tag(Optional(profile.id))
                                }
                            }
                        }
                    } else {
                        Text("Using model's default voice (toggle above to narrate with a cloned voice).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                TextField("Optional voice / prompt", text: $selectedPresetVoice)
            }
        } header: {
            Text("Voice & Style")
        }
    }

    private var scriptSection: some View {
        let previewChunks = LongTextChunker.split(scriptText, maxChars: Int(maxChunkChars))

        return Section {
            TextField("Output title (optional, e.g. Chapter 1)", text: $scriptTitle)

            TextEditor(text: $scriptText)
                .frame(minHeight: 150, maxHeight: 280)
                .font(.body)

            HStack {
                Text("\(scriptText.count) chars · \(previewChunks.count) chunk(s)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    showTextImporter = true
                } label: {
                    Label("Import .txt/.md", systemImage: "doc.text")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Clear") {
                    scriptText = ""
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(scriptText.isEmpty)
            }

            DisclosureGroup("Consistency, Chunking & Pacing") {
                Toggle("Cache Speaker Embedding Across Chunks", isOn: $studio.lockNarratorVoice)
                Toggle("Fixed Seed for Whole Job", isOn: $studio.useFixedSeed)
                if studio.useFixedSeed {
                    HStack {
                        Text("Seed")
                            .font(.caption)
                        TextField("42", text: $studio.seedText)
                            .keyboardType(.numberPad)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption.monospacedDigit())
                        Button("Random") {
                            studio.randomizeSeed()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                VStack(alignment: .leading) {
                    Text("Max chunk size: \(Int(maxChunkChars)) chars")
                        .font(.caption)
                    Slider(value: $maxChunkChars, in: 140...420, step: 20)
                }
                VStack(alignment: .leading) {
                    Text(String(format: "Sentence pause: %.2fs", sentencePause))
                        .font(.caption)
                    Slider(value: $sentencePause, in: 0.0...0.8, step: 0.05)
                }
                VStack(alignment: .leading) {
                    Text(String(format: "Paragraph pause: %.2fs", paragraphPause))
                        .font(.caption)
                    Slider(value: $paragraphPause, in: 0.1...1.5, step: 0.05)
                }
            }
            .font(.footnote)

            HStack {
                if studio.isGenerating {
                    Button(role: .destructive) {
                        studio.cancelGeneration()
                    } label: {
                        Label("Stop & Keep Partial", systemImage: "stop.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    Spacer()
                    ProgressView()
                } else {
                    Button {
                        startLongGeneration()
                    } label: {
                        Label("Generate Long Audio", systemImage: "waveform.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(scriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            if studio.isGenerating && studio.totalChunks > 0 {
                ProgressView(value: Double(studio.currentChunkIndex), total: Double(studio.totalChunks))
            }

            if !studio.statusMessage.isEmpty {
                Text(studio.statusMessage)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            if let err = studio.lastError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Long Text Script")
        } footer: {
            Text("Chunks are streamed directly into a `.wav` file in Documents/GeneratedAudio and GPU cache is cleared between chunks so multi-minute audio stays within 8 GB RAM.")
                .font(.footnote)
        }
    }

    private var playbackAndLibrarySection: some View {
        Section {
            if let activeURL = studio.activePlaybackURL {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Button {
                            try? studio.play(url: activeURL)
                        } label: {
                            Image(systemName: studio.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.title2)
                        }
                        .buttonStyle(.borderless)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(activeURL.lastPathComponent)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            Text("\(formatTime(studio.playbackTime)) / \(formatTime(studio.playbackDuration))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Stop") { studio.stopPlayback() }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                    Slider(
                        value: Binding(
                            get: { studio.playbackTime },
                            set: { studio.seek(to: $0) }
                        ),
                        in: 0...max(0.1, studio.playbackDuration)
                    )
                }
                .padding(.vertical, 4)
            }

            if studio.savedRecordings.isEmpty {
                Text("No generated audio files yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(studio.savedRecordings) { item in
                    HStack {
                        Button {
                            try? studio.play(url: item.url)
                        } label: {
                            HStack {
                                Image(systemName: studio.activePlaybackURL == item.url && studio.isPlaying ? "pause.circle" : "play.circle")
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.filename)
                                        .font(.callout)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text("\(formatTime(item.durationSeconds)) · \(formatSize(item.sizeBytes))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        ShareLink(item: item.url) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .onDelete { offsets in
                    let toDelete = offsets.compactMap { idx in
                        idx < studio.savedRecordings.count ? studio.savedRecordings[idx] : nil
                    }
                    for item in toDelete {
                        studio.deleteRecording(item)
                    }
                }
            }
        } header: {
            Text("Generated Audio Library (\(studio.savedRecordings.count))")
        }
    }

    // MARK: - Helpers

    private func startLongGeneration() {
        let voiceArg: String?
        let cloneProfile: VoiceCloneEngine.VoiceProfile?

        if studio.useCustomRepo {
            let trimmed = selectedPresetVoice.trimmingCharacters(in: .whitespacesAndNewlines)
            voiceArg = trimmed.isEmpty ? nil : trimmed
            cloneProfile = nil
        } else {
            switch studio.selectedOption.voiceMode {
            case .voiceDesignPrompt:
                voiceArg = voiceDesignPrompt
                cloneProfile = nil
            case .customVoiceWithStyle:
                let style = stylePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                voiceArg = style.isEmpty ? selectedPresetVoice : "\(selectedPresetVoice), \(style)"
                cloneProfile = nil
            case .presetList:
                voiceArg = selectedPresetVoice
                cloneProfile = nil
            case .optionalClone:
                voiceArg = nil
                cloneProfile = useClonedVoiceInLongAudio ? cloner.selectedProfile : nil
            }
        }

        studio.generateLongAudio(
            text: scriptText,
            title: scriptTitle,
            voiceArgument: voiceArg,
            language: selectedLanguage,
            cloneProfile: cloneProfile,
            maxChunkChars: Int(maxChunkChars),
            sentencePause: sentencePause,
            paragraphPause: paragraphPause
        )
    }

    private func syncDefaultVoiceForSelection() {
        switch studio.selectedOption.voiceMode {
        case .presetList(let list), .customVoiceWithStyle(let list):
            if let first = list.first {
                selectedPresetVoice = first
            }
        case .voiceDesignPrompt, .optionalClone:
            break
        }
    }

    private func importTextFile(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            scriptText = content
            if scriptTitle.isEmpty {
                scriptTitle = url.deletingPathExtension().lastPathComponent
            }
        } catch {
            studio.reportError("Could not read '\(url.lastPathComponent)': \(error.localizedDescription)")
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func formatSize(_ bytes: Int64) -> String {
        let mb = Double(bytes) / (1024.0 * 1024.0)
        return mb >= 1.0 ? String(format: "%.1f MB", mb) : String(format: "%.0f KB", Double(bytes) / 1024.0)
    }
}
