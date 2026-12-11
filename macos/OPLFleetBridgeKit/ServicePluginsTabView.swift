#if os(macOS)
import OPLMacMenuBarKit
import SwiftUI

public struct ServicePluginsTabView: View {
    public let plugins: [ServicePluginRuntimeStatus]
    public let onToggle: (String, Bool) -> Void
    public let onRestart: (String) -> Void
    public let onRunNow: (String) -> Void
    public let onOpenLog: (String) -> Void
    public let onOpenFolder: () -> Void
    public let onRefresh: () -> Void

    @State private var isResidentExpanded = true
    @State private var isScheduledExpanded = false
    @Environment(\.colorScheme) private var colorScheme

    public init(
        plugins: [ServicePluginRuntimeStatus],
        onToggle: @escaping (String, Bool) -> Void,
        onRestart: @escaping (String) -> Void,
        onRunNow: @escaping (String) -> Void,
        onOpenLog: @escaping (String) -> Void,
        onOpenFolder: @escaping () -> Void,
        onRefresh: @escaping () -> Void
    ) {
        self.plugins = plugins
        self.onToggle = onToggle
        self.onRestart = onRestart
        self.onRunNow = onRunNow
        self.onOpenLog = onOpenLog
        self.onOpenFolder = onOpenFolder
        self.onRefresh = onRefresh
    }

    private var residentPlugins: [ServicePluginRuntimeStatus] {
        plugins.filter { $0.category != .scheduled }
    }

    private var scheduledPlugins: [ServicePluginRuntimeStatus] {
        plugins.filter { $0.category == .scheduled }
    }

    private var attentionPlugins: [ServicePluginRuntimeStatus] {
        plugins.filter { $0.enabled && $0.state.isAttention }
    }

    private var enabledCount: Int {
        plugins.filter(\.enabled).count
    }

    private var healthyEnabledCount: Int {
        plugins.filter { $0.enabled && $0.state == .healthy }.count
    }

    private var accentColor: Color {
        colorScheme == .dark ? .mint : .green
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            summaryCard

            if !attentionPlugins.isEmpty {
                attentionCard
            }

            if !residentPlugins.isEmpty {
                OPLMenuBarCollapsibleSection(
                    title: "常驻与工具插件",
                    systemImage: "square.stack.3d.up",
                    summary: residentSummaryText,
                    statusColor: residentPlugins.contains(where: { $0.enabled && $0.state.isAttention }) ? .red : accentColor,
                    iconTint: accentColor,
                    cardStyle: true,
                    attentionOnlyDot: true,
                    isExpanded: $isResidentExpanded
                ) {
                    VStack(spacing: 6) {
                        ForEach(residentPlugins) { plugin in
                            pluginRow(plugin)
                        }
                    }
                }
            }

            if !scheduledPlugins.isEmpty {
                OPLMenuBarCollapsibleSection(
                    title: "定时运维作业",
                    systemImage: "clock.arrow.circlepath",
                    summary: scheduledSummaryText,
                    statusColor: scheduledPlugins.contains(where: { $0.enabled && $0.state.isAttention }) ? .red : .blue,
                    iconTint: .blue,
                    cardStyle: true,
                    attentionOnlyDot: true,
                    isExpanded: Binding(
                        get: { isScheduledExpanded || scheduledPlugins.contains(where: { $0.enabled && $0.state.isAttention }) },
                        set: { isScheduledExpanded = $0 }
                    )
                ) {
                    VStack(spacing: 6) {
                        ForEach(scheduledPlugins) { plugin in
                            pluginRow(plugin)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    private var summaryCard: some View {
        let attentionCount = attentionPlugins.count
        let tint: Color = attentionCount > 0 ? .orange : accentColor
        return HStack(spacing: 10) {
            OPLMenuBarSymbolIcon(
                systemImage: attentionCount > 0 ? "exclamationmark.triangle.fill" : "checkmark.seal.fill",
                tint: tint
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(attentionCount > 0 ? "本机服务异常（\(attentionCount) 项）" : "本机服务插件全部就绪")
                    .font(.subheadline.weight(.semibold))
                Text("已启用 \(enabledCount)/\(plugins.count) · 健康 \(healthyEnabledCount)/\(enabledCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            HStack(spacing: 6) {
                compactIconButton(systemImage: "arrow.clockwise", helpText: "立即探活刷新", action: onRefresh)
                compactIconButton(systemImage: "folder", helpText: "打开插件清单目录", action: onOpenFolder)
            }
        }
        .padding(10)
        .oplMenuBarCard(tint: tint, cornerRadius: 11)
    }

    private var attentionCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                Text("异常置顶（\(attentionPlugins.count)）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
            }
            ForEach(attentionPlugins) { plugin in
                HStack(spacing: 8) {
                    statusDot(for: plugin)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(plugin.title)
                            .font(.caption.weight(.semibold))
                        Text(plugin.detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    if plugin.canRestart {
                        Button("重启") { onRestart(plugin.id) }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.mini)
                    } else if plugin.canRunNow {
                        Button("运行") { onRunNow(plugin.id) }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.mini)
                    }
                    if plugin.logPath != nil {
                        compactIconButton(systemImage: "doc.text", helpText: "查看日志") {
                            onOpenLog(plugin.id)
                        }
                    }
                }
                .padding(.vertical, 3)
            }
        }
        .padding(9)
        .oplMenuBarCard(tint: .red, cornerRadius: 10)
    }

    private func pluginRow(_ plugin: ServicePluginRuntimeStatus) -> some View {
        let isDark = colorScheme == .dark
        return HStack(alignment: .center, spacing: 8) {
            statusDot(for: plugin)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 5) {
                    Text(plugin.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(plugin.enabled ? .primary : .secondary)
                        .lineLimit(1)
                    Text(plugin.driver.badgeTitle)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            (isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)),
                            in: Capsule()
                        )
                }
                Text(plugin.detail.isEmpty ? plugin.summary : plugin.detail)
                    .font(.caption2)
                    .foregroundStyle(plugin.state.isAttention && plugin.enabled ? .orange : .secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 4)

            HStack(spacing: 5) {
                if plugin.enabled && plugin.canRunNow {
                    compactIconButton(systemImage: "play.fill", helpText: "立即执行") {
                        onRunNow(plugin.id)
                    }
                } else if plugin.enabled && plugin.canRestart {
                    compactIconButton(systemImage: "arrow.clockwise", helpText: "重启服务") {
                        onRestart(plugin.id)
                    }
                }
                if plugin.logPath != nil {
                    compactIconButton(systemImage: "doc.text", helpText: "查看日志") {
                        onOpenLog(plugin.id)
                    }
                }
                Toggle(plugin.title, isOn: Binding(
                    get: { plugin.enabled },
                    set: { onToggle(plugin.id, $0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .fill(isDark ? Color.white.opacity(0.04) : Color.black.opacity(0.028))
        )
    }

    private func compactIconButton(systemImage: String, helpText: String, action: @escaping () -> Void) -> some View {
        let isDark = colorScheme == .dark
        return Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .background(
                    (isDark ? Color.white.opacity(0.07) : Color.white),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.08), lineWidth: 0.6)
                }
        }
        .buttonStyle(.plain)
        .help(helpText)
    }

    private func statusDot(for plugin: ServicePluginRuntimeStatus) -> some View {
        let color: Color = {
            if !plugin.enabled { return .secondary.opacity(0.55) }
            switch plugin.state {
            case .healthy: return .green
            case .degraded, .starting: return .orange
            case .failed: return .red
            case .stopped: return .secondary
            }
        }()
        return Circle()
            .fill(color)
            .frame(width: 7, height: 7)
    }

    private var residentSummaryText: String {
        let enabled = residentPlugins.filter(\.enabled)
        let healthy = enabled.filter { $0.state == .healthy }.count
        return "健康 \(healthy)/\(enabled.count)"
    }

    private var scheduledSummaryText: String {
        let enabled = scheduledPlugins.filter(\.enabled)
        let healthy = enabled.filter { $0.state == .healthy }.count
        return "最近通过 \(healthy)/\(enabled.count)"
    }
}
#endif
