import AVFoundation
import BackgroundTasks
import Foundation
import UIKit
import os
#if canImport(ActivityKit)
import ActivityKit
#endif

/// Coordinates iPadOS background survival, Live Activities, ProcessInfo priority
/// assertions, auto-renewing UIKit background tasks, resilient silent audio
/// keep-alive, and proactive Jetsam memory-pressure checkpointing for both
/// long-running local Qwen4 / Kimi Agent tasks and the embedded OpenAI server.
final class AgentBackgroundCoordinator: ObservableObject {

    static let shared = AgentBackgroundCoordinator()
    static let bgTaskIdentifier = "ai.pocketllm.kimi.maintenance"

    @Published private(set) var liveActivityActive = false
    @Published private(set) var backgroundTaskActive = false
    @Published private(set) var keepAliveAudioActive = false
    @Published private(set) var serverKeepAliveActive = false
    @Published private(set) var lastBackgroundNote: String = ""

    private var bgTaskId: UIBackgroundTaskIdentifier = .invalid
    private var renewTimer: DispatchSourceTimer?
    private var processActivity: NSObjectProtocol?
    private var silentPlayer: AVAudioPlayer?
    private var onExpiration: (() -> Void)?

    private var agentRunActive = false
    private var serverWantsAudio = false
    private var agentWantsAudio = false

    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var observers: [NSObjectProtocol] = []

    #if canImport(ActivityKit)
    private var currentActivity: Activity<AgentActivityAttributes>?
    /// Latched when running inside a host container (e.g. LiveContainer) whose
    /// Info.plist omits NSSupportsLiveActivities even though PocketLLM's bundle has it.
    private var hostMissingLiveActivitiesKey = false
    #endif

    private init() {
        installLifecycleAndPressureObservers()
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        memoryPressureSource?.cancel()
    }

    private var anyActiveWorkload: Bool {
        agentRunActive || serverKeepAliveActive
    }

    private var shouldRunAudioKeepAlive: Bool {
        (agentRunActive && agentWantsAudio) || (serverKeepAliveActive && serverWantsAudio)
    }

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
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Expected on Simulator or when Background App Refresh is disabled.
        }
    }

    private func handleMaintenanceTask(_ task: BGTask) {
        task.expirationHandler = {
            #if POCKETMOE_STANDALONE
            LocalEngine.shared.checkpointPocketMoE()
            #endif
            task.setTaskCompleted(success: false)
        }
        #if POCKETMOE_STANDALONE
        LocalEngine.shared.checkpointPocketMoEIfIdle()
        #endif
        KimiAgentEngine.shared.compactIfNeeded(reason: "bg_maintenance")
        task.setTaskCompleted(success: true)
    }

    // MARK: - Observers (Lifecycle, Audio Interruption, Kernel Memory Pressure)

    private func installLifecycleAndPressureObservers() {
        let nc = NotificationCenter.default

        #if POCKETMOE_STANDALONE
        // Stop commits before iPadOS restricts GPU access. CPU fallback can
        // use the existing shared weights while the app has execution time.
        let syncAppState = {
            pmoe_set_background(UIApplication.shared.applicationState == .background ? 1 : 0)
        }
        if Thread.isMainThread {
            syncAppState()
        } else {
            DispatchQueue.main.async(execute: syncAppState)
        }
        observers.append(nc.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { _ in pmoe_set_background(1) })
        observers.append(nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in pmoe_set_background(0) })
        #endif

        observers.append(nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            #if POCKETMOE_STANDALONE
            pmoe_set_background(1)
            // Queue a non-destructive checkpoint instead of stopping an active turn
            // so backgrounded runs with keep-alive audio keep generating until real expiration.
            LocalEngine.shared.checkpointPocketMoEIfIdle()
            #endif
            if self.anyActiveWorkload {
                self.renewUIKitBackgroundTask()
                if self.shouldRunAudioKeepAlive && !self.keepAliveAudioActive {
                    self.startSilentAudioKeepAlive()
                }
                self.scheduleMaintenance()
                self.lastBackgroundNote = self.keepAliveAudioActive
                    ? "Backgrounded · checkpoint saved · audio + task renewal active"
                    : "Backgrounded · checkpoint saved · grace window active"
            }
        })

        observers.append(nc.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if self.anyActiveWorkload {
                self.lastBackgroundNote = "Foregrounded · active session healthy"
            }
        })

        observers.append(nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let self, self.shouldRunAudioKeepAlive else { return }
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if type == .ended {
                self.startSilentAudioKeepAlive()
                self.lastBackgroundNote = "Audio interruption ended · keep-alive resumed"
            }
        })

        observers.append(nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            guard let self, self.shouldRunAudioKeepAlive else { return }
            self.startSilentAudioKeepAlive()
        })

        // Kernel-level Jetsam early warning: only abort active inference when
        // free headroom is genuinely critical (< 512 MB). Routine iPadOS memory
        // pressure warnings at 2-3+ GB free must NOT call stop() on active prefills.
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let event = source.data
            let freeMB = Int(os_proc_available_memory() / (1024 * 1024))
            if event.contains(.critical) && freeMB < 512 {
                #if POCKETMOE_STANDALONE
                LocalEngine.shared.checkpointPocketMoE()
                #endif
                self.lastBackgroundNote = "Critical low memory (\(freeMB) MB free) — paused & checkpointed"
                appLog("memory pressure critical (\(freeMB) MB free) — paused & checkpointed", source: "agent")
                KimiAgentEngine.shared.compactIfNeeded(reason: "memory_critical")
            } else if event.contains(.critical) {
                #if POCKETMOE_STANDALONE
                LocalEngine.shared.checkpointPocketMoEIfIdle()
                #endif
                self.lastBackgroundNote = "Memory pressure critical (\(freeMB) MB free) — deferred checkpoint"
                appLog("memory pressure critical (\(freeMB) MB free) — deferred checkpoint (headroom OK)", source: "agent")
                KimiAgentEngine.shared.compactIfNeeded(reason: "memory_critical")
            } else if event.contains(.warning) {
                #if POCKETMOE_STANDALONE
                LocalEngine.shared.checkpointPocketMoEIfIdle()
                #endif
                self.lastBackgroundNote = "Memory pressure warning (\(freeMB) MB free)"
                appLog("memory pressure warning (\(freeMB) MB free) — deferred checkpoint", source: "agent")
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    // MARK: - Local OpenAI Server Keep-Alive

    func beginServerKeepAlive(port: Int, enableKeepAliveAudio: Bool) {
        DispatchQueue.main.async {
            self.serverKeepAliveActive = true
            self.serverWantsAudio = enableKeepAliveAudio
            self.syncSurvivalAssertions()
            self.lastBackgroundNote = "OpenAI server :\(port) active" + (self.keepAliveAudioActive ? " (audio keep-alive)" : "")
        }
    }

    func endServerKeepAlive() {
        DispatchQueue.main.async {
            self.serverKeepAliveActive = false
            self.serverWantsAudio = false
            self.syncSurvivalAssertions()
        }
    }

    // MARK: - Agent Run Lifecycle

    func beginRun(
        sessionId: String,
        taskTitle: String,
        modelName: String,
        enableKeepAliveAudio: Bool,
        onExpiration: @escaping () -> Void
    ) {
        self.onExpiration = onExpiration
        DispatchQueue.main.async {
            self.agentRunActive = true
            self.agentWantsAudio = enableKeepAliveAudio
            self.syncSurvivalAssertions()
            self.startLiveActivity(
                sessionId: sessionId,
                taskTitle: taskTitle,
                modelName: modelName
            )
            self.lastBackgroundNote = enableKeepAliveAudio
                ? "Live Activity + auto-renewing BG task + silent audio keep-alive active"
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
            await activity.update(ActivityContent(state: state, staleDate: Date().addingTimeInterval(90)))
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
            self.agentRunActive = false
            self.agentWantsAudio = false
            self.syncSurvivalAssertions()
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

    // MARK: - Unified Survival Assertions

    private func syncSurvivalAssertions() {
        if anyActiveWorkload {
            UIApplication.shared.isIdleTimerDisabled = true
            if processActivity == nil {
                processActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleSystemSleepDisabled],
                    reason: "PocketLLM on-device inference / OpenAI API server"
                )
            }
            if bgTaskId == .invalid {
                renewUIKitBackgroundTask()
            }
            if shouldRunAudioKeepAlive {
                if !keepAliveAudioActive {
                    startSilentAudioKeepAlive()
                }
                startBackgroundTaskRenewalTimer()
            } else {
                stopBackgroundTaskRenewalTimer()
                stopSilentAudioKeepAlive()
            }
        } else {
            UIApplication.shared.isIdleTimerDisabled = false
            if let activity = processActivity {
                ProcessInfo.processInfo.endActivity(activity)
                processActivity = nil
            }
            stopBackgroundTaskRenewalTimer()
            stopSilentAudioKeepAlive()
            endUIKitBackgroundTask()
        }
    }

    // MARK: - Auto-Renewing UIKit Background Task

    private func startBackgroundTaskRenewalTimer() {
        guard renewTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        // Renew every 20s (overlapping new task before ending old task) while
        // audio keep-alive keeps the app eligible for background execution.
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [weak self] in
            guard let self, self.anyActiveWorkload, self.keepAliveAudioActive else { return }
            self.renewUIKitBackgroundTask()
        }
        timer.resume()
        renewTimer = timer
    }

    private func stopBackgroundTaskRenewalTimer() {
        renewTimer?.cancel()
        renewTimer = nil
    }

    private func renewUIKitBackgroundTask() {
        let previous = bgTaskId
        let next = UIApplication.shared.beginBackgroundTask(withName: "PocketLLMWorkload") { [weak self] in
            guard let self else { return }
            self.lastBackgroundNote = "iPadOS expiring background window — checkpointing state"
            self.onExpiration?()
            #if POCKETMOE_STANDALONE
            LocalEngine.shared.checkpointPocketMoE()
            #endif
            self.stopBackgroundTaskRenewalTimer()
            self.stopSilentAudioKeepAlive()
            self.endUIKitBackgroundTask()
        }
        bgTaskId = next
        if previous != .invalid && previous != next {
            UIApplication.shared.endBackgroundTask(previous)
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
        guard !hostMissingLiveActivitiesKey else {
            liveActivityActive = false
            return
        }
        guard Bundle.main.object(forInfoDictionaryKey: "NSSupportsLiveActivities") as? Bool == true else {
            liveActivityActive = false
            return
        }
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
            let msg = error.localizedDescription
            if msg.contains("NSSupportsLiveActivities") {
                hostMissingLiveActivitiesKey = true
                appLog("live activities unavailable in host container — disabled for this session", source: "agent")
            } else {
                appLog("live activity start failed: \(msg)", source: "agent")
            }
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

    // MARK: - Resilient Silent Audio Keep-Alive

    private func startSilentAudioKeepAlive() {
        stopSilentAudioKeepAlive()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let wav = Self.makeSilentWAV(durationSeconds: 1.0, sampleRate: 8000)
            let player = try AVAudioPlayer(data: wav)
            player.numberOfLoops = -1
            // Very low non-zero gain avoids iOS audio-engine idle suspension while staying inaudible.
            player.volume = 0.0001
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
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(UInt16(1))
        appendLE(sampleRate)
        appendLE(sampleRate * 2)
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
