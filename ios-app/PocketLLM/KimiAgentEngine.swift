import Combine
import Foundation
import KimiHarnessCore
import UIKit
import os

/// Cache-aware, auto-compacting agent runtime bridging `KimiHarnessCore` (Rust)
/// with PocketLLM's in-process `LocalEngine` (Metal + LCP KV cache reuse + Q4/Q8 KV).
final class KimiAgentEngine: ObservableObject {

    static let shared = KimiAgentEngine()

    struct SessionSummary: Identifiable, Decodable {
        let id: String
        let title: String
        let status: String
        let epoch: Int
        let capsule_revision: Int
        let updated_at: Double
    }

    struct CapsuleSnapshot: Decodable {
        let version: Int
        let goal: String
        let progress: String
        let current_step: String
        let decisions: [String]
        let constraints: [String]
        let blockers: [String]
        let next_step: String
    }

    struct UsageSnapshot: Decodable {
        let responses: Int?
        let prompt_tokens: Int?
        let completion_tokens: Int?
        let cached_tokens: Int?
        let cache_hit_rate: Double?
    }

    struct StatusSnapshot: Decodable {
        let session_id: String
        let title: String
        let status: String
        let epoch: Int
        let capsule_revision: Int
        let capsule: CapsuleSnapshot
        let prompt_estimate: Int
        let input_limit: Int
        let soft_limit: Int
        let auto_compact_pct: Int
        let usage: UsageSnapshot?
        let compactions: Int?
        let tool_results_pruned: Int?
        let history_entries: Int?
    }

    struct HistoryHit: Identifiable, Decodable {
        var id: Int { seq }
        let seq: Int
        let kind: String
        let role: String?
        let name: String?
        let excerpt: String
    }

    @Published var isRunning = false
    @Published var activeSessionId: String?
    /// Session ID currently bound to the main Chat tab's multi-turn tool-calling conversation.
    @Published var chatSessionId: String?
    @Published var sessions: [SessionSummary] = []
    @Published var status: StatusSnapshot?
    @Published var liveOutput: String = ""
    @Published var lastEvents: [String] = []
    @Published var historyHits: [HistoryHit] = []
    @Published var availableMemoryMB: Int = 0
    @Published var lastError: String?
    @Published var pendingDeepLinkSessionId: String?

    private var handle: OpaquePointer?
    private let queue = DispatchQueue(label: "ai.pocketllm.kimi-agent", qos: .userInitiated)
    private var memoryObserver: NSObjectProtocol?

    struct ChatTurnOutcome {
        let finalText: String
        let errorMessage: String?
    }

    private let callbackLock = NSLock()
    private var chatTurnActive = false
    private var onChatTurnReset: (() -> Void)?
    private var onChatToken: ((String) -> Void)?
    private var onChatToolActivity: ((String) -> Void)?
    private var onChatComplete: ((ChatTurnOutcome) -> Void)?
    /// Preserves raw model-generated assistant output keyed by canonicalized
    /// `(cleanedContent, toolCalls)` so multi-turn agent prompts replay
    /// byte-identical assistant tokens and hit PocketMoE / llama.cpp prefix cache.
    private var rawAssistantCache: [String: String] = [:]
    private var rawAssistantOrder: [String] = []

    /// Workspace lives inside Documents/AgentWorkspace so iPad Files app can inspect/edit it.
    let workspaceURL: URL
    let dataDirURL: URL

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        workspaceURL = docs.appendingPathComponent("AgentWorkspace", isDirectory: true)
        dataDirURL = docs.appendingPathComponent("KimiHarnessData", isDirectory: true)
        try? FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: dataDirURL, withIntermediateDirectories: true)
        refreshMemoryReading()

        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleMemoryWarning()
        }
    }

    deinit {
        if let observer = memoryObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let handle {
            kimi_agent_destroy(handle)
        }
    }

    func refreshMemoryReading() {
        let bytes = os_proc_available_memory()
        let mb = Int(bytes / (1024 * 1024))
        DispatchQueue.main.async {
            self.availableMemoryMB = mb
        }
    }

    private func ensureHandle() -> OpaquePointer? {
        if let handle {
            let settings = AppSettings.shared
            let maxOut = settings.unlimitedMaxTokens ? 0 : min(max(256, settings.contextSize / 2), max(256, settings.maxTokens))
            if let raw = kimi_agent_update_limits(
                handle,
                UInt32(max(1024, settings.contextSize)),
                UInt32(maxOut),
                UInt8(min(95, max(40, settings.autoCompactPct)))
            ) {
                kimi_agent_free_string(raw)
            }
            registerHostTools(on: handle)
            return handle
        }

        let settings = AppSettings.shared
        let maxOut = settings.unlimitedMaxTokens ? 0 : min(max(256, settings.contextSize / 2), max(256, settings.maxTokens))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let modelLabel = LocalEngine.shared.loadedModelName
        let created = workspaceURL.path.withCString { wsPtr in
            dataDirURL.path.withCString { dataPtr in
                modelLabel.withCString { modelPtr in
                    kimi_agent_create(
                        wsPtr,
                        dataPtr,
                        modelPtr,
                        UInt32(max(1024, settings.contextSize)),
                        UInt32(maxOut),
                        3000,
                        4,
                        UInt8(min(95, max(40, settings.autoCompactPct))),
                        selfPtr,
                        kimiCompletionTrampoline,
                        kimiFreeTrampoline,
                        kimiEventTrampoline
                    )
                }
            }
        }
        handle = created
        if let created {
            registerHostTools(on: created)
        } else {
            let detail = kimi_agent_last_error().map { String(cString: $0) } ?? "unknown error"
            appLog("kimi_agent_create failed: \(detail)", source: "agent")
            DispatchQueue.main.async {
                self.lastError = "Failed to initialize Kimi Harness: \(detail)"
            }
        }
        return created
    }

    private func registerHostTools(on handle: OpaquePointer) {
        let disabled = AppSettings.shared.disabledAgentTools
        let toolsJSON = AgentToolExecutor.shared.hostToolSpecsJSON(disabledTools: disabled)
        let disabledBuiltinsJSON = AgentToolExecutor.shared.disabledBuiltinsJSON(disabledTools: disabled)
        let raw = toolsJSON.withCString { tPtr in
            disabledBuiltinsJSON.withCString { dPtr in
                kimi_agent_register_host_tools(handle, tPtr, dPtr, kimiToolTrampoline)
            }
        }
        if let raw {
            kimi_agent_free_string(raw)
        }
    }

    func syncToolRegistry() {
        queue.async {
            if let h = self.handle {
                self.registerHostTools(on: h)
            }
        }
    }

    // MARK: - Actions

    func refreshSessions() {
        queue.async {
            guard let h = self.ensureHandle(),
                  let raw = kimi_agent_list_sessions(h) else { return }
            let json = String(cString: raw)
            kimi_agent_free_string(raw)
            if let data = json.data(using: .utf8),
               let env = try? JSONDecoder().decode(Envelope<[SessionSummary]>.self, from: data),
               let items = env.data {
                DispatchQueue.main.async {
                    self.sessions = items
                    if self.activeSessionId == nil {
                        self.activeSessionId = items.first?.id
                    }
                    if let sid = self.activeSessionId {
                        self.refreshStatus(sessionId: sid)
                    }
                }
            }
        }
    }

    func refreshStatus(sessionId: String) {
        refreshMemoryReading()
        queue.async {
            guard let h = self.ensureHandle(),
                  let raw = sessionId.withCString({ kimi_agent_get_status(h, $0) }) else { return }
            let json = String(cString: raw)
            kimi_agent_free_string(raw)
            if let data = json.data(using: .utf8),
               let env = try? JSONDecoder().decode(Envelope<StatusSnapshot>.self, from: data),
               let snap = env.data {
                DispatchQueue.main.async {
                    self.status = snap
                    self.activeSessionId = snap.session_id
                }
            }
        }
    }

    /// Starts a fresh main-chat agent session and clears the KV cache.
    func resetChatSession() {
        chatSessionId = nil
        callbackLock.lock()
        rawAssistantCache.removeAll()
        rawAssistantOrder.removeAll()
        callbackLock.unlock()
        LocalEngine.shared.clearKVCache()
    }

    /// Runs a multi-turn tool-calling turn directly from the main Chat tab.
    /// Automatically starts a new Kimi Harness session on the first turn and
    /// resumes `chatSessionId` on subsequent turns so state capsule, SQLite
    /// history, and KV prefix cache persist across the conversation.
    func sendChatTurn(
        _ prompt: String,
        maxTurns: Int = 8,
        onTurnReset: @escaping () -> Void,
        onToken: @escaping (String) -> Void,
        onToolActivity: @escaping (String) -> Void,
        onComplete: @escaping (ChatTurnOutcome) -> Void
    ) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onComplete(ChatTurnOutcome(finalText: "", errorMessage: nil))
            return
        }
        guard !isRunning else {
            onComplete(ChatTurnOutcome(finalText: "", errorMessage: "An agent turn is already running."))
            return
        }
        guard LocalEngine.shared.isReady else {
            onComplete(ChatTurnOutcome(finalText: "", errorMessage: "Load a local GGUF / PocketMoE model first."))
            return
        }

        callbackLock.lock()
        chatTurnActive = true
        onChatTurnReset = onTurnReset
        onChatToken = onToken
        onChatToolActivity = onToolActivity
        onChatComplete = onComplete
        callbackLock.unlock()

        if let sid = chatSessionId {
            resume(sessionId: sid, followUp: trimmed, maxTurns: maxTurns)
        } else {
            runTask(trimmed, maxTurns: maxTurns)
        }
    }

    func runTask(_ task: String, maxTurns: Int = 8) {
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRunning else { return }
        guard LocalEngine.shared.isReady else {
            lastError = "Load a local model in the Chat tab first."
            return
        }
        isRunning = true
        lastError = nil
        liveOutput = ""
        refreshMemoryReading()

        AgentBackgroundCoordinator.shared.beginRun(
            sessionId: "pending",
            taskTitle: trimmed,
            modelName: LocalEngine.shared.loadedModelName,
            enableKeepAliveAudio: AppSettings.shared.keepAliveAudio
        ) { [weak self] in
            self?.stop()
            self?.compactNow(reason: "bg_expiration")
        }

        queue.async {
            guard let h = self.ensureHandle() else {
                DispatchQueue.main.async {
                    self.lastError = "Failed to initialize Kimi Harness."
                    self.isRunning = false
                }
                self.deliverChatCompletion(ChatTurnOutcome(
                    finalText: "",
                    errorMessage: self.lastError ?? "Failed to initialize Kimi Harness."
                ))
                AgentBackgroundCoordinator.shared.endRun(
                    finalStatus: "failed",
                    modelName: LocalEngine.shared.loadedModelName,
                    epoch: 0,
                    capsuleRev: 0,
                    promptTokens: 0,
                    cachedTokens: 0,
                    tokPerSec: 0,
                    freeMemoryMB: self.availableMemoryMB,
                    summary: "Failed to initialize harness"
                )
                return
            }
            let raw = trimmed.withCString { kimi_agent_run_task(h, $0, UInt32(maxTurns)) }
            self.finishRunResponse(raw)
        }
    }

    func resume(sessionId: String, followUp: String? = nil, maxTurns: Int = 8) {
        guard !isRunning else { return }
        guard LocalEngine.shared.isReady else {
            lastError = "Load a local model in the Chat tab first."
            return
        }
        isRunning = true
        lastError = nil
        liveOutput = ""
        refreshMemoryReading()

        AgentBackgroundCoordinator.shared.beginRun(
            sessionId: sessionId,
            taskTitle: followUp?.isEmpty == false ? (followUp ?? "Resumed task") : (status?.title ?? "Resumed task"),
            modelName: LocalEngine.shared.loadedModelName,
            enableKeepAliveAudio: AppSettings.shared.keepAliveAudio
        ) { [weak self] in
            self?.stop()
            self?.compactNow(reason: "bg_expiration")
        }

        queue.async {
            guard let h = self.ensureHandle() else {
                DispatchQueue.main.async { self.isRunning = false }
                self.deliverChatCompletion(ChatTurnOutcome(
                    finalText: "",
                    errorMessage: "Harness handle unavailable."
                ))
                AgentBackgroundCoordinator.shared.endRun(
                    finalStatus: "failed",
                    modelName: LocalEngine.shared.loadedModelName,
                    epoch: self.status?.epoch ?? 0,
                    capsuleRev: self.status?.capsule_revision ?? 0,
                    promptTokens: 0,
                    cachedTokens: 0,
                    tokPerSec: 0,
                    freeMemoryMB: self.availableMemoryMB,
                    summary: "Harness handle unavailable"
                )
                return
            }
            let prompt = followUp?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let raw = sessionId.withCString { sidPtr in
                prompt.withCString { pPtr in
                    kimi_agent_resume(h, sidPtr, pPtr, UInt32(maxTurns))
                }
            }
            self.finishRunResponse(raw)
        }
    }

    func compactNow(reason: String = "manual") {
        guard let sid = activeSessionId else { return }
        queue.async {
            guard let h = self.ensureHandle() else { return }
            let raw = sid.withCString { sidPtr in
                reason.withCString { rPtr in
                    kimi_agent_compact_now(h, sidPtr, rPtr)
                }
            }
            if let raw { kimi_agent_free_string(raw) }
            // Reset llama.cpp KV slots right alongside the epoch rollover so
            // freed attention memory is returned immediately and metrics stay honest.
            LocalEngine.shared.clearKVCache()
            self.appendEvent("compacted epoch (reason=\(reason)) + flushed KV cache")
            self.refreshStatus(sessionId: sid)
            self.refreshSessions()
        }
    }

    func searchHistory(query: String) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sid = activeSessionId, !q.isEmpty else {
            historyHits = []
            return
        }
        queue.async {
            guard let h = self.ensureHandle() else { return }
            let raw = sid.withCString { sidPtr in
                q.withCString { qPtr in
                    kimi_agent_search_history(h, sidPtr, qPtr, 8)
                }
            }
            guard let raw else { return }
            let json = String(cString: raw)
            kimi_agent_free_string(raw)
            if let data = json.data(using: .utf8),
               let env = try? JSONDecoder().decode(Envelope<[HistoryHit]>.self, from: data),
               let hits = env.data {
                DispatchQueue.main.async {
                    self.historyHits = hits
                }
            }
        }
    }

    func compactIfNeeded(reason: String) {
        guard let snap = status else { return }
        if snap.prompt_estimate >= snap.soft_limit {
            compactNow(reason: reason)
        }
    }

    func openDeepLink(sessionId: String) {
        pendingDeepLinkSessionId = sessionId
        activeSessionId = sessionId
        refreshSessions()
        refreshStatus(sessionId: sessionId)
    }

    func stop() {
        LocalEngine.shared.stop()
    }

    private func handleMemoryWarning() {
        refreshMemoryReading()
        KernariumLinuxEngine.shared.quiesceForBackground()
        #if POCKETMOE_STANDALONE
        if LocalEngine.shared.usesPocketMoE {
            // PocketMoE observes the same warning and releases expendable
            // slots first. Preserve the epoch and its verified token prefix.
            appendEvent("Memory warning. Trimming PocketMoE expert cache.")
            return
        }
        #endif
        appendEvent("iOS memory warning — auto-compacting & clearing KV cache")
        compactNow(reason: "ios_memory_warning")
    }

    private func appendEvent(_ line: String) {
        DispatchQueue.main.async {
            self.lastEvents.insert(line, at: 0)
            if self.lastEvents.count > 40 {
                self.lastEvents.removeLast(self.lastEvents.count - 40)
            }
        }
    }

    private func deliverChatCompletion(_ outcome: ChatTurnOutcome) {
        callbackLock.lock()
        let active = chatTurnActive
        let completion = onChatComplete
        chatTurnActive = false
        onChatTurnReset = nil
        onChatToken = nil
        onChatToolActivity = nil
        onChatComplete = nil
        callbackLock.unlock()
        guard active, let completion else { return }
        DispatchQueue.main.async {
            completion(outcome)
        }
    }

    private func emitChatToolActivity(_ line: String) {
        callbackLock.lock()
        let cb = onChatToolActivity
        callbackLock.unlock()
        guard let cb else { return }
        DispatchQueue.main.async { cb(line) }
    }

    private func finishRunResponse(_ raw: UnsafeMutablePointer<CChar>?) {
        defer {
            DispatchQueue.main.async {
                self.isRunning = false
                self.refreshMemoryReading()
            }
        }
        guard let raw else {
            DispatchQueue.main.async { self.lastError = "Null response from Kimi Harness." }
            deliverChatCompletion(ChatTurnOutcome(finalText: "", errorMessage: "Null response from Kimi Harness."))
            AgentBackgroundCoordinator.shared.endRun(
                finalStatus: "failed",
                modelName: LocalEngine.shared.loadedModelName,
                epoch: status?.epoch ?? 0,
                capsuleRev: status?.capsule_revision ?? 0,
                promptTokens: 0,
                cachedTokens: 0,
                tokPerSec: LocalEngine.shared.lastTokensPerSecond,
                freeMemoryMB: Int(os_proc_available_memory() / (1024 * 1024)),
                summary: "Null response"
            )
            return
        }
        let json = String(cString: raw)
        kimi_agent_free_string(raw)
        struct RunData: Decodable {
            let session_id: String
            let status: String
            let final_text: String?
            let error: String?
        }
        guard let data = json.data(using: .utf8),
              let env = try? JSONDecoder().decode(Envelope<RunData>.self, from: data) else {
            DispatchQueue.main.async { self.lastError = "Invalid JSON from Kimi Harness." }
            deliverChatCompletion(ChatTurnOutcome(finalText: "", errorMessage: "Invalid JSON from Kimi Harness."))
            AgentBackgroundCoordinator.shared.endRun(
                finalStatus: "failed",
                modelName: LocalEngine.shared.loadedModelName,
                epoch: status?.epoch ?? 0,
                capsuleRev: status?.capsule_revision ?? 0,
                promptTokens: 0,
                cachedTokens: 0,
                tokPerSec: LocalEngine.shared.lastTokensPerSecond,
                freeMemoryMB: Int(os_proc_available_memory() / (1024 * 1024)),
                summary: "Invalid response JSON"
            )
            return
        }
        if env.ok, let result = env.data {
            let finalText = result.final_text ?? ""
            callbackLock.lock()
            let wasChatTurn = chatTurnActive
            callbackLock.unlock()
            DispatchQueue.main.async {
                self.activeSessionId = result.session_id
                if wasChatTurn {
                    self.chatSessionId = result.session_id
                }
                if !finalText.isEmpty {
                    self.liveOutput = finalText
                }
                if let err = result.error {
                    self.lastError = err
                }
            }
            deliverChatCompletion(ChatTurnOutcome(finalText: finalText, errorMessage: result.error))
            refreshSessions()
            // Read final status synchronously on this worker queue so the ended
            // Live Activity banner shows the exact final epoch/rev/cache hit %.
            var finalEpoch = 1
            var finalRev = 0
            var finalPrompt = 0
            var finalCached = 0
            if let h = self.handle,
               let sRaw = result.session_id.withCString({ kimi_agent_get_status(h, $0) }) {
                let sJson = String(cString: sRaw)
                kimi_agent_free_string(sRaw)
                if let sData = sJson.data(using: .utf8),
                   let sEnv = try? JSONDecoder().decode(Envelope<StatusSnapshot>.self, from: sData),
                   let snap = sEnv.data {
                    finalEpoch = snap.epoch
                    finalRev = snap.capsule_revision
                    finalPrompt = snap.usage?.prompt_tokens ?? 0
                    finalCached = snap.usage?.cached_tokens ?? 0
                    DispatchQueue.main.async {
                        self.status = snap
                        self.activeSessionId = snap.session_id
                    }
                }
            }
            AgentBackgroundCoordinator.shared.endRun(
                finalStatus: result.status,
                modelName: LocalEngine.shared.loadedModelName,
                epoch: finalEpoch,
                capsuleRev: finalRev,
                promptTokens: finalPrompt,
                cachedTokens: finalCached,
                tokPerSec: LocalEngine.shared.lastTokensPerSecond,
                freeMemoryMB: Int(os_proc_available_memory() / (1024 * 1024)),
                summary: result.error ?? "Status: \(result.status)"
            )
        } else {
            let errMsg = env.error ?? "Agent run failed."
            DispatchQueue.main.async { self.lastError = errMsg }
            deliverChatCompletion(ChatTurnOutcome(finalText: "", errorMessage: errMsg))
            AgentBackgroundCoordinator.shared.endRun(
                finalStatus: "failed",
                modelName: LocalEngine.shared.loadedModelName,
                epoch: status?.epoch ?? 0,
                capsuleRev: status?.capsule_revision ?? 0,
                promptTokens: status?.usage?.prompt_tokens ?? 0,
                cachedTokens: status?.usage?.cached_tokens ?? 0,
                tokPerSec: LocalEngine.shared.lastTokensPerSecond,
                freeMemoryMB: Int(os_proc_available_memory() / (1024 * 1024)),
                summary: env.error ?? "Agent run failed"
            )
        }
    }

    // MARK: - In-Process Completion Callback

    fileprivate func handleCompletion(requestJSON: String) -> String {
        guard let data = requestJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let messages = obj["messages"] as? [[String: Any]] else {
            return encodeJSON(["ok": false, "error": "Invalid request JSON"])
        }

        let tools = (obj["tools"] as? [[String: Any]]) ?? []
        let settings = AppSettings.shared
        let requestedMax = (obj["max_tokens"] as? Int) ?? settings.effectiveMaxTokens
        let maxTokens = settings.unlimitedMaxTokens ? 0 : requestedMax
        let temperature = Float((obj["temperature"] as? Double) ?? settings.temperature)

        // Build deterministic chat pairs keeping the system prompt + sorted tool
        // manifest byte-identical across every turn in an epoch so LlamaBridge's
        // longest-common-prefix KV reuse hits near 100% of unchanged turns.
        var pairs: [[String]] = []
        var injectedTools = false
        let toolBlock = Self.renderToolBlock(tools: tools)
        for msg in messages {
            let role = (msg["role"] as? String) ?? "user"
            var content = (msg["content"] as? String) ?? ""
            if role == "system" && !injectedTools && !toolBlock.isEmpty {
                content = content + "\n\n" + toolBlock
                injectedTools = true
            } else if role == "assistant" {
                let toolCalls = msg["tool_calls"] as? [[String: Any]]
                let key = Self.assistantCacheKey(content: content, toolCalls: toolCalls)
                callbackLock.lock()
                let rawHit = rawAssistantCache[key]
                callbackLock.unlock()
                if let rawHit {
                    content = rawHit
                } else if let toolCalls, !toolCalls.isEmpty {
                    let serialized = toolCalls.compactMap { tc -> String? in
                        guard let fn = tc["function"] as? [String: Any],
                              let name = fn["name"] as? String,
                              let args = fn["arguments"] as? String else { return nil }
                        return "<tool_call>\n{\"name\":\"\(name)\",\"arguments\":\(args)}\n</tool_call>"
                    }.joined(separator: "\n")
                    content = content.isEmpty ? serialized : (content + "\n" + serialized)
                }
            } else if role == "tool" {
                let name = (msg["name"] as? String) ?? "tool"
                content = "<tool_response name=\"\(name)\">\n\(content)\n</tool_response>"
                pairs.append(["user", content])
                continue
            }
            pairs.append([role, content])
        }

        let prompt = LocalEngine.shared.applyTemplate(pairs: pairs)
            ?? pairs.map { "<|\($0[0])|>\n\($0[1])" }.joined(separator: "\n") + "\n<|assistant|>\n"

        callbackLock.lock()
        let turnResetCB = onChatTurnReset
        let tokenCB = onChatToken
        callbackLock.unlock()
        DispatchQueue.main.async {
            self.liveOutput = ""
            turnResetCB?()
        }
        let result = LocalEngine.shared.generateAgentTurnSync(
            prompt: prompt,
            maxTokens: maxTokens,
            temperature: temperature,
            topP: Float(settings.topP),
            topK: Int32(settings.topK)
        ) { piece in
            DispatchQueue.main.async {
                self.liveOutput.append(piece)
                tokenCB?(piece)
            }
        }

        if result.overflow {
            return encodeJSON([
                "ok": false,
                "context_overflow": true,
                "error": "Context window exceeded; requesting epoch rollover",
                "prompt_tokens": result.promptTokens,
                "cached_tokens": 0,
                "completion_tokens": 0,
            ])
        }
        guard result.ok else {
            return encodeJSON([
                "ok": false,
                "error": result.error ?? "Local inference failed",
            ])
        }

        let (cleanedText, parsedCalls) = Self.extractToolCalls(from: result.text)
        let cacheKey = Self.assistantCacheKey(content: cleanedText, toolCalls: parsedCalls.isEmpty ? nil : parsedCalls)
        callbackLock.lock()
        if rawAssistantCache[cacheKey] == nil {
            rawAssistantOrder.append(cacheKey)
            if rawAssistantOrder.count > 64 {
                let evicted = rawAssistantOrder.removeFirst()
                rawAssistantCache.removeValue(forKey: evicted)
            }
        }
        rawAssistantCache[cacheKey] = result.text
        callbackLock.unlock()
        let finishReason = parsedCalls.isEmpty ? "stop" : "tool_calls"
        if !parsedCalls.isEmpty {
            let names = parsedCalls.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
            if !names.isEmpty {
                emitChatToolActivity("Running \(names.joined(separator: ", "))")
            }
        }
        AgentBackgroundCoordinator.shared.updateRun(
            status: "running",
            modelName: LocalEngine.shared.loadedModelName,
            epoch: status?.epoch ?? 1,
            capsuleRev: status?.capsule_revision ?? 0,
            promptTokens: result.promptTokens,
            cachedTokens: result.cachedTokens,
            tokPerSec: LocalEngine.shared.lastTokensPerSecond,
            freeMemoryMB: Int(os_proc_available_memory() / (1024 * 1024)),
            stepSummary: parsedCalls.isEmpty ? "Drafting reply" : "Running \(parsedCalls.count) tool(s)"
        )
        return encodeJSON([
            "ok": true,
            "content": cleanedText.isEmpty ? NSNull() : cleanedText,
            "tool_calls": parsedCalls,
            "prompt_tokens": result.promptTokens,
            "cached_tokens": result.cachedTokens,
            "completion_tokens": result.generatedTokens,
            "finish_reason": finishReason,
            "context_overflow": false,
        ])
    }

    private static func assistantCacheKey(content: String, toolCalls: [[String: Any]]?) -> String {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let toolCalls, !toolCalls.isEmpty else {
            return "text:\(trimmed)"
        }
        let callsSig = toolCalls.compactMap { tc -> String? in
            guard let fn = tc["function"] as? [String: Any],
                  let name = fn["name"] as? String else { return nil }
            let args = (fn["arguments"] as? String) ?? ""
            return "\(name)=\(args)"
        }.joined(separator: "|")
        return "tc:\(trimmed)\u{1F}\(callsSig)"
    }

    private static func renderToolBlock(tools: [[String: Any]]) -> String {
        guard !tools.isEmpty,
              let jsonData = try? JSONSerialization.data(
                  withJSONObject: tools,
                  options: [.sortedKeys]
              ),
              let jsonStr = String(data: jsonData, encoding: .utf8) else {
            return ""
        }
        return """
        # Available tools
        When calling a tool, emit one or more blocks using this exact format:
        <tool_call>
        {"name":"tool_name","arguments":{...}}
        </tool_call>
        Do not wrap the JSON in markdown fences. Tool schemas (sorted):
        \(jsonStr)
        """
    }

    private static func extractToolCalls(from text: String) -> (String, [[String: Any]]) {
        let blockPattern = "<tool_call>([\\s\\S]*?)</tool_call>"
        guard let blockRegex = try? NSRegularExpression(pattern: blockPattern, options: [.caseInsensitive]) else {
            return (text, [])
        }
        let ns = text as NSString
        let matches = blockRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else {
            return (text, [])
        }

        var calls: [[String: Any]] = []
        func appendCall(name: String, arguments: Any) {
            let argsStr: String
            if let alreadyStr = arguments as? String {
                // Validate or normalize JSON string arguments.
                if let d = alreadyStr.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: d),
                   let norm = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
                   let s = String(data: norm, encoding: .utf8) {
                    argsStr = s
                } else {
                    argsStr = alreadyStr
                }
            } else {
                let d = (try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])) ?? Data("{}".utf8)
                argsStr = String(data: d, encoding: .utf8) ?? "{}"
            }
            calls.append([
                "id": "call_\(calls.count + 1)",
                "type": "function",
                "function": [
                    "name": name,
                    "arguments": argsStr,
                ],
            ])
        }

        for match in matches {
            var body = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            // Strip optional markdown code fences inside <tool_call>...</tool_call>.
            if body.hasPrefix("```") {
                if let nl = body.firstIndex(of: "\n") {
                    body = String(body[body.index(after: nl)...])
                }
                if body.hasSuffix("```") {
                    body = String(body.dropLast(3))
                }
                body = body.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            // Format 1: JSON object or array {"name": "...", "arguments": {...}}
            if let data = body.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) {
                if let obj = parsed as? [String: Any], let name = obj["name"] as? String {
                    appendCall(name: name, arguments: obj["arguments"] ?? [:])
                    continue
                }
                if let arr = parsed as? [[String: Any]] {
                    for obj in arr {
                        if let name = obj["name"] as? String {
                            appendCall(name: name, arguments: obj["arguments"] ?? [:])
                        }
                    }
                    continue
                }
            }

            // Format 2: Qwen3/Qwen4 XML <function=tool_name><parameter=k>v</parameter></function>
            if let fnRx = try? NSRegularExpression(pattern: "<function=([^>\\s]+)>([\\s\\S]*?)</function>", options: [.caseInsensitive]),
               let paramRx = try? NSRegularExpression(pattern: "<parameter=([^>\\s]+)>([\\s\\S]*?)</parameter>", options: [.caseInsensitive]) {
                let bns = body as NSString
                for fm in fnRx.matches(in: body, range: NSRange(location: 0, length: bns.length)) {
                    let fnName = bns.substring(with: fm.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                    let inner = bns.substring(with: fm.range(at: 2))
                    let ins = inner as NSString
                    var argMap: [String: Any] = [:]
                    for pm in paramRx.matches(in: inner, range: NSRange(location: 0, length: ins.length)) {
                        let key = ins.substring(with: pm.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                        let rawVal = ins.substring(with: pm.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                        if let vd = rawVal.data(using: .utf8),
                           let jsonVal = try? JSONSerialization.jsonObject(with: vd, options: [.fragmentsAllowed]) {
                            argMap[key] = jsonVal
                        } else {
                            argMap[key] = rawVal
                        }
                    }
                    if !fnName.isEmpty {
                        appendCall(name: fnName, arguments: argMap)
                    }
                }
            }
        }

        let stripped = blockRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: ""
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        return (stripped, calls)
    }

    private func encodeJSON(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let s = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"error\":\"json_encode\"}"
        }
        return s
    }

    fileprivate func handleEvent(json: String) {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = obj["kind"] as? String else { return }
        if let payload = obj["data"] as? [String: Any],
           let name = (payload["name"] as? String) ?? (payload["tool"] as? String) {
            if let preview = payload["args_preview"] as? String, !preview.isEmpty {
                let line = "\(kind): \(name) \(String(preview.prefix(80)))"
                appendEvent(line)
                emitChatToolActivity("\(name): \(String(preview.prefix(64)))")
                return
            }
            if let status = payload["status"] as? String {
                let line = "\(kind): \(name) [\(status)]"
                appendEvent(line)
                emitChatToolActivity("\(name) [\(status)]")
                return
            }
            appendEvent("\(kind): \(name)")
            emitChatToolActivity(name)
            return
        }
        appendEvent(kind)
        if kind.contains("compact") {
            emitChatToolActivity("Compacted context epoch")
        }
    }

    fileprivate func handleHostTool(name: String, argsJSON: String) -> String {
        let outcome = AgentToolExecutor.shared.execute(name: name, argsJSON: argsJSON)
        return encodeJSON([
            "content": outcome.content,
            "is_error": outcome.isError,
        ])
    }

    private struct Envelope<T: Decodable>: Decodable {
        let ok: Bool
        let data: T?
        let error: String?
    }
}

private func kimiCompletionTrampoline(
    userCtx: UnsafeMutableRawPointer?,
    requestJSON: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? {
    guard let userCtx, let requestJSON else { return nil }
    let engine = Unmanaged<KimiAgentEngine>.fromOpaque(userCtx).takeUnretainedValue()
    let req = String(cString: requestJSON)
    let resp = engine.handleCompletion(requestJSON: req)
    return strdup(resp)
}

private func kimiFreeTrampoline(ptr: UnsafeMutablePointer<CChar>?) {
    if let ptr { free(ptr) }
}

private func kimiEventTrampoline(
    userCtx: UnsafeMutableRawPointer?,
    eventJSON: UnsafePointer<CChar>?
) {
    guard let userCtx, let eventJSON else { return }
    let engine = Unmanaged<KimiAgentEngine>.fromOpaque(userCtx).takeUnretainedValue()
    engine.handleEvent(json: String(cString: eventJSON))
}

private func kimiToolTrampoline(
    userCtx: UnsafeMutableRawPointer?,
    toolName: UnsafePointer<CChar>?,
    argsJSON: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? {
    guard let userCtx, let toolName, let argsJSON else { return nil }
    let engine = Unmanaged<KimiAgentEngine>.fromOpaque(userCtx).takeUnretainedValue()
    let name = String(cString: toolName)
    let args = String(cString: argsJSON)
    let resp = engine.handleHostTool(name: name, argsJSON: args)
    return strdup(resp)
}
