import Foundation
#if canImport(ActivityKit)
import ActivityKit

/// Live Activity attributes for active model downloads & `.ple1` compaction
/// (`ModelStore` -> `PocketLiveActivityManager` -> `ModelDownloadLiveActivityWidget`).
public struct ModelDownloadActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        /// downloading | compacting | completed | failed
        public var status: String
        public var currentItem: String
        public var progress: Double
        public var activeCount: Int
        public var detail: String

        public init(
            status: String,
            currentItem: String,
            progress: Double,
            activeCount: Int,
            detail: String
        ) {
            self.status = status
            self.currentItem = currentItem
            self.progress = progress
            self.activeCount = activeCount
            self.detail = detail
        }

        public var progressPercent: Int {
            Int((min(max(progress, 0), 1) * 100.0).rounded())
        }
    }

    public var title: String

    public init(title: String = "Model Downloads") {
        self.title = title
    }
}

/// Live Activity attributes for running local models (Chat llama.cpp / PocketMoE,
/// MLX LLM, and Audio Studio Long Audio / Voice Cloning).
public struct ModelRunActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        /// loading | running | completed | failed
        public var status: String
        public var modelName: String
        public var metricPrimary: String
        public var metricSecondary: String
        public var progress: Double?
        public var detail: String

        public init(
            status: String,
            modelName: String,
            metricPrimary: String,
            metricSecondary: String,
            progress: Double? = nil,
            detail: String = ""
        ) {
            self.status = status
            self.modelName = modelName
            self.metricPrimary = metricPrimary
            self.metricSecondary = metricSecondary
            self.progress = progress
            self.detail = detail
        }
    }

    /// "Chat" | "PocketMoE" | "MLX" | "Audio"
    public var engineKind: String
    /// Deep-link host ("chat" | "audio" | "models")
    public var targetTab: String

    public init(engineKind: String, targetTab: String) {
        self.engineKind = engineKind
        self.targetTab = targetTab
    }
}
#endif
