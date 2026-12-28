import Foundation
import os
#if canImport(ActivityKit)
import ActivityKit
#endif

/// Manages ActivityKit Live Activities for:
/// - **Downloading / compacting models** (`ModelDownloadActivityAttributes`)
/// - **Running models** (`ModelRunActivityAttributes`: llama.cpp, PocketMoE, MLX LLM, Audio Studio)
///
/// Guards on `NSSupportsLiveActivities` in `Bundle.main` so running under
/// LiveContainer (whose host plist omits that key) degrades cleanly with zero log spam.
final class PocketLiveActivityManager {

    static let shared = PocketLiveActivityManager()

    #if canImport(ActivityKit)
    private var downloadActivity: Activity<ModelDownloadActivityAttributes>?
    private var runActivity: Activity<ModelRunActivityAttributes>?
    #endif

    private let lock = NSLock()
    private var lastDownloadPush: CFAbsoluteTime = 0
    private var lastRunPush: CFAbsoluteTime = 0
    /// Latched when running inside a host container (e.g. LiveContainer) whose
    /// Info.plist omits NSSupportsLiveActivities even though PocketLLM's bundle has it.
    private var hostMissingLiveActivitiesKey = false

    private init() {}

    private var canUseLiveActivities: Bool {
        #if canImport(ActivityKit)
        lock.lock()
        let unsupported = hostMissingLiveActivitiesKey
        lock.unlock()
        guard !unsupported else { return false }
        guard Bundle.main.object(forInfoDictionaryKey: "NSSupportsLiveActivities") as? Bool == true else {
            return false
        }
        return ActivityAuthorizationInfo().areActivitiesEnabled
        #else
        return false
        #endif
    }

    private func handleStartError(_ error: Error, kind: String, source: String) {
        let msg = error.localizedDescription
        if msg.contains("NSSupportsLiveActivities") {
            lock.lock()
            let firstTime = !hostMissingLiveActivitiesKey
            hostMissingLiveActivitiesKey = true
            lock.unlock()
            if firstTime {
                appLog("live activities unavailable in host container — disabled for this session", source: source)
            }
        } else {
            appLog("\(kind) live activity start failed: \(msg)", source: source)
        }
    }

    static func freeMemoryMB() -> Int {
        Int(os_proc_available_memory() / (1024 * 1024))
    }

    // MARK: - Model Downloads Live Activity

    func updateModelDownloads(
        activeItems: [(label: String, progress: Double, failure: String?)],
        compactingStatus: String?
    ) {
        #if canImport(ActivityKit)
        guard canUseLiveActivities else { return }

        let inFlight = activeItems.filter { $0.failure == nil }
        let failed = activeItems.filter { $0.failure != nil }

        // Nothing active anymore -> end activity cleanly if one is running.
        if inFlight.isEmpty && compactingStatus == nil {
            guard let activity = currentDownloadActivity() else { return }
            clearDownloadActivity()
            let finalState: ModelDownloadActivityAttributes.ContentState
            if let firstFail = failed.first {
                finalState = ModelDownloadActivityAttributes.ContentState(
                    status: "failed",
                    currentItem: firstFail.label,
                    progress: firstFail.progress,
                    activeCount: failed.count,
                    detail: firstFail.failure ?? "Download failed"
                )
            } else {
                finalState = ModelDownloadActivityAttributes.ContentState(
                    status: "completed",
                    currentItem: "All downloads finished",
                    progress: 1.0,
                    activeCount: 0,
                    detail: "Ready in Models tab"
                )
            }
            Task {
                await activity.end(
                    ActivityContent(state: finalState, staleDate: nil),
                    dismissalPolicy: .after(Date().addingTimeInterval(60))
                )
            }
            return
        }

        let state: ModelDownloadActivityAttributes.ContentState
        if let compact = compactingStatus {
            state = ModelDownloadActivityAttributes.ContentState(
                status: "compacting",
                currentItem: "Compacting Qwen4 Shard 2 → .ple1",
                progress: 0.5,
                activeCount: max(1, inFlight.count),
                detail: compact
            )
        } else {
            let primary = inFlight[0]
            let avg = inFlight.map(\.progress).reduce(0, +) / Double(inFlight.count)
            let pct = Int((min(max(avg, 0), 1) * 100.0).rounded())
            state = ModelDownloadActivityAttributes.ContentState(
                status: "downloading",
                currentItem: primary.label,
                progress: avg,
                activeCount: inFlight.count,
                detail: inFlight.count > 1
                    ? "\(pct)% · \(inFlight.count) active downloads"
                    : "\(pct)% · streaming to disk"
            )
        }

        let now = CFAbsoluteTimeGetCurrent()
        if let existing = currentDownloadActivity() {
            // Throttle frequent URLSession progress callbacks to ~1 Hz.
            lock.lock()
            let shouldSend = (now - lastDownloadPush) >= 0.85 || state.status == "compacting"
            if shouldSend { lastDownloadPush = now }
            lock.unlock()
            guard shouldSend else { return }
            Task {
                await existing.update(ActivityContent(state: state, staleDate: Date().addingTimeInterval(120)))
            }
        } else {
            lock.lock()
            lastDownloadPush = now
            lock.unlock()
            do {
                let attrs = ModelDownloadActivityAttributes(title: "PocketLLM Downloads")
                let created = try Activity.request(
                    attributes: attrs,
                    content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(120)),
                    pushType: nil
                )
                setDownloadActivity(created)
            } catch {
                handleStartError(error, kind: "download", source: "models")
            }
        }
        #endif
    }

    // MARK: - Running Model Live Activity (Chat / PocketMoE / MLX / Audio)

    func startModelRun(
        engineKind: String,
        targetTab: String,
        modelName: String,
        metricPrimary: String = "Starting…",
        metricSecondary: String = "",
        progress: Double? = nil,
        detail: String = ""
    ) {
        #if canImport(ActivityKit)
        guard canUseLiveActivities else { return }
        if let prev = currentRunActivity() {
            clearRunActivity()
            Task { await prev.end(nil, dismissalPolicy: .immediate) }
        }
        let attrs = ModelRunActivityAttributes(engineKind: engineKind, targetTab: targetTab)
        let sec = metricSecondary.isEmpty ? "\(Self.freeMemoryMB()) MB free" : metricSecondary
        let state = ModelRunActivityAttributes.ContentState(
            status: "running",
            modelName: modelName,
            metricPrimary: metricPrimary,
            metricSecondary: sec,
            progress: progress,
            detail: detail
        )
        lock.lock()
        lastRunPush = CFAbsoluteTimeGetCurrent()
        lock.unlock()
        do {
            let created = try Activity.request(
                attributes: attrs,
                content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(120)),
                pushType: nil
            )
            setRunActivity(created)
        } catch {
            handleStartError(error, kind: "run", source: "agent")
        }
        #endif
    }

    func updateModelRun(
        modelName: String,
        metricPrimary: String,
        metricSecondary: String,
        progress: Double? = nil,
        detail: String = "",
        force: Bool = false
    ) {
        #if canImport(ActivityKit)
        guard let activity = currentRunActivity() else { return }
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let shouldSend = force || (now - lastRunPush) >= 0.9
        if shouldSend { lastRunPush = now }
        lock.unlock()
        guard shouldSend else { return }
        let state = ModelRunActivityAttributes.ContentState(
            status: "running",
            modelName: modelName,
            metricPrimary: metricPrimary,
            metricSecondary: metricSecondary,
            progress: progress,
            detail: detail
        )
        Task {
            await activity.update(ActivityContent(state: state, staleDate: Date().addingTimeInterval(120)))
        }
        #endif
    }

    func endModelRun(
        status: String = "completed",
        modelName: String,
        metricPrimary: String,
        metricSecondary: String,
        progress: Double? = nil,
        detail: String = ""
    ) {
        #if canImport(ActivityKit)
        guard let activity = currentRunActivity() else { return }
        clearRunActivity()
        let state = ModelRunActivityAttributes.ContentState(
            status: status,
            modelName: modelName,
            metricPrimary: metricPrimary,
            metricSecondary: metricSecondary,
            progress: progress,
            detail: detail
        )
        Task {
            await activity.end(
                ActivityContent(state: state, staleDate: nil),
                dismissalPolicy: .after(Date().addingTimeInterval(90))
            )
        }
        #endif
    }

    // MARK: - Synchronized Accessors

    #if canImport(ActivityKit)
    private func currentDownloadActivity() -> Activity<ModelDownloadActivityAttributes>? {
        lock.lock()
        defer { lock.unlock() }
        return downloadActivity
    }

    private func setDownloadActivity(_ a: Activity<ModelDownloadActivityAttributes>?) {
        lock.lock()
        downloadActivity = a
        lock.unlock()
    }

    private func clearDownloadActivity() {
        setDownloadActivity(nil)
    }

    private func currentRunActivity() -> Activity<ModelRunActivityAttributes>? {
        lock.lock()
        defer { lock.unlock() }
        return runActivity
    }

    private func setRunActivity(_ a: Activity<ModelRunActivityAttributes>?) {
        lock.lock()
        runActivity = a
        lock.unlock()
    }

    private func clearRunActivity() {
        setRunActivity(nil)
    }
    #endif
}
