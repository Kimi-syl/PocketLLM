import SwiftUI
import UniformTypeIdentifiers

/// A repository chosen in the browser, carrying the format alongside it so the
/// file list knows what to request — and whether one file or the whole folder is
/// the thing to download.
struct RepoSelection: Hashable {
    let repoId: String
    let kind: ModelStore.Kind
}

/// A folder or file in a repository, rebuilt from the flat recursive listing so
/// the browser can offer folders as well as individual files.
private struct RepoNode: Identifiable, Hashable {
    let name: String
    let path: String
    let isDirectory: Bool
    let size: Int
    var children: [RepoNode]

    var id: String { path }

    /// OutlineGroup stops drawing a chevron on `nil`; an empty array still gets one.
    var childNodes: [RepoNode]? { children.isEmpty ? nil : children }

    /// Every file under this node, itself included. Folder checkboxes act on it.
    var filePaths: [String] {
        isDirectory ? children.flatMap(\.filePaths) : [path]
    }
}

/// Builds the hierarchy in one pass over the flat paths.
private enum RepoTree {

    private final class Builder {
        let name: String
        let path: String
        var file: HuggingFaceClient.FileEntry?
        var children: [String: Builder] = [:]

        init(name: String, path: String) {
            self.name = name
            self.path = path
        }

        /// Folders first, then files, both by name — the order a file manager uses.
        func nodes() -> [RepoNode] {
            children.values
                .map { child in
                    if let file = child.file, child.children.isEmpty {
                        return RepoNode(
                            name: child.name, path: child.path, isDirectory: false,
                            size: file.realSize, children: [])
                    }
                    let kids = child.nodes()
                    return RepoNode(
                        name: child.name, path: child.path, isDirectory: true,
                        size: 0, children: kids)
                }
                .sorted { lhs, rhs in
                    if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
        }
    }

    static func build(from files: [HuggingFaceClient.FileEntry]) -> [RepoNode] {
        let root = Builder(name: "", path: "")
        for file in files {
            let parts = file.path.split(separator: "/").map(String.init)
            guard let leaf = parts.last else { continue }
            var cursor = root
            for segment in parts.dropLast() {
                let path = cursor.path.isEmpty ? segment : cursor.path + "/" + segment
                if let next = cursor.children[segment] {
                    cursor = next
                } else {
                    let next = Builder(name: segment, path: path)
                    cursor.children[segment] = next
                    cursor = next
                }
            }
            let path = cursor.path.isEmpty ? leaf : cursor.path + "/" + leaf
            let node = Builder(name: leaf, path: path)
            node.file = file
            cursor.children[leaf] = node
        }
        return root.nodes()
    }
}

/// The model library: what is installed, what is in flight, and the Hugging Face
/// browser that fills it.
struct ModelsView: View {
    @EnvironmentObject var store: ModelStore
    @EnvironmentObject var settings: AppSettings
    @ObservedObject private var local = LocalEngine.shared
    @State private var query = ""
    @State private var kind: ModelStore.Kind = .gguf
    @State private var showImporter = false
    @State private var includeDFlash = true

    var body: some View {
        NavigationStack {
            List {
                if kind == .gguf { recommendedQwen4Section }
                if kind == .image { bundlesSection }
                installedSection
                if !store.downloads.isEmpty {
                    downloadsSection
                }
                searchSection
            }
            .navigationTitle("Models")
            .navigationDestination(for: RepoSelection.self) { selection in
                RepoFilesView(selection: selection)
            }
            .refreshable { store.refresh() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Import") { showImporter = true }
                }
            }
            // .folder alongside .data: an MLX model is a directory of weights,
            // config and tokenizer files, and a picker limited to .data cannot
            // return one.
            //
            // This is the single-selection overload, which delivers
            // Result<URL, Error>. It must not be replaced by the
            // allowsMultipleSelection: false form of the other overload: that
            // one delivers Result<[URL], Error> regardless of the flag's value,
            // so binding a bare URL from it does not compile.
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.folder, .data]
            ) { result in
                guard case .success(let url) = result else { return }
                Task {
                    if let reason = await store.importModel(from: url) {
                        store.notice = "import refused: \(reason)"
                    }
                }
            }
        }
    }

    private var recommendedQwen4Section: some View {
        let installedURL = store.optimisedQwen4URL
        let continuation = installedURL.flatMap { ModelStore.qwen4Continuation(for: $0) }
        let compact = continuation.map { $0.pathExtension != "gguf" } ?? false
        let packedShard1 = installedURL.map {
            $0.pathExtension.lowercased() == "pmoe"
                || FileManager.default.fileExists(atPath: $0.deletingPathExtension().appendingPathExtension("pmoe").path)
        } ?? false
        let compactSizeLabel: String = {
            switch continuation?.pathExtension {
            case "ple1": return "13.71"
            case "ple3": return "19.79"
            default: return "17.23"
            }
        }()
        let hasDFlash = store.isOptimisedQwen4DFlashInstalled
        let active = store.optimisedQwen4Downloads
        let isDownloading = !active.isEmpty
        let avgProgress = active.isEmpty ? 0 : active.map(\.progress).reduce(0, +) / Double(active.count)

        return Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Qwen4-35B-A3B · Optimised")
                            .font(.headline)
                        Text(compact
                             ? "PocketMoE text only\(packedShard1 ? " · Packed .pmoe" : "") · \(compactSizeLabel) GB · Compact PLE (\(continuation?.pathExtension ?? "ple"))"
                             : (packedShard1
                                ? "UD-IQ1_M (Packed .pmoe + shard 2 · 22.35 GB) + optional DFlash2 Q8_0 (431 MB)"
                                : "UD-IQ1_M (2 shards · 22.35 GB) + optional DFlash2 Q8_0 (431 MB)"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if installedURL != nil {
                        Label(hasDFlash ? "Ready" : "Installed", systemImage: "checkmark.seal.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                }

                Toggle("Include DFlash2 speculative drafter (+431 MB)", isOn: $includeDFlash)
                    .font(.caption)

                if isDownloading {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: avgProgress)
                        Text("Downloading \(active.count) file(s) · \(Int(avgProgress * 100))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else if let url = installedURL {
                    HStack(spacing: 10) {
                        Button {
                            settings.applyQwen4iPadSafePreset()
                            local.load(
                                url: url,
                                contextSize: Int32(settings.contextSize),
                                threads: settings.threads,
                                gpuLayers: settings.gpuOffload ? LocalEngine.allLayers : 0,
                                kvCacheType: Int32(settings.kvCacheType)
                            )
                        } label: {
                            Label("Load Optimised Qwen4", systemImage: "bolt.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        if includeDFlash && !hasDFlash {
                            Button("Add DFlash2") {
                                store.downloadOptimisedQwen4(includeDFlash: true)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                } else {
                    Button {
                        store.downloadOptimisedQwen4(includeDFlash: includeDFlash)
                    } label: {
                        Label("1-Click Download Qwen4 + M2 Preset", systemImage: "arrow.down.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("Recommended for iPad Air M2")
        } footer: {
            Text(compact
                ? "Using the compact embedding file with shard 1. This requires the standalone text engine. Restore the original second GGUF to use the original IQ4_NL embeddings."
                : "Downloads the two UD-IQ1_M shards and optional DFlash2 drafter from unsloth/Qwen4-35B-A3B-GGUF. The 96k preset sets the context limit.")
                .font(.footnote)
        }
    }

    private var bundlesSection: some View {
        Group {
        Section {
            if store.bundles.isEmpty && store.incomplete.isEmpty {
                Text("No image models yet. Pick Image below; a download that comes with its text encoder and VAE is matched automatically when the last file lands.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(store.bundles) { bundle in
                VStack(alignment: .leading, spacing: 3) {
                    Text(bundle.name).font(.body).lineLimit(2)
                    Text(bundle.companionSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        Text(humanReadableBytes(Int(bundle.size)))
                        if store.appliedBundleId == bundle.id {
                            Label("已自動配置", systemImage: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
                .onTapGesture { store.apply(bundle) }
                .swipeActions {
                    Button(role: .destructive) {
                        store.delete(bundle)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        } header: {
            Text("Image models")
        } footer: {
            Text("Tap a bundle to point every image-engine slot at its files. Matching is by filename: a main model plus a text encoder and a VAE, or a single all-in-one checkpoint.")
                .font(.footnote)
        }
        if !store.incomplete.isEmpty {
            Section {
                ForEach(store.incomplete) { bundle in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(bundle.name).font(.body).lineLimit(2)
                        Text(bundle.problem ?? ("缺少 " + ModelAudit.missingParts(in: bundle)
                            .map(\.label).joined(separator: "、")))
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text(humanReadableBytes(Int(bundle.size)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            store.delete(bundle)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            } header: {
                Text("Image models · 不完整")
            } footer: {
                Text("這些 repo 只下載了擴散模型本身。回到該 repo 補齊缺少的檔案，齊了會自動移到上面並配置給引擎。")
                    .font(.footnote)
            }
        }
        }
    }

    private var installedSection: some View {
        Section {
            if store.installed.isEmpty {
                Text("No models yet. Search Hugging Face below, or import a file from the Chat tab.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(store.installed) { model in
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.name).font(.body).lineLimit(2)
                    Text("\(model.kind.rawValue.uppercased()) · \(humanReadableBytes(Int(model.size)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .swipeActions {
                    Button(role: .destructive) {
                        store.delete(model)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        } header: {
            Text("Installed")
        } footer: {
            Text("Import takes a .gguf file or an MLX model folder already on this device; both are copied into the app's own library so they load after a relaunch.")
                .font(.footnote)
        }
    }

    private var downloadsSection: some View {
        Section {
            ForEach(store.downloads) { download in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(download.label).font(.callout).lineLimit(1)
                        Spacer()
                        if download.failure == nil {
                            Text("\(Int(download.progress * 100))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    ProgressView(value: download.progress)
                    if let failure = download.failure {
                        Text(failure).font(.caption).foregroundStyle(.red).lineLimit(2)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Downloading")
        }
    }

    private var searchSection: some View {
        Section {
            Picker("Format", selection: $kind) {
                ForEach(ModelStore.Kind.allCases, id: \.self) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.segmented)

            // The default search asks for text-generation and image-text-to-text
            // together, since both loaders handle text and vision models. This
            // narrows the result set rather than being a third format.
            if kind != .image {
                Toggle("Only vision models", isOn: $store.visionOnly)
                    .font(.footnote)
            }

            Picker("Sort by", selection: sortBinding) {
                ForEach(HuggingFaceClient.Sort.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.menu)

            HStack {
                TextField(placeholder, text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { runSearch() }
                if store.isSearching {
                    ProgressView()
                } else {
                    Button("Search") { runSearch() }
                }
            }

            ForEach(store.results) { result in
                NavigationLink(value: RepoSelection(repoId: result.repoId, kind: kind)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(result.repoId).font(.body).lineLimit(2)
                        Text("\(result.downloads ?? 0) downloads · \(result.likes ?? 0) likes")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let notice = store.notice {
                Text(notice).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
            }
        } header: {
            Text("Hugging Face")
        }
    }

    /// The ordering persists in AppSettings as a raw string, so the settings file
    /// never has to know a view-owned type; the bridge lives here instead.
    private var sortBinding: Binding<HuggingFaceClient.Sort> {
        Binding(
            get: { HuggingFaceClient.Sort(rawValue: settings.searchSort) ?? .relevance },
            set: { settings.searchSort = $0.rawValue }
        )
    }

    private var placeholder: String {
        switch kind {
        case .gguf: return "Search GGUF models"
        case .mlx: return "Search MLX models"
        case .image: return "Search image models"
        }
    }

    private func runSearch() {
        store.search(query, kind: kind,
                     sort: HuggingFaceClient.Sort(rawValue: settings.searchSort) ?? .relevance)
    }
}

/// The repository's tree, with a checkbox per folder and per file. The unit is
/// the file: checking a folder checks everything under it. Downloads keep their
/// repository paths inside `Models/<repo>/`, so a bundle folder ends up shaped
/// like the repo it came from.
struct RepoFilesView: View {
    let selection: RepoSelection
    @EnvironmentObject var store: ModelStore
    @State private var files: [HuggingFaceClient.FileEntry] = []
    @State private var roots: [RepoNode] = []
    @State private var selected: Set<String> = []
    @State private var failure: String?
    @State private var isLoading = true
    @State private var audit: RepoAudit?

    private var repoId: String { selection.repoId }

    var body: some View {
        List {
            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, alignment: .center)
                    .listRowSeparator(.hidden)
            }
            if let failure {
                Text(failure).font(.footnote).foregroundStyle(.red)
            }
            if let audit, !audit.missing(in: selected).isEmpty {
                splitWarning(audit)
            }
            if !files.isEmpty {
                selectionBar
            }
            OutlineGroup(roots, children: \.childNodes) { node in
                row(node)
            }
            if !isLoading && files.isEmpty && failure == nil {
                Text("No files of the selected format in this repository.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle(repoId)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    /// A diffusion repo that ships its parts separately: the download is only
    /// useful when the text encoder and the VAE come along too, so say that
    /// before several gigabytes are queued rather than after a failed load.
    private func splitWarning(_ audit: RepoAudit) -> some View {
        let missing = audit.missing(in: selected)
        return Section {
            Text("這個 repo 是分開包裝的：還需要 "
                + missing.map(\.label).joined(separator: "、"))
                .font(.footnote)
                .foregroundStyle(.orange)
            ForEach(audit.links) { link in
                Link(destination: link.url) {
                    Label(link.title, systemImage: "arrow.up.right.square")
                        .font(.callout)
                }
            }
        } footer: {
            Text("缺的檔案不在這裡時，點上面的連結到對應頁面下載；所有檔案到齊後會自動配置給圖片引擎。")
                .font(.footnote)
        }
    }

    private var selectionBar: some View {
        Section {
            HStack {
                Button("Select all") { selected = Set(files.map(\.path)) }
                Spacer()
                Button("Clear") { selected.removeAll() }
                Spacer()
                Button("Download \(selected.count)") { download() }
                    .disabled(selected.isEmpty)
            }
            .font(.callout)
            .buttonStyle(.borderless)
        } footer: {
            Text("Files land in Models/\(ModelStore.repoFolderName(repoId))/ keeping the repository's folders. When the last file of the repository arrives, a matching model appears under Image models.")
                .font(.footnote)
        }
    }

    /// One request for the whole tree, then the same format filter the flat
    /// listing used, so the tree only offers what the loader can take.
    @MainActor
    private func load() async {
        isLoading = true
        failure = nil
        do {
            let all = try await store.tree(repoId: repoId)
            // The README is fetched after the listing: it is small, and asking
            // for both at once would put a non-Sendable store into two child
            // tasks for no real gain.
            let readme = await store.readme(repoId: repoId)
            audit = ModelAudit.audit(files: all, readme: readme, kind: selection.kind)
            let accepted = all.filter { selection.kind.accepts(path: $0.path) }
            files = accepted
            roots = RepoTree.build(from: accepted)
            // Nothing preselected: a GGUF repo holds every quantisation, and
            // selecting them all by default would queue several gigabytes.
            selected = []
            if accepted.isEmpty && !all.isEmpty {
                failure = "Every file here is outside the \(selection.kind.label) filter."
            }
        } catch {
            failure = error.localizedDescription
        }
        isLoading = false
    }

    private func download() {
        store.download(repoId: repoId, paths: selected.sorted(), kind: selection.kind)
    }

    private func row(_ node: RepoNode) -> some View {
        let mark = symbol(for: node)
        return HStack(spacing: 10) {
            Image(systemName: node.isDirectory ? "folder" : "doc")
                .foregroundStyle(node.isDirectory ? Color.accentColor : Color.secondary)
            Text(node.name).font(.callout).lineLimit(1)
            Spacer()
            if !node.isDirectory {
                Text(humanReadableBytes(node.size))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let state = store.downloadState(
                    id: ModelStore.downloadId(repoId: repoId, path: node.path))
                {
                    Text("\(Int((state.progress) * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(state.failure == nil ? Color.secondary : Color.red)
                }
            }
            Button {
                toggle(node)
            } label: {
                Image(systemName: mark)
                    .foregroundStyle(mark == "circle" ? Color.secondary : Color.accentColor)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 2)
    }

    private func toggle(_ node: RepoNode) {
        let paths = node.filePaths
        if paths.allSatisfy({ selected.contains($0) }) {
            selected.subtract(paths)
        } else {
            selected.formUnion(paths)
        }
    }

    /// Checked, unchecked, or partly checked for a folder with only some of its
    /// files selected.
    private func symbol(for node: RepoNode) -> String {
        let paths = node.filePaths
        let count = paths.filter { selected.contains($0) }.count
        if count == 0 { return "circle" }
        return count == paths.count ? "checkmark.circle.fill" : "minus.circle.fill"
    }
}
