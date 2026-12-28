import SwiftUI
import UniformTypeIdentifiers

/// Standalone Navigation wrapper for Voice Cloning (e.g. when opened from Settings).
struct VoiceCloneView: View {
    var body: some View {
        VoiceCloneContentView()
            .navigationTitle("Voice Cloning")
            .navigationBarTitleDisplayMode(.inline)
    }
}

/// Core Voice Cloning form embedded both inside the dedicated **Audio** tab
/// (`AudioStudioView`) and in `VoiceCloneView`.
struct VoiceCloneContentView: View {
    @StateObject private var cloner = VoiceCloneEngine.shared

    @State private var newProfileName = ""
    @State private var newRefText = ""
    @State private var selectedLanguage = "English"
    @State private var synthesisText = "Hello! This voice was cloned completely offline on my iPad."
    @State private var showingImporter = false

    var body: some View {
        Form {
            modelSection
            referenceCaptureSection
            savedProfilesSection
            synthesisSection
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.audio],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    cloner.importReferenceAudio(
                        from: url,
                        profileName: newProfileName,
                        refText: newRefText,
                        language: selectedLanguage
                    )
                    newProfileName = ""
                    newRefText = ""
                }
            case .failure(let err):
                appLog("voice-clone: file import error — \(err.localizedDescription)", source: "tts")
            }
        }
    }

    // MARK: - Model Section

    private var modelSection: some View {
        Section {
            Toggle("Custom Hugging Face MLX Repo", isOn: $cloner.useCustomRepo)
                .onChange(of: cloner.useCustomRepo) { _, _ in
                    if cloner.loadState != .unloaded { cloner.unloadModel() }
                }

            if cloner.useCustomRepo {
                TextField("mlx-community/...", text: $cloner.customRepoId)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.callout.monospaced())
            } else {
                Picker("Cloning Model", selection: $cloner.selectedModelId) {
                    ForEach(VoiceCloneEngine.catalog) { option in
                        let cached = MLXDailyTTSEngine.isCached(repoId: option.repoId) ? " ✓" : " ⬇"
                        Text("\(option.title) (\(option.approxSizeLabel))\(cached)").tag(option.id)
                    }
                }
                .onChange(of: cloner.selectedModelId) { _, _ in
                    if cloner.loadState != .unloaded {
                        cloner.unloadModel()
                    }
                }

                Text(cloner.selectedModelOption.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            switch cloner.loadState {
            case .unloaded:
                Button {
                    Task { await cloner.loadSelectedModel() }
                } label: {
                    Label("Download / Load Model", systemImage: "arrow.down.circle")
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
                    cloner.unloadModel()
                }
                .font(.footnote)
            case .failed(let msg):
                Text(msg).font(.caption).foregroundStyle(.red)
                Button("Retry Load") {
                    Task { await cloner.loadSelectedModel() }
                }
            }

            HStack {
                Button("Delete Selected Cache", role: .destructive) {
                    cloner.deleteSelectedModelCache()
                }
                .font(.footnote)
                Spacer()
                Button("Clear All Audio Cache", role: .destructive) {
                    cloner.clearDownloadedModelCache()
                }
                .font(.footnote)
            }
        } header: {
            Text("On-Device Voice Cloning Engine (MLX)")
        } footer: {
            Text("Recommended for strong likeness on 8 GB iPad: OmniVoice bf16 (1.56 GB, unquantized, 600+ langs), Qwen3-TTS 1.7B Base 6-bit/8-bit (2.6–3.0 GB), VoxCPM2 8-bit 48 kHz (3.1 GB), or Chatterbox Full fp16 (2.5 GB). Unload LLM first for 3 GB models.")
                .font(.footnote)
        }
    }

    // MARK: - Capture / Import Reference Clip

    private var referenceCaptureSection: some View {
        Section {
            TextField("Voice profile name (e.g. My Voice)", text: $newProfileName)
            TextField("Exact transcript of reference clip (strongly improves cloning likeness)", text: $newRefText, axis: .vertical)
                .lineLimit(2...4)

            HStack(spacing: 12) {
                if cloner.isRecording {
                    Button(role: .destructive) {
                        cloner.stopRecording(
                            profileName: newProfileName,
                            refText: newRefText,
                            language: selectedLanguage
                        )
                        newProfileName = ""
                        newRefText = ""
                    } label: {
                        Label(String(format: "Stop (%.1fs)", cloner.recordingSeconds), systemImage: "stop.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button {
                        Task { await cloner.startRecording() }
                    } label: {
                        Label("Record Sample", systemImage: "mic.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }

                Spacer()

                Button {
                    showingImporter = true
                } label: {
                    Label("Import Audio", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .disabled(cloner.isRecording)
            }
        } header: {
            Text("1. Reference Voice Sample (5–10 seconds)")
        } footer: {
            Text("Speak clearly in a quiet room for 5–10 seconds, or import a clean .wav/.m4a/.mp3 clip. Clone only voices you have permission to use.")
                .font(.footnote)
        }
    }

    // MARK: - Saved Profiles

    private var savedProfilesSection: some View {
        Section {
            if cloner.profiles.isEmpty {
                Text("No saved voice profiles yet. Record or import a reference sample above.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(cloner.profiles) { profile in
                    HStack {
                        Button {
                            cloner.selectedProfileId = profile.id
                        } label: {
                            HStack {
                                Image(systemName: cloner.selectedProfileId == profile.id ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(cloner.selectedProfileId == profile.id ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(profile.name)
                                        .foregroundStyle(.primary)
                                    Text(String(format: "%.1fs · %@", profile.durationSeconds, profile.refText.isEmpty ? "No transcript" : profile.refText))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        Button {
                            try? cloner.playAudioFile(at: cloner.clipURL(for: profile))
                        } label: {
                            Image(systemName: "play.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .onDelete { offsets in
                    let toDelete = offsets.compactMap { idx in
                        idx < cloner.profiles.count ? cloner.profiles[idx] : nil
                    }
                    for profile in toDelete {
                        cloner.deleteProfile(profile)
                    }
                }

                if let selected = cloner.selectedProfile {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Selected Profile Transcript (ICL Cloning)")
                            .font(.caption.weight(.semibold))
                        TextField(
                            "Type the exact words spoken in '\(selected.name)'…",
                            text: Binding(
                                get: { cloner.selectedProfile?.refText ?? "" },
                                set: { updatedText in
                                    if var p = cloner.selectedProfile {
                                        p.refText = updatedText
                                        cloner.updateProfile(p)
                                    }
                                }
                            ),
                            axis: .vertical
                        )
                        .lineLimit(2...4)
                        .font(.callout)
                        Text("Tip: OmniVoice, Qwen3-TTS 1.7B, VoxCPM2, and Spark-TTS achieve dramatically higher voice likeness when the exact transcript of your 6–12s reference clip is filled in.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }
        } header: {
            Text("2. Saved Voice Profiles (\(cloner.profiles.count))")
        }
    }

    // MARK: - Synthesis Section

    private var synthesisSection: some View {
        Section {
            if cloner.selectedModelOption.supportsMultilingual || cloner.useCustomRepo {
                Picker("Target Language", selection: $selectedLanguage) {
                    ForEach(VoiceCloneEngine.supportedLanguages, id: \.self) { lang in
                        Text(lang).tag(lang)
                    }
                }
            }

            TextField("Text to speak in cloned voice…", text: $synthesisText, axis: .vertical)
                .lineLimit(2...6)

            HStack {
                if cloner.isGenerating {
                    Button(role: .destructive) {
                        cloner.cancelGeneration()
                    } label: {
                        Label("Cancel", systemImage: "xmark.circle")
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    ProgressView()
                } else {
                    Button {
                        cloner.synthesizeClonedSpeech(text: synthesisText, language: selectedLanguage)
                    } label: {
                        Label("Generate Cloned Speech", systemImage: "waveform.and.mic")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(cloner.selectedProfile == nil || synthesisText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Spacer()

                    if cloner.isPlaying {
                        Button("Stop") { cloner.stopPlayback() }
                            .buttonStyle(.bordered)
                    }
                }
            }

            if !cloner.lastStatus.isEmpty {
                Text(cloner.lastStatus)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            if let err = cloner.lastError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let outURL = cloner.lastOutputURL {
                HStack {
                    Button {
                        try? cloner.playAudioFile(at: outURL)
                    } label: {
                        Label("Replay Cloned Audio", systemImage: "play.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    ShareLink(item: outURL) {
                        Label("Export WAV", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        } header: {
            Text("3. Synthesize Cloned Speech")
        }
    }
}
