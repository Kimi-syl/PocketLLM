import Foundation
#if canImport(ActivityKit)
import ActivityKit

/// Shared ActivityKit payload for Kimi Agent Live Activities on iPadOS / iOS.
///
/// Compiled into both `PocketLLM` and `PocketLLMLiveActivity`.
/// Note: Live Activities display live status on the Lock Screen / Dynamic Island
/// and offer one-tap deep-link resume (`pocketllm://agent?session=...`), while
/// actual background survival is handled by `AgentBackgroundCoordinator`.
public struct AgentActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        /// running | compacting | paused | completed | failed
        public var status: String
        public var modelName: String
        public var epoch: Int
        public var capsuleRev: Int
        public var promptTokens: Int
        public var cachedTokens: Int
        public var tokPerSec: Double
        public var freeMemoryMB: Int
        public var stepSummary: String

        public init(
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
            self.status = status
            self.modelName = modelName
            self.epoch = epoch
            self.capsuleRev = capsuleRev
            self.promptTokens = promptTokens
            self.cachedTokens = cachedTokens
            self.tokPerSec = tokPerSec
            self.freeMemoryMB = freeMemoryMB
            self.stepSummary = stepSummary
        }

        public var cacheHitPercent: Int {
            guard promptTokens > 0 else { return 0 }
            return Int(((Double(cachedTokens) / Double(promptTokens)) * 100.0).rounded())
        }
    }

    public var sessionId: String
    public var taskTitle: String

    public init(sessionId: String, taskTitle: String) {
        self.sessionId = sessionId
        self.taskTitle = taskTitle
    }
}
#endif
