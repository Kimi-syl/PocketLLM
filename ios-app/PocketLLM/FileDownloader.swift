import Foundation

enum DownloadError: LocalizedError {
    case vanished
    case insufficientSpace(required: Int64, available: Int64)
    case partSizeMismatch(part: Int, actual: Int64, expected: Int64)

    var errorDescription: String? {
        switch self {
        case .vanished:
            return "the transfer finished but the file could not be moved into place"
        case .insufficientSpace(let required, let available):
            let reqGB = Double(required) / 1_000_000_000.0
            let availGB = Double(available) / 1_000_000_000.0
            return String(
                format: "Not enough free space: needs %.2f GB (final + 1 temp part), only %.2f GB available.",
                reqGB, availGB
            )
        case .partSizeMismatch(let part, let actual, let expected):
            return "Part \(part + 1) size mismatch (\(actual) vs expected \(expected) bytes)"
        }
    }
}

/// Streams a file to disk with progress reporting.
///
/// Built on `URLSessionDownloadTask` rather than `URLSession.bytes`: the async
/// byte iterator hands over one byte at a time and cannot keep up with the
/// gigabyte-scale weights these downloads carry, while a download task writes to
/// a temporary file on URLSession's own queue.
///
/// Delegates fire on a background queue, so the progress and completion closures
/// are called off the main thread — callers that touch UI state must hop.
final class FileDownloader: NSObject, URLSessionDownloadDelegate {

    static let shared = FileDownloader()

    private struct JoinState: Codable {
        let nextPart: Int
        let stagedBytes: Int64
    }

    private final class Job {
        let destination: URL
        let onProgress: (Double) -> Void
        let onComplete: (Result<URL, Error>) -> Void
        var moved = false
        var moveError: Error?

        init(
            destination: URL,
            onProgress: @escaping (Double) -> Void,
            onComplete: @escaping (Result<URL, Error>) -> Void
        ) {
            self.destination = destination
            self.onProgress = onProgress
            self.onComplete = onComplete
        }
    }

    private var jobs: [Int: Job] = [:]
    private let lock = NSLock()

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        // A 2 GB weight file over a poor mobile link legitimately takes hours;
        // the default seven-day resource timeout is fine but the request
        // timeout would otherwise fire between stalls.
        configuration.timeoutIntervalForResource = 60 * 60 * 12
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    /// Returns available disk space in bytes at `directory` (using iOS's
    /// opportunistic/important-usage capacity so purgeable caches are accounted for).
    static func availableDiskBytes(at directory: URL) -> Int64? {
        let probe = FileManager.default.fileExists(atPath: directory.path)
            ? directory
            : directory.deletingLastPathComponent()
        if let vals = try? probe.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ]) {
            if let important = vals.volumeAvailableCapacityForImportantUsage, important > 0 {
                return important
            }
            if let standard = vals.volumeAvailableCapacity, standard > 0 {
                return Int64(standard)
            }
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: probe.path),
           let free = attrs[.systemFreeSize] as? Int64 {
            return free
        }
        return nil
    }

    /// Removes any orphaned `.part*` temp files left behind by a crashed/failed
    /// download for `destination` without disturbing valid `.joining` progress.
    static func cleanupOrphanParts(for destination: URL) {
        let fm = FileManager.default
        let dir = destination.deletingLastPathComponent()
        let prefix = destination.lastPathComponent + ".part"
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent.hasPrefix(prefix) {
            try? fm.removeItem(at: item)
        }
    }

    /// Checks whether a valid resumable `.joining` + `.joining.state` exists for
    /// `destination`. Returns `(nextPartIndex, stagedBytes)` and cleans up any
    /// corrupted partial state automatically.
    static func resumableStagedProgress(
        for destination: URL,
        expectedPartSizes: [Int64]
    ) -> (nextPart: Int, stagedBytes: Int64) {
        let fm = FileManager.default
        let staging = destination.appendingPathExtension("joining")
        let stateURL = destination.appendingPathExtension("joining.state")

        guard fm.fileExists(atPath: staging.path),
              let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(JoinState.self, from: data),
              state.nextPart > 0,
              state.nextPart <= expectedPartSizes.count,
              let attrs = try? fm.attributesOfItem(atPath: staging.path),
              let actualSize = attrs[.size] as? Int64,
              actualSize == state.stagedBytes
        else {
            try? fm.removeItem(at: staging)
            try? fm.removeItem(at: stateURL)
            return (0, 0)
        }

        if !expectedPartSizes.isEmpty {
            let expectedSoFar = expectedPartSizes.prefix(state.nextPart).reduce(0, +)
            if expectedSoFar > 0 && actualSize != expectedSoFar {
                try? fm.removeItem(at: staging)
                try? fm.removeItem(at: stateURL)
                return (0, 0)
            }
        }

        return (state.nextPart, state.stagedBytes)
    }

    /// Downloads to `destination`, creating its parent directory if needed.
    /// An existing file at that path is replaced on success only — the partial
    /// data lives in URLSession's temporary file until then.
    func download(
        _ request: URLRequest,
        to destination: URL,
        onProgress: @escaping (Double) -> Void,
        onComplete: @escaping (Result<URL, Error>) -> Void
    ) {
        let session = self.session
        let task = session.downloadTask(with: request)

        try? FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true)

        lock.lock()
        jobs[Int(task.taskIdentifier)] = Job(
            destination: destination, onProgress: onProgress, onComplete: onComplete)
        lock.unlock()

        task.resume()
    }

    /// Streams a multi-part split file strictly one part at a time, appending each
    /// completed part to the final staging file and deleting the part immediately
    /// afterward.
    ///
    /// - Preflights free disk space against `remainingFinalBytes + maxSinglePartBytes`
    ///   (final size plus ONE part, never final size plus all parts).
    /// - Retries transient network errors per part (up to 3 attempts) while
    ///   preserving already-appended parts on disk so re-tapping Download resumes
    ///   from the last completed part.
    func downloadParts(
        _ requests: [URLRequest],
        to destination: URL,
        expectedPartSizes: [Int64] = [],
        expectedBytes: Int64,
        onProgress: @escaping (Double) -> Void,
        onComplete: @escaping (Result<URL, Error>) -> Void
    ) {
        guard !requests.isEmpty else {
            onComplete(.failure(DownloadError.vanished))
            return
        }

        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
        Self.cleanupOrphanParts(for: destination)

        let staging = destination.appendingPathExtension("joining")
        let stateURL = destination.appendingPathExtension("joining.state")

        let (startPart, initialStagedBytes) = Self.resumableStagedProgress(
            for: destination,
            expectedPartSizes: expectedPartSizes
        )

        let maxPartBytes: Int64 = expectedPartSizes.max()
            ?? (expectedBytes > 0 ? (expectedBytes + Int64(requests.count) - 1) / Int64(requests.count) : 0)
        let remainingFinalBytes = max(0, expectedBytes - initialStagedBytes)
        let requiredBytes = remainingFinalBytes + maxPartBytes

        // Preflight against final remaining size + ONE single part (never all parts).
        if requiredBytes > 0, let available = Self.availableDiskBytes(at: parent), available < requiredBytes {
            onComplete(.failure(DownloadError.insufficientSpace(required: requiredBytes, available: available)))
            return
        }

        if startPart == 0 {
            try? fm.removeItem(at: staging)
            try? fm.removeItem(at: stateURL)
            guard fm.createFile(atPath: staging.path, contents: nil) else {
                onComplete(.failure(DownloadError.vanished))
                return
            }
        }

        let totalBytesForProgress: Double = expectedBytes > 0
            ? Double(expectedBytes)
            : Double(requests.count)
        let maxRetriesPerPart = 3

        func saveState(nextPart: Int, stagedBytes: Int64) {
            if let data = try? JSONEncoder().encode(JoinState(nextPart: nextPart, stagedBytes: stagedBytes)) {
                try? data.write(to: stateURL, options: .atomic)
            }
        }

        func finalizeStaging() throws {
            let attrs = try fm.attributesOfItem(atPath: staging.path)
            let finalSize = (attrs[.size] as? Int64) ?? 0
            guard expectedBytes <= 0 || finalSize == expectedBytes else {
                try? fm.removeItem(at: staging)
                try? fm.removeItem(at: stateURL)
                throw NSError(domain: "FileDownloader", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Size mismatch (\(finalSize) vs expected \(expectedBytes) bytes)"
                ])
            }
            try? fm.removeItem(at: stateURL)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: staging, to: destination)
        }

        func isRetryable(_ error: Error) -> Bool {
            if case DownloadError.insufficientSpace = error { return false }
            if case DownloadError.partSizeMismatch = error { return true }
            if case HuggingFaceClient.ClientError.http(let code, _) = error {
                return code >= 500 || code == 429 || code == 408
            }
            return true
        }

        func fetchPart(_ index: Int, stagedSoFar: Int64, attempt: Int) {
            if index >= requests.count {
                DispatchQueue.global(qos: .utility).async {
                    do {
                        try finalizeStaging()
                        onProgress(1.0)
                        onComplete(.success(destination))
                    } catch {
                        onComplete(.failure(error))
                    }
                }
                return
            }

            let partExpected = index < expectedPartSizes.count ? expectedPartSizes[index] : 0
            let partURL = destination.appendingPathExtension("part\(index)")
            try? fm.removeItem(at: partURL)

            // Guard before fetching this part: need space for at least this part + its appended bytes.
            let neededForThisPart = partExpected > 0 ? partExpected : maxPartBytes
            if neededForThisPart > 0, let available = Self.availableDiskBytes(at: parent), available < neededForThisPart {
                onComplete(.failure(DownloadError.insufficientSpace(required: neededForThisPart, available: available)))
                return
            }

            let partWeight: Double = {
                if expectedBytes > 0 && partExpected > 0 {
                    return Double(partExpected)
                }
                return expectedBytes > 0
                    ? Double(expectedBytes) / Double(requests.count)
                    : 1.0
            }()
            let baseProgressBytes: Double = expectedBytes > 0
                ? Double(stagedSoFar)
                : Double(index)

            self.download(
                requests[index],
                to: partURL,
                onProgress: { frac in
                    let p = (baseProgressBytes + frac * partWeight) / totalBytesForProgress
                    onProgress(min(max(p, 0), 0.999))
                },
                onComplete: { result in
                    switch result {
                    case .failure(let err):
                        try? fm.removeItem(at: partURL)
                        if attempt < maxRetriesPerPart && isRetryable(err) {
                            let delay = Double(attempt * attempt) * 2.0
                            appLog(
                                "download part \(index + 1)/\(requests.count) failed (\(err.localizedDescription)); retrying in \(Int(delay))s",
                                source: "models"
                            )
                            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                                fetchPart(index, stagedSoFar: stagedSoFar, attempt: attempt + 1)
                            }
                        } else {
                            // Keep valid staging + state so the user can resume without losing prior parts.
                            onComplete(.failure(err))
                        }
                    case .success(let file):
                        DispatchQueue.global(qos: .utility).async {
                            // Always delete the downloaded part immediately once appended (or on error).
                            defer { try? fm.removeItem(at: file) }
                            do {
                                let partAttrs = try fm.attributesOfItem(atPath: file.path)
                                let actualPartSize = (partAttrs[.size] as? Int64) ?? 0
                                if partExpected > 0 && actualPartSize != partExpected {
                                    throw DownloadError.partSizeMismatch(
                                        part: index,
                                        actual: actualPartSize,
                                        expected: partExpected
                                    )
                                }
                                try Self.append(file, to: staging)
                                let newStaged = stagedSoFar + actualPartSize
                                saveState(nextPart: index + 1, stagedBytes: newStaged)
                                // Explicitly remove the part before fetching the next part.
                                try? fm.removeItem(at: file)

                                if index + 1 < requests.count {
                                    fetchPart(index + 1, stagedSoFar: newStaged, attempt: 1)
                                } else {
                                    try finalizeStaging()
                                    onProgress(1.0)
                                    onComplete(.success(destination))
                                }
                            } catch {
                                if attempt < maxRetriesPerPart && isRetryable(error) {
                                    // Roll back any partial write if append failed mid-way by truncating back to stagedSoFar.
                                    if let handle = try? FileHandle(forWritingTo: staging) {
                                        try? handle.truncate(atOffset: UInt64(stagedSoFar))
                                        try? handle.close()
                                    }
                                    let delay = Double(attempt * attempt) * 2.0
                                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                                        fetchPart(index, stagedSoFar: stagedSoFar, attempt: attempt + 1)
                                    }
                                } else {
                                    if let handle = try? FileHandle(forWritingTo: staging) {
                                        try? handle.truncate(atOffset: UInt64(stagedSoFar))
                                        try? handle.close()
                                    }
                                    onComplete(.failure(error))
                                }
                            }
                        }
                    }
                }
            )
        }

        if initialStagedBytes > 0 {
            onProgress(min(0.99, Double(initialStagedBytes) / totalBytesForProgress))
        }
        fetchPart(startPart, stagedSoFar: initialStagedBytes, attempt: 1)
    }

    private static func append(_ source: URL, to destination: URL) throws {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }
        try writer.seekToEnd()
        while true {
            let chunk: Data = try autoreleasepool {
                try reader.read(upToCount: 4 * 1024 * 1024) ?? Data()
            }
            if chunk.isEmpty { break }
            try writer.write(contentsOf: chunk)
        }
        try? writer.synchronize()
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0, let job = job(for: downloadTask) else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        job.onProgress(min(max(fraction, 0), 1))
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let job = job(for: downloadTask) else { return }

        // HTTP errors surface here as a successful transfer of an error body;
        // saving that as a .gguf produced a model that failed to load with no
        // explanation, so the status is checked before the file is kept. A gated
        // repository answers 401 with a JSON reason, which is worth showing.
        if let http = downloadTask.response as? HTTPURLResponse,
            !(200...299).contains(http.statusCode)
        {
            let body = (try? String(contentsOf: location, encoding: .utf8)) ?? ""
            job.moveError = HuggingFaceClient.ClientError.http(http.statusCode, body)
            return
        }

        let fileManager = FileManager.default
        do {
            if fileManager.fileExists(atPath: job.destination.path) {
                try fileManager.removeItem(at: job.destination)
            }
            try fileManager.moveItem(at: location, to: job.destination)
            job.moved = true
        } catch {
            job.moveError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let job = jobs.removeValue(forKey: Int(task.taskIdentifier))
        lock.unlock()
        guard let job else { return }

        if let error {
            job.onComplete(.failure(error))
        } else if let moveError = job.moveError {
            job.onComplete(.failure(moveError))
        } else if job.moved {
            job.onComplete(.success(job.destination))
        } else {
            job.onComplete(.failure(DownloadError.vanished))
        }
    }

    private func job(for task: URLSessionTask) -> Job? {
        lock.lock()
        defer { lock.unlock() }
        return jobs[Int(task.taskIdentifier)]
    }
}
