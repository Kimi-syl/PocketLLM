import ActivityKit
import SwiftUI
import WidgetKit

@main
struct PocketLLMLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        AgentLiveActivityWidget()
    }
}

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
