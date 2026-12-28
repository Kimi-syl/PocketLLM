import ActivityKit
import SwiftUI
import WidgetKit

@main
struct PocketLLMLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        AgentLiveActivityWidget()
        ModelDownloadLiveActivityWidget()
        ModelRunLiveActivityWidget()
    }
}

// MARK: - 1. Kimi Agent Live Activity

struct AgentLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AgentActivityAttributes.self) { context in
            lockScreenView(context: context)
                .widgetURL(URL(string: "pocketllm://agent?session=\(context.attributes.sessionId)"))
                .activityBackgroundTint(Color.black.opacity(0.86))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(statusLabel(context.state.status))
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(statusColor(context.state.status))
                        Text(context.state.modelName)
                            .font(.caption2.monospaced())
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(String(format: "%.1f tok/s", context.state.tokPerSec))
                            .font(.caption.monospaced().weight(.semibold))
                        Text("KV \(context.state.cacheHitPercent)%")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(context.attributes.taskTitle)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        HStack(spacing: 10) {
                            Text("ep \(context.state.epoch) · rev \(context.state.capsuleRev)")
                            Text("\(context.state.freeMemoryMB) MB free")
                            Spacer()
                            Text(context.state.stepSummary)
                                .lineLimit(1)
                        }
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    }
                }
            } compactLeading: {
                Image(systemName: iconName(context.state.status))
                    .foregroundStyle(statusColor(context.state.status))
            } compactTrailing: {
                Text(String(format: "%.0ft/s", context.state.tokPerSec))
                    .font(.caption2.monospaced().weight(.semibold))
            } minimal: {
                Image(systemName: iconName(context.state.status))
                    .foregroundStyle(statusColor(context.state.status))
            }
            .widgetURL(URL(string: "pocketllm://agent?session=\(context.attributes.sessionId)"))
        }
    }

    @ViewBuilder
    private func lockScreenView(context: ActivityViewContext<AgentActivityAttributes>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(statusLabel(context.state.status), systemImage: iconName(context.state.status))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(statusColor(context.state.status))
                Spacer()
                Text(String(format: "%.1f tok/s · KV %d%%", context.state.tokPerSec, context.state.cacheHitPercent))
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(.white)
            }
            Text(context.attributes.taskTitle)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .lineLimit(1)
            HStack(spacing: 10) {
                Text(context.state.modelName)
                Text("ep \(context.state.epoch) · rev \(context.state.capsuleRev)")
                Text("\(context.state.freeMemoryMB) MB free")
                Spacer()
            }
            .font(.caption2.monospaced())
            .foregroundStyle(.white.opacity(0.72))
            if !context.state.stepSummary.isEmpty {
                Text(context.state.stepSummary)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
        }
        .padding(14)
    }

    private func statusLabel(_ status: String) -> String {
        switch status {
        case "running": return "Running"
        case "compacting": return "Compacting"
        case "paused": return "Paused (Saved)"
        case "completed": return "Completed"
        case "failed": return "Failed"
        default: return status.capitalized
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "running": return .green
        case "compacting": return .orange
        case "paused": return .yellow
        case "completed": return .cyan
        case "failed": return .red
        default: return .gray
        }
    }

    private func iconName(_ status: String) -> String {
        switch status {
        case "running": return "cpu"
        case "compacting": return "arrow.triangle.2.circlepath"
        case "paused": return "pause.circle.fill"
        case "completed": return "checkmark.circle.fill"
        case "failed": return "exclamationmark.triangle.fill"
        default: return "cpu"
        }
    }
}

// MARK: - 2. Model Download Live Activity

struct ModelDownloadLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ModelDownloadActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(downloadStatusLabel(context.state.status), systemImage: downloadIcon(context.state.status))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(downloadColor(context.state.status))
                    Spacer()
                    Text("\(context.state.progressPercent)%")
                        .font(.caption.monospacedDigit().weight(.bold))
                        .foregroundStyle(.white)
                }
                Text(context.state.currentItem)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                ProgressView(value: min(max(context.state.progress, 0), 1))
                    .tint(downloadColor(context.state.status))
                if !context.state.detail.isEmpty {
                    Text(context.state.detail)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }
            }
            .padding(14)
            .widgetURL(URL(string: "pocketllm://models"))
            .activityBackgroundTint(Color.black.opacity(0.86))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(downloadStatusLabel(context.state.status), systemImage: downloadIcon(context.state.status))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(downloadColor(context.state.status))
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(context.state.progressPercent)%")
                        .font(.caption.monospacedDigit().weight(.bold))
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(context.state.currentItem)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        ProgressView(value: min(max(context.state.progress, 0), 1))
                            .tint(downloadColor(context.state.status))
                        if !context.state.detail.isEmpty {
                            Text(context.state.detail)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            } compactLeading: {
                Image(systemName: downloadIcon(context.state.status))
                    .foregroundStyle(downloadColor(context.state.status))
            } compactTrailing: {
                Text("\(context.state.progressPercent)%")
                    .font(.caption2.monospacedDigit().weight(.semibold))
            } minimal: {
                Image(systemName: downloadIcon(context.state.status))
                    .foregroundStyle(downloadColor(context.state.status))
            }
            .widgetURL(URL(string: "pocketllm://models"))
        }
    }

    private func downloadStatusLabel(_ status: String) -> String {
        switch status {
        case "downloading": return "Downloading"
        case "compacting": return "Compacting"
        case "completed": return "Downloaded"
        case "failed": return "Download Failed"
        default: return status.capitalized
        }
    }

    private func downloadColor(_ status: String) -> Color {
        switch status {
        case "downloading": return .blue
        case "compacting": return .orange
        case "completed": return .green
        case "failed": return .red
        default: return .cyan
        }
    }

    private func downloadIcon(_ status: String) -> String {
        switch status {
        case "downloading": return "arrow.down.circle.fill"
        case "compacting": return "archivebox.fill"
        case "completed": return "checkmark.circle.fill"
        case "failed": return "exclamationmark.triangle.fill"
        default: return "arrow.down.circle"
        }
    }
}

// MARK: - 3. Running Model Live Activity (Chat / PocketMoE / MLX / Audio Studio)

struct ModelRunLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ModelRunActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("\(context.attributes.engineKind) · \(runStatusLabel(context.state.status))",
                          systemImage: runIcon(engineKind: context.attributes.engineKind, status: context.state.status))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(runColor(context.state.status))
                    Spacer()
                    Text(context.state.metricPrimary)
                        .font(.caption.monospaced().weight(.bold))
                        .foregroundStyle(.white)
                }
                Text(context.state.modelName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let prog = context.state.progress {
                    ProgressView(value: min(max(prog, 0), 1))
                        .tint(runColor(context.state.status))
                }
                HStack {
                    Text(context.state.metricSecondary)
                    Spacer()
                    if !context.state.detail.isEmpty {
                        Text(context.state.detail)
                            .lineLimit(1)
                    }
                }
                .font(.caption2.monospaced())
                .foregroundStyle(.white.opacity(0.72))
            }
            .padding(14)
            .widgetURL(URL(string: "pocketllm://\(context.attributes.targetTab)"))
            .activityBackgroundTint(Color.black.opacity(0.86))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.attributes.engineKind)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(runColor(context.state.status))
                        Text(context.state.modelName)
                            .font(.caption2.monospaced())
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.metricPrimary)
                        .font(.caption.monospaced().weight(.semibold))
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let prog = context.state.progress {
                            ProgressView(value: min(max(prog, 0), 1))
                                .tint(runColor(context.state.status))
                        }
                        HStack {
                            Text(context.state.metricSecondary)
                            Spacer()
                            if !context.state.detail.isEmpty {
                                Text(context.state.detail)
                                    .lineLimit(1)
                            }
                        }
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    }
                }
            } compactLeading: {
                Image(systemName: runIcon(engineKind: context.attributes.engineKind, status: context.state.status))
                    .foregroundStyle(runColor(context.state.status))
            } compactTrailing: {
                Text(context.state.metricPrimary)
                    .font(.caption2.monospaced().weight(.semibold))
                    .lineLimit(1)
            } minimal: {
                Image(systemName: runIcon(engineKind: context.attributes.engineKind, status: context.state.status))
                    .foregroundStyle(runColor(context.state.status))
            }
            .widgetURL(URL(string: "pocketllm://\(context.attributes.targetTab)"))
        }
    }

    private func runStatusLabel(_ status: String) -> String {
        switch status {
        case "loading": return "Loading"
        case "running": return "Running"
        case "completed": return "Done"
        case "failed": return "Failed"
        default: return status.capitalized
        }
    }

    private func runColor(_ status: String) -> Color {
        switch status {
        case "loading": return .orange
        case "running": return .green
        case "completed": return .cyan
        case "failed": return .red
        default: return .gray
        }
    }

    private func runIcon(engineKind: String, status: String) -> String {
        if status == "completed" { return "checkmark.circle.fill" }
        if status == "failed" { return "exclamationmark.triangle.fill" }
        if engineKind == "Audio" { return "waveform" }
        return "cpu"
    }
}
