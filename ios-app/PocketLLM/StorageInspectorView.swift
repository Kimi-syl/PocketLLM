import SwiftUI

/// Detailed on-device storage breakdown & safe cache cleaner opened from Settings.
struct StorageInspectorView: View {
    @StateObject private var inspector = StorageInspector.shared
    @State private var confirmCleanAll = false

    var body: some View {
        List {
            if let snap = inspector.snapshot {
                deviceOverviewSection(snap)
                cachesSection(snap)
                appDataSection(snap)
                if !snap.largestModels.isEmpty {
                    largestFilesSection(snap)
                }
            } else {
                Section {
                    HStack {
                        Text("Scanning PocketLLM storage…")
                        Spacer()
                        ProgressView()
                    }
                }
            }
        }
        .navigationTitle("Storage Inspector")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await inspector.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(inspector.isScanning || inspector.isCleaning)
            }
        }
        .task {
            await inspector.refresh()
        }
        .confirmationDialog(
            "Clean All Safe Caches?",
            isPresented: $confirmCleanAll,
            titleVisibility: .visible
        ) {
            Button("Clean Caches", role: .destructive) {
                Task { await inspector.cleanAllSafeCaches() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let snap = inspector.snapshot {
                Text("Frees up to \(StorageInspector.formatBytes(snap.totalCleanableCacheBytes)) of cached MLX audio weights, Hub caches, shader/temp files, and compiled Core ML caches. Installed GGUF/.pmoe models, saved voice profiles, and generated audio are kept untouched.")
            }
        }
    }

    private func deviceOverviewSection(_ snap: StorageInspector.Snapshot) -> some View {
        let used = max(0, snap.deviceTotalBytes - snap.deviceAvailableBytes)
        let usedFrac = snap.deviceTotalBytes > 0
            ? min(1.0, max(0.0, Double(used) / Double(snap.deviceTotalBytes)))
            : 0.0

        return Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Device Free Space")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(StorageInspector.formatBytes(snap.deviceAvailableBytes)) free")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(snap.deviceAvailableBytes < 5 * 1_000_000_000 ? Color.orange : Color.green)
                }
                if snap.deviceTotalBytes > 0 {
                    ProgressView(value: usedFrac)
                        .tint(usedFrac > 0.9 ? .red : (usedFrac > 0.75 ? .orange : .accentColor))
                    Text("\(StorageInspector.formatBytes(used)) used of \(StorageInspector.formatBytes(snap.deviceTotalBytes))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)

            LabeledContent("PocketLLM Total Footprint", value: StorageInspector.formatBytes(snap.totalAppBytes))
            LabeledContent("Cleanable Caches", value: StorageInspector.formatBytes(snap.totalCleanableCacheBytes))

            Button(role: .destructive) {
                confirmCleanAll = true
            } label: {
                HStack {
                    Label(
                        inspector.isCleaning
                            ? "Cleaning Caches…"
                            : "Clean All Safe Caches (\(StorageInspector.formatBytes(snap.totalCleanableCacheBytes)))",
                        systemImage: "trash"
                    )
                    Spacer()
                    if inspector.isCleaning {
                        ProgressView()
                    }
                }
            }
            .disabled(inspector.isCleaning || snap.totalCleanableCacheBytes == 0)

            if !inspector.lastActionMessage.isEmpty {
                Text(inspector.lastActionMessage)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Overview")
        }
    }

    private func cachesSection(_ snap: StorageInspector.Snapshot) -> some View {
        Section {
            ForEach(snap.cacheEntries) { entry in
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.bucket.rawValue)
                            .font(.subheadline.weight(.medium))
                        Text(entry.bucket.subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(StorageInspector.formatBytes(entry.bytes))
                            .font(.caption.monospacedDigit().weight(.semibold))
                        if entry.bytes > 0 {
                            Button("Clean", role: .destructive) {
                                Task { await inspector.clean(bucket: entry.bucket) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .disabled(inspector.isCleaning)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Cleanable Caches")
        } footer: {
            Text("Cleaning caches never removes downloaded models in Documents/Models, saved voice profiles, generated audio, or workspace files.")
                .font(.footnote)
        }
    }

    private func appDataSection(_ snap: StorageInspector.Snapshot) -> some View {
        Section {
            ForEach(snap.dataCategories) { cat in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cat.title)
                            .font(.subheadline)
                        Text("\(cat.subtitle) · \(cat.itemCount) file\(cat.itemCount == 1 ? "" : "s")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(StorageInspector.formatBytes(cat.bytes))
                        .font(.caption.monospacedDigit().weight(.semibold))
                }
            }
        } header: {
            Text("Installed Data")
        }
    }

    private func largestFilesSection(_ snap: StorageInspector.Snapshot) -> some View {
        Section {
            ForEach(snap.largestModels) { item in
                HStack {
                    Text(item.name)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(StorageInspector.formatBytes(item.bytes))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Largest Files in Documents/Models")
        } footer: {
            Text("Manage or delete installed models from the Models tab.")
                .font(.footnote)
        }
    }
}
