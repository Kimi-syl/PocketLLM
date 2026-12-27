import CryptoKit
import Foundation

/// Anonymous OCI / Docker Registry HTTP API v2 image puller producing
/// `.docker.tar` rootfs archives compatible with `Kimi-syl/Kernarium`'s
/// `/init` boot contract (`manifest.json`, raw gzipped layer tarballs, and
/// `kernarium/layers.list`).
///
/// Designed for tiny arm64 Linux environments (`alpine:latest` ~3.5 MB,
/// `busybox:musl` ~1.2 MB, `python:3.12-alpine` ~18 MB) so the AI agent can
/// pull and boot a real Linux 6.18 container straight on iPadOS.
enum KernariumDockerPull {

    struct ImageRef: Equatable, Sendable {
        let registryHost: String
        let repository: String
        let tag: String
        let fileStem: String

        static func parse(_ rawInput: String) throws -> ImageRef {
            var token = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
            for prefix in ["docker pull ", "docker run ", "podman pull "] {
                if token.lowercased().hasPrefix(prefix) {
                    token = String(token.dropFirst(prefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            // Take the last non-flag token if flags were pasted.
            if let last = token.split(whereSeparator: \.isWhitespace).last(where: { !$0.hasPrefix("-") }) {
                token = String(last)
            }
            guard !token.isEmpty else {
                throw PullError.invalidReference("Empty image reference")
            }

            let tagParts = token.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let namePart = String(tagParts[0])
            let tag = tagParts.count > 1 && !tagParts[1].isEmpty ? String(tagParts[1]) : "latest"

            let slashParts = namePart.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            let registryHost: String
            let repository: String
            if slashParts.count == 2 && (slashParts[0].contains(".") || slashParts[0].contains(":") || slashParts[0] == "localhost") {
                registryHost = String(slashParts[0])
                repository = String(slashParts[1])
            } else {
                registryHost = "registry-1.docker.io"
                repository = namePart.contains("/") ? namePart : "library/\(namePart)"
            }

            let allowedHost = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-:"))
            let allowedRepo = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-"))
            let allowedTag = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
            guard !registryHost.isEmpty,
                  registryHost.unicodeScalars.allSatisfy({ allowedHost.contains($0) }),
                  !repository.isEmpty,
                  !repository.contains(".."),
                  repository.unicodeScalars.allSatisfy({ allowedRepo.contains($0) }),
                  tag.unicodeScalars.allSatisfy({ allowedTag.contains($0) }) else {
                throw PullError.invalidReference("Unsupported characters in '\(rawInput)'")
            }

            let rawStem = "\(repository)-\(tag)"
            let stem = rawStem.unicodeScalars.map { scalar -> Character in
                if CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "-" || scalar == "_" {
                    return Character(scalar)
                }
                return "-"
            }
            return ImageRef(
                registryHost: registryHost,
                repository: repository,
                tag: tag,
                fileStem: String(stem)
            )
        }
    }

    enum PullError: LocalizedError {
        case invalidReference(String)
        case httpError(Int, String)
        case unsupportedArchitecture(String)
        case corruptManifest(String)

        var errorDescription: String? {
            switch self {
            case .invalidReference(let s): return "Invalid image reference: \(s)"
            case .httpError(let code, let msg): return "Registry HTTP \(code): \(msg)"
            case .unsupportedArchitecture(let s): return s
            case .corruptManifest(let s): return "Corrupt OCI manifest: \(s)"
            }
        }
    }

    /// Preset tiny arm64 Linux images suitable for iPad AI agent workloads.
    static let presets: [(label: String, ref: String, note: String)] = [
        ("Alpine Linux (3.5 MB)", "alpine:latest", "Lightweight ash, apk, curl/python installable"),
        ("Python 3.12 Alpine (~18 MB)", "python:3.12-alpine", "Ready-to-run Python 3.12 + pip + Linux shell"),
        ("BusyBox musl (~1.2 MB)", "busybox:musl", "Ultra-minimal static POSIX utilities"),
    ]

    /// Pulls a `linux/arm64` OCI image and writes `<stem>.docker.tar` into
    /// `destinationDir`, reporting progress via `onProgress`.
    static func pull(
        reference rawRef: String,
        into destinationDir: URL,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        let ref = try ImageRef.parse(rawRef)
        try FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        onProgress("Resolving \(ref.repository):\(ref.tag) (linux/arm64)…")
        guard let manifestURL = URL(string: "https://\(ref.registryHost)/v2/\(ref.repository)/manifests/\(ref.tag)") else {
            throw PullError.invalidReference("Could not construct manifest URL")
        }
        let accept = [
            "application/vnd.oci.image.index.v1+json",
            "application/vnd.docker.distribution.manifest.list.v2+json",
            "application/vnd.oci.image.manifest.v1+json",
            "application/vnd.docker.distribution.manifest.v2+json",
        ].joined(separator: ", ")

        let (topData, token) = try await fetchWithAuth(url: manifestURL, accept: accept, cachedToken: nil)
        guard let topJSON = try JSONSerialization.jsonObject(with: topData) as? [String: Any] else {
            throw PullError.corruptManifest("Top-level manifest is not JSON")
        }

        let imageManifest: [String: Any]
        if let manifests = topJSON["manifests"] as? [[String: Any]] {
            guard let arm64 = manifests.first(where: { item in
                guard let platform = item["platform"] as? [String: Any],
                      let os = platform["os"] as? String,
                      let arch = platform["architecture"] as? String else { return false }
                return os == "linux" && arch == "arm64"
            }), let digest = arm64["digest"] as? String else {
                throw PullError.unsupportedArchitecture("No linux/arm64 variant found for \(rawRef)")
            }
            guard let childURL = URL(string: "https://\(ref.registryHost)/v2/\(ref.repository)/manifests/\(digest)") else {
                throw PullError.corruptManifest("Invalid child manifest digest")
            }
            let (childData, _) = try await fetchWithAuth(url: childURL, accept: accept, cachedToken: token)
            guard let childJSON = try JSONSerialization.jsonObject(with: childData) as? [String: Any] else {
                throw PullError.corruptManifest("Child manifest is not JSON")
            }
            imageManifest = childJSON
        } else {
            imageManifest = topJSON
        }

        guard let configDict = imageManifest["config"] as? [String: Any],
              let configDigest = configDict["digest"] as? String,
              let layers = imageManifest["layers"] as? [[String: Any]],
              !layers.isEmpty else {
            throw PullError.corruptManifest("Missing config or layers in manifest")
        }

        onProgress("Downloading image config…")
        guard let configURL = URL(string: "https://\(ref.registryHost)/v2/\(ref.repository)/blobs/\(configDigest)") else {
            throw PullError.corruptManifest("Invalid config digest")
        }
        let (configData, _) = try await fetchWithAuth(url: configURL, accept: "*/*", cachedToken: token)
        let configFilename = configDigest.replacingOccurrences(of: ":", with: "_") + ".json"

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pmoe-docker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        var layerPaths: [String] = []
        var layerListLines: [String] = []
        var downloadedFiles: [(tarPath: String, fileURL: URL)] = []

        for (idx, layer) in layers.enumerated() {
            guard let digest = layer["digest"] as? String else { continue }
            let mediaType = (layer["mediaType"] as? String) ?? ""
            let isGzip = mediaType.contains("gzip") || mediaType.hasSuffix("+gzip")
            let fmt = isGzip ? "gz" : "none"
            let sizeBytes = (layer["size"] as? NSNumber)?.int64Value ?? 0
            let sizeMB = Double(sizeBytes) / (1024 * 1024)
            onProgress(String(format: "Downloading layer %d/%d (%.1f MB)…", idx + 1, layers.count, sizeMB))

            guard let blobURL = URL(string: "https://\(ref.registryHost)/v2/\(ref.repository)/blobs/\(digest)") else {
                throw PullError.corruptManifest("Invalid layer digest")
            }
            let localBlob = stagingDir.appendingPathComponent("layer_\(idx).tar")
            try await downloadBlob(url: blobURL, to: localBlob, expectedDigest: digest, token: token)

            let relPath = "\(idx)/layer.tar"
            layerPaths.append(relPath)
            layerListLines.append("\(relPath) \(fmt)")
            downloadedFiles.append((relPath, localBlob))
        }

        // Write Kernarium-compatible docker-save tar archive:
        // manifest.json, <config>.json, kernarium/layers.list, and <i>/layer.tar
        onProgress("Assembling Kernarium .docker.tar archive…")
        let manifestPayload: [[String: Any]] = [[
            "Config": configFilename,
            "RepoTags": ["\(ref.repository):\(ref.tag)"],
            "Layers": layerPaths,
        ]]
        let manifestJSON = try JSONSerialization.data(withJSONObject: manifestPayload, options: [.prettyPrinted])
        let layersListData = Data((layerListLines.joined(separator: "\n") + "\n").utf8)

        let outURL = destinationDir.appendingPathComponent("\(ref.fileStem).docker.tar")
        let tmpOut = destinationDir.appendingPathComponent(".\(ref.fileStem).docker.tar.tmp")
        try? FileManager.default.removeItem(at: tmpOut)
        FileManager.default.createFile(atPath: tmpOut.path, contents: nil)
        let writer = try FileHandle(forWritingTo: tmpOut)
        defer { try? writer.close() }

        try writeTarEntry(name: "manifest.json", data: manifestJSON, to: writer)
        try writeTarEntry(name: configFilename, data: configData, to: writer)
        try writeTarEntry(name: "kernarium/layers.list", data: layersListData, to: writer)
        for item in downloadedFiles {
            try writeTarFileEntry(name: item.tarPath, fileURL: item.fileURL, to: writer)
        }
        // POSIX tar end-of-archive marker (two 512-byte zero blocks).
        try writer.write(contentsOf: Data(count: 1024))
        try writer.synchronize()
        try writer.close()

        try? FileManager.default.removeItem(at: outURL)
        try FileManager.default.moveItem(at: tmpOut, to: outURL)
        onProgress("Ready: \(outURL.lastPathComponent)")
        return outURL
    }

    // MARK: - Registry Auth & Streaming

    private static func fetchWithAuth(
        url: URL,
        accept: String,
        cachedToken: String?
    ) async throws -> (Data, String?) {
        var req = URLRequest(url: url)
        req.setValue(accept, forHTTPHeaderField: "Accept")
        if let cachedToken {
            req.setValue("Bearer \(cachedToken)", forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw PullError.httpError(0, "Non-HTTP response")
        }
        if http.statusCode == 401,
           let challenge = http.value(forHTTPHeaderField: "WWW-Authenticate") {
            let newToken = try await fetchBearerToken(challenge: challenge)
            var authed = req
            authed.setValue("Bearer \(newToken)", forHTTPHeaderField: "Authorization")
            let (d2, r2) = try await URLSession.shared.data(for: authed)
            guard let h2 = r2 as? HTTPURLResponse, (200..<300).contains(h2.statusCode) else {
                let code = (r2 as? HTTPURLResponse)?.statusCode ?? 0
                throw PullError.httpError(code, "Authenticated manifest fetch failed")
            }
            return (d2, newToken)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PullError.httpError(http.statusCode, "Manifest fetch failed")
        }
        return (data, cachedToken)
    }

    private static func fetchBearerToken(challenge: String) async throws -> String {
        func extract(_ key: String) -> String? {
            let pattern = "\(key)=\"([^\"]+)\""
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: challenge, range: NSRange(location: 0, length: (challenge as NSString).length)),
                  match.numberOfRanges > 1 else { return nil }
            return (challenge as NSString).substring(with: match.range(at: 1))
        }
        guard let realm = extract("realm"), var comps = URLComponents(string: realm) else {
            throw PullError.httpError(401, "Unsupported auth challenge")
        }
        var items = comps.queryItems ?? []
        if let service = extract("service") { items.append(URLQueryItem(name: "service", value: service)) }
        if let scope = extract("scope") { items.append(URLQueryItem(name: "scope", value: scope)) }
        comps.queryItems = items
        guard let tokenURL = comps.url else {
            throw PullError.httpError(401, "Invalid token URL")
        }
        let (data, resp) = try await URLSession.shared.data(from: tokenURL)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = (obj["token"] as? String) ?? (obj["access_token"] as? String) else {
            throw PullError.httpError(401, "Failed to obtain anonymous registry token")
        }
        return token
    }

    private static func downloadBlob(
        url: URL,
        to destination: URL,
        expectedDigest: String,
        token: String?
    ) async throws {
        try Task.checkCancellation()
        var req = URLRequest(url: url)
        if let token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (tmpURL, resp) = try await URLSession.shared.download(for: req)
        try Task.checkCancellation()
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            throw PullError.httpError(code, "Layer download failed")
        }
        // Stream SHA-256 verification when digest uses sha256:.
        if expectedDigest.hasPrefix("sha256:") {
            let expectedHex = String(expectedDigest.dropFirst("sha256:".count)).lowercased()
            let reader = try FileHandle(forReadingFrom: tmpURL)
            defer { try? reader.close() }
            var hasher = SHA256()
            while true {
                let chunk = try reader.read(upToCount: 256 * 1024) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            let actualHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard actualHex == expectedHex else {
                throw PullError.corruptManifest("Layer SHA-256 mismatch")
            }
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tmpURL, to: destination)
    }

    // MARK: - Minimal USTAR Writer

    private static func tarHeader(name: String, size: UInt64) -> Data {
        var header = Data(count: 512)
        func put(_ str: String, at offset: Int, maxLen: Int) {
            let bytes = Array(str.utf8.prefix(maxLen))
            header.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
        put(name, at: 0, maxLen: 100)
        put("0000644\0", at: 100, maxLen: 8)
        put("0000000\0", at: 108, maxLen: 8)
        put("0000000\0", at: 116, maxLen: 8)
        put(String(format: "%011llo\0", size), at: 124, maxLen: 12)
        put(String(format: "%011llo\0", UInt64(Date().timeIntervalSince1970)), at: 136, maxLen: 12)
        // Checksum field filled with spaces during computation.
        header.replaceSubrange(148..<156, with: Array(repeating: UInt8(0x20), count: 8))
        header[156] = UInt8(ascii: "0") // regular file
        put("ustar\0", at: 257, maxLen: 6)
        put("00", at: 263, maxLen: 2)

        var sum: UInt32 = 0
        for byte in header { sum += UInt32(byte) }
        put(String(format: "%06o\0 ", sum), at: 148, maxLen: 8)
        return header
    }

    private static func writeTarEntry(name: String, data: Data, to handle: FileHandle) throws {
        try handle.write(contentsOf: tarHeader(name: name, size: UInt64(data.count)))
        try handle.write(contentsOf: data)
        let rem = data.count % 512
        if rem != 0 {
            try handle.write(contentsOf: Data(count: 512 - rem))
        }
    }

    private static func writeTarFileEntry(name: String, fileURL: URL, to handle: FileHandle) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        try handle.write(contentsOf: tarHeader(name: name, size: size))
        let reader = try FileHandle(forReadingFrom: fileURL)
        defer { try? reader.close() }
        var written: UInt64 = 0
        while true {
            let chunk = try reader.read(upToCount: 256 * 1024) ?? Data()
            if chunk.isEmpty { break }
            try handle.write(contentsOf: chunk)
            written += UInt64(chunk.count)
        }
        let rem = Int(written % 512)
        if rem != 0 {
            try handle.write(contentsOf: Data(count: 512 - rem))
        }
    }
}
