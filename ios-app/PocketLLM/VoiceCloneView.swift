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
            Picker("Cloning Model", selection: $cloner.selectedModelId) {
                ForEach(VoiceCloneEngine.catalog) { option in
                    Text("\(option.title) (\(option.approxSizeLabel))").tag(option.id)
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

            Button("Clear Cached Voice-Clone Weights", role: .destructive) {
                cloner.clearDownloadedModelCache()
            }
            .font(.footnote)
        } header: {
            Text("On-Device Voice Cloning Engine (MLX)")
        } footer: {
            Text("Runs locally on Apple Silicon GPU via MLX. Pocket-TTS (~229 MB) is fastest for English; Qwen3-TTS 0.6B (~1.6 GB) supports Chinese, English, Japanese, Korean, and European languages. Unload after cloning to free RAM for Qwen4-35B-A3B.")
                .font(.footnote)
        }
    }

    // MARK: - Capture / Import Reference Clip

    private var referenceCaptureSection: some View {
        Section {
            TextField("Voice profile name (e.g. My Voice)", text: $newProfileName)
            if cloner.selectedModelOption.prefersRefText {
                TextField("Transcript of reference clip (improves Qwen3-TTS cloning)", text: $newRefText, axis: .vertical)
                    .lineLimit(2...4)
            }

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
            }
        } header: {
            Text("2. Saved Voice Profiles (\(cloner.profiles.count))")
        }
    }

    // MARK: - Synthesis Section

    private var synthesisSection: some View {
        Section {
            if cloner.selectedModelOption.supportsMultilingual {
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
