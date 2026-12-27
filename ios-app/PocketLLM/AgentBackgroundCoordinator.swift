import AVFoundation
import BackgroundTasks
import Foundation
import UIKit
import os
#if canImport(ActivityKit)
import ActivityKit
#endif

/// Coordinates iPadOS background survival, Live Activities, idle-timer locking,
/// and graceful expiration checkpointing for long-running local Qwen4 / Kimi Agent tasks.
///
/// Honest platform note:
/// - **ActivityKit Live Activities alone do NOT prevent iPadOS from suspending
///   or Jetsam-killing an app.** They render status on the Lock Screen / Dynamic
///   Island and give one-tap deep-link resume (`pocketllm://agent?session=...`).
/// - Real survival combines:
///   1. `isIdleTimerDisabled = true` while actively generating in the foreground.
///   2. `beginBackgroundTask` (~30s grace window) with automatic capsule compaction
///      + KV flush inside the expiration handler so zero work is lost.
///   3. Opt-in silent `AVAudioSession` keep-alive (only when explicitly enabled in
///      Settings; Apple may still Jetsam-kill processes that exceed RAM limits).
///   4. `BGProcessingTaskScheduler` registration for idle SQLite compaction/maintenance.
final class AgentBackgroundCoordinator: ObservableObject {

    static let shared = AgentBackgroundCoordinator()
    static let bgTaskIdentifier = "ai.pocketllm.kimi.maintenance"

    @Published private(set) var liveActivityActive = false
    @Published private(set) var backgroundTaskActive = false
    @Published private(set) var keepAliveAudioActive = false
    @Published private(set) var lastBackgroundNote: String = ""

    private var bgTaskId: UIBackgroundTaskIdentifier = .invalid
    private var silentPlayer: AVAudioPlayer?
    private var onExpiration: (() -> Void)?

    #if canImport(ActivityKit)
    private var currentActivity: Activity<AgentActivityAttributes>?
    #endif

    private init() {}

    /// Register the background processing task once at app launch.
    func registerBackgroundTasks() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.bgTaskIdentifier,
            using: nil
        ) { task in
            self.handleMaintenanceTask(task)
        }
    }

    func scheduleMaintenance() {
        let request = BGProcessingTaskRequest(identifier: Self.bgTaskIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Expected on Simulator or when disabled in Settings.
        }
    }

    private func handleMaintenanceTask(_ task: BGTask) {
        task.expirationHandler = {
            task.setTaskCompleted(success: false)
        }
        KimiAgentEngine.shared.compactIfNeeded(reason: "bg_maintenance")
        task.setTaskCompleted(success: true)
    }

    // MARK: - Run Lifecycle

    func beginRun(
        sessionId: String,
        taskTitle: String,
        modelName: String,
        enableKeepAliveAudio: Bool,
        onExpiration: @escaping () -> Void
    ) {
        self.onExpiration = onExpiration
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = true
            self.beginUIKitBackgroundTask()
            if enableKeepAliveAudio {
                self.startSilentAudioKeepAlive()
            }
            self.startLiveActivity(
                sessionId: sessionId,
                taskTitle: taskTitle,
                modelName: modelName
            )
            self.lastBackgroundNote = enableKeepAliveAudio
                ? "Live Activity + silent audio keep-alive active"
                : "Live Activity + background checkpoint active"
        }
    }

    func updateRun(
        status: String,
        modelName: String,
        epoch: Int,
        capsuleRev: Int,
        promptTokens: Int,
        cachedTokens: Int,
        tokPerSec: Double,
        freeMemoryMB: Int,
        stepSummary: String
    ) {
        #if canImport(ActivityKit)
        guard let activity = currentActivity else { return }
        let state = AgentActivityAttributes.ContentState(
            status: status,
            modelName: modelName,
            epoch: epoch,
            capsuleRev: capsuleRev,
            promptTokens: promptTokens,
            cachedTokens: cachedTokens,
            tokPerSec: tokPerSec,
            freeMemoryMB: freeMemoryMB,
            stepSummary: stepSummary
        )
        Task {
            await activity.update(ActivityContent(state: state, staleDate: Date().addingTimeInterval(60)))
        }
        #endif
    }

    func endRun(
        finalStatus: String,
        modelName: String,
        epoch: Int,
        capsuleRev: Int,
        promptTokens: Int,
        cachedTokens: Int,
        tokPerSec: Double,
        freeMemoryMB: Int,
        summary: String
    ) {
        onExpiration = nil
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = false
            self.stopSilentAudioKeepAlive()
            self.endUIKitBackgroundTask()
            self.endLiveActivity(
                status: finalStatus,
                modelName: modelName,
                epoch: epoch,
                capsuleRev: capsuleRev,
                promptTokens: promptTokens,
                cachedTokens: cachedTokens,
                tokPerSec: tokPerSec,
                freeMemoryMB: freeMemoryMB,
                summary: summary
            )
        }
        scheduleMaintenance()
    }

    // MARK: - UIKit Background Task

    private func beginUIKitBackgroundTask() {
        endUIKitBackgroundTask()
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "KimiAgentRun") { [weak self] in
            guard let self else { return }
            self.lastBackgroundNote = "iPadOS expiring background window — checkpointing capsule"
            self.onExpiration?()
            #if POCKETMOE_STANDALONE
            LocalEngine.shared.checkpointPocketMoE()
            #endif
            self.stopSilentAudioKeepAlive()
            self.endUIKitBackgroundTask()
        }
        backgroundTaskActive = (bgTaskId != .invalid)
    }

    private func endUIKitBackgroundTask() {
        if bgTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskId)
            bgTaskId = .invalid
        }
        backgroundTaskActive = false
    }

    // MARK: - Live Activity (ActivityKit)

    private func startLiveActivity(sessionId: String, taskTitle: String, modelName: String) {
        #if canImport(ActivityKit)
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            liveActivityActive = false
            return
        }
        endExistingActivitiesSynchronously()
        let attrs = AgentActivityAttributes(
            sessionId: sessionId,
            taskTitle: String(taskTitle.prefix(80))
        )
        let state = AgentActivityAttributes.ContentState(
            status: "running",
            modelName: modelName,
            epoch: 1,
            capsuleRev: 0,
            promptTokens: 0,
            cachedTokens: 0,
            tokPerSec: 0,
            freeMemoryMB: Int(os_proc_available_memory() / (1024 * 1024)),
            stepSummary: "Starting local inference…"
        )
        do {
            currentActivity = try Activity.request(
                attributes: attrs,
                content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(120)),
                pushType: nil
            )
            liveActivityActive = (currentActivity != nil)
        } catch {
            liveActivityActive = false
            appLog("live activity start failed: \(error.localizedDescription)", source: "agent")
        }
        #endif
    }

    private func endLiveActivity(
        status: String,
        modelName: String,
        epoch: Int,
        capsuleRev: Int,
        promptTokens: Int,
        cachedTokens: Int,
        tokPerSec: Double,
        freeMemoryMB: Int,
        summary: String
    ) {
        #if canImport(ActivityKit)
        guard let activity = currentActivity else {
            liveActivityActive = false
            return
        }
        currentActivity = nil
        liveActivityActive = false
        let finalState = AgentActivityAttributes.ContentState(
            status: status,
            modelName: modelName,
            epoch: epoch,
            capsuleRev: capsuleRev,
            promptTokens: promptTokens,
            cachedTokens: cachedTokens,
            tokPerSec: tokPerSec,
            freeMemoryMB: freeMemoryMB,
            stepSummary: summary
        )
        Task {
            await activity.end(
                ActivityContent(state: finalState, staleDate: nil),
                dismissalPolicy: .after(Date().addingTimeInterval(180))
            )
        }
        #endif
    }

    private func endExistingActivitiesSynchronously() {
        #if canImport(ActivityKit)
        if let prev = currentActivity {
            currentActivity = nil
            Task { await prev.end(nil, dismissalPolicy: .immediate) }
        }
        #endif
    }

    // MARK: - Opt-in Silent Audio Keep-Alive

    private func startSilentAudioKeepAlive() {
        stopSilentAudioKeepAlive()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let wav = Self.makeSilentWAV(durationSeconds: 1.0, sampleRate: 8000)
            let player = try AVAudioPlayer(data: wav)
            player.numberOfLoops = -1
            player.volume = 0.0
            player.prepareToPlay()
            player.play()
            silentPlayer = player
            keepAliveAudioActive = true
        } catch {
            keepAliveAudioActive = false
            appLog("silent audio keep-alive unavailable: \(error.localizedDescription)", source: "agent")
        }
    }

    private func stopSilentAudioKeepAlive() {
        silentPlayer?.stop()
        silentPlayer = nil
        keepAliveAudioActive = false
    }

    /// Generates a minimal 16-bit mono PCM silent WAV in memory (no bundled asset).
    private static func makeSilentWAV(durationSeconds: Double, sampleRate: UInt32) -> Data {
        let numSamples = UInt32(Double(sampleRate) * durationSeconds)
        let dataSize = numSamples * 2
        let chunkSize = 36 + dataSize
        var data = Data()
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        appendLE(chunkSize)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        appendLE(UInt32(16))        // PCM fmt chunk size
        appendLE(UInt16(1))         // PCM format
        appendLE(UInt16(1))         // mono
        appendLE(sampleRate)
        appendLE(sampleRate * 2)    // byte rate
        appendLE(UInt16(2))         // block align
        appendLE(UInt16(16))        // bits per sample
        data.append(contentsOf: Array("data".utf8))
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
