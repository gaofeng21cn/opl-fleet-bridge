#if os(macOS)
import AppKit
import CoreImage.CIFilterBuiltins
import OPLMacMenuBarKit
import OPLFleetBridgeKit
import SwiftUI

public extension Notification.Name {
    static let fleetBridgeOpenTab = Notification.Name("OPLFleetBridgeOpenTab")
    static let fleetBridgeOpenPluginCenter = Notification.Name("OPLFleetBridgeOpenPluginCenter")
}

private struct BridgeTabHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private extension FleetBridgeTab {
    func accentTint(for scheme: ColorScheme) -> Color {
        switch self {
        case .fuel:
            return scheme == .dark ? .cyan : .blue
        case .link:
            return scheme == .dark
                ? Color(red: 0.220, green: 0.741, blue: 0.973)
                : Color(red: 0.012, green: 0.412, blue: 0.631)
        case .fleet:
            return .teal
        case .services:
            return scheme == .dark ? .mint : .green
        }
    }
}

public typealias FleetBridgeStripLabel = OPLFleetBridgeKit.FleetBridgeStripLabel

/// Left-aligned wrapping flow layout for metadata pills so dense badge rows wrap cleanly
/// instead of forcing parent HStacks/ScrollViews wider than the 408pt popover.
struct BridgePillFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 4
    var verticalSpacing: CGFloat = 4

    private struct RowElement {
        let index: Int
        let size: CGSize
    }

    private struct Row {
        var elements: [RowElement] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeRows(maxWidth: CGFloat?, subviews: Subviews) -> [Row] {
        guard !subviews.isEmpty else { return [] }
        let limit: CGFloat? = {
            guard let maxWidth, maxWidth.isFinite, maxWidth > 0 else { return nil }
            return maxWidth
        }()

        var rows: [Row] = []
        var current = Row()

        for index in subviews.indices {
            let subview = subviews[index]
            let natural = subview.sizeThatFits(.unspecified)
            let fitted: CGSize
            if let limit {
                if !current.elements.isEmpty && (current.width + horizontalSpacing + natural.width > limit + 0.5) {
                    rows.append(current)
                    current = Row()
                }
                if natural.width > limit {
                    let clamped = subview.sizeThatFits(ProposedViewSize(width: limit, height: nil))
                    fitted = CGSize(width: min(limit, clamped.width), height: clamped.height)
                } else {
                    fitted = natural
                }
            } else {
                fitted = natural
            }

            let gap = current.elements.isEmpty ? 0 : horizontalSpacing
            current.elements.append(RowElement(index: index, size: fitted))
            current.width += gap + fitted.width
            current.height = max(current.height, fitted.height)
        }

        if !current.elements.isEmpty {
            rows.append(current)
        }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = computeRows(maxWidth: proposal.width, subviews: subviews)
        guard !rows.isEmpty else { return .zero }
        let maxRowWidth = rows.map(\.width).max() ?? 0
        let totalHeight = rows.reduce(CGFloat(0)) { $0 + $1.height }
            + CGFloat(max(0, rows.count - 1)) * verticalSpacing
        if let proposedWidth = proposal.width, proposedWidth.isFinite {
            return CGSize(width: min(proposedWidth, maxRowWidth), height: totalHeight)
        }
        return CGSize(width: maxRowWidth, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = computeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for element in row.elements {
                let yOffset = floor((row.height - element.size.height) * 0.5)
                subviews[element.index].place(
                    at: CGPoint(x: x, y: y + yOffset),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(element.size)
                )
                x += element.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }
}

/// Bound both horizontal and vertical dimensions before MenuBarKit wraps the surface.
/// Clamping header, scroll document, and footer to `surfaceWidth` prevents any wide child
/// inside ScrollView from stretching the outer VStack and clipping both edges symmetrically.
struct BridgePopoverLayout<Header: View, Content: View, Footer: View>: View {
    static var surfaceWidth: CGFloat { 408 }
    let accentTint: Color
    let heightLimit: CGFloat
    @ViewBuilder let header: Header
    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer
    @State private var contentHeight: CGFloat?

    var body: some View {
        let width = Self.surfaceWidth
        let maximumHeight: CGFloat = 680
        let preferredHeight = min(contentHeight ?? maximumHeight, maximumHeight)
        VStack(alignment: .leading, spacing: 0) {
            header
                .frame(width: width, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView(.vertical, showsIndicators: false) {
                content
                    .frame(width: width, alignment: .leading)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(key: BridgeTabHeightKey.self, value: proxy.size.height)
                        }
                    }
            }
            .frame(width: width)
            .onPreferenceChange(BridgeTabHeightKey.self) { contentHeight = $0 }
            .frame(minHeight: 0, idealHeight: preferredHeight, maxHeight: preferredHeight)
            .layoutPriority(-1)
            footer
                .frame(width: width, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: width)
        .frame(maxHeight: heightLimit)
        .clipped()
        .oplMenuBarSurface(width: width, accentTint: accentTint)
    }
}

public struct FleetBridgeUnifiedPopover<ExtraDiagnostics: View>: View {
    // Match OPLPopoverSizingHostingController.syncPopoverSize() in MenuBarKit 0.10.1.
    public static func computePopoverHeightLimit(screen: NSScreen? = nil) -> CGFloat {
        let baseHeight = [NSScreen.main?.visibleFrame.height, screen?.visibleFrame.height]
            .compactMap { $0 }
            .min() ?? 900
        return max(360, floor(baseHeight * 0.85))
    }

    public static func compactBannerMessage(_ raw: String, maxCharacters: Int = 180) -> String? {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        guard maxCharacters > 1, collapsed.count > maxCharacters else { return collapsed }
        return String(collapsed.prefix(maxCharacters - 1)) + "…"
    }

    @State private var heightLimit = Self.computePopoverHeightLimit()
    public let state: FleetBridgeState
    @Binding public var selectedTab: FleetBridgeTab
    @ObservedObject public var updater: OPLAppUpdater
    public let appName: String
    public let versionLabel: String?
    public let onSendAction: (FleetBridgeActionCommand) -> Void
    public let onToggleCooperation: (Bool) -> Void
    public let onSelectStripMode: ((FleetBridgeStripMode) -> Void)?
    public let onSelectKeepAwakeMode: ((FleetBridgeKeepAwakeMode) -> Void)?
    public let onToggleNotifications: (Bool) -> Void
    public let notificationsEnabled: Bool
    public let onRefresh: () -> Void
    public let isRefreshing: Bool
    public let onPluginsChanged: ((FleetBridgePreferences) -> Void)?
    public let onToggleServicePlugin: ((String, Bool) -> Void)?
    public let onRestartServicePlugin: ((String) -> Void)?
    public let onRunServicePluginNow: ((String) -> Void)?
    public let onOpenServicePluginWebUI: ((String) -> Void)?
    public let onOpenServicePluginLog: ((String) -> Void)?
    public let onOpenServicePluginsFolder: (() -> Void)?
    public let pluginStatus: [FleetBridgePluginID: String]
    public let actionMessage: String?
    public let actionError: String?
    public let onDismissActionMessage: (() -> Void)?
    public let onDismissActionError: (() -> Void)?
    public let maxPopoverHeight: CGFloat?
    private let preferencesBus: FleetBridgeBus
    @State private var showsPlugins = false
    @State private var copiedGeminiPrompt = false
    @State private var preferencesError: String?
    public let onQuit: () -> Void
    private let extraDiagnostics: ExtraDiagnostics
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme

    public init(
        state: FleetBridgeState,
        selectedTab: Binding<FleetBridgeTab>,
        updater: OPLAppUpdater,
        appName: String,
        versionLabel: String? = nil,
        notificationsEnabled: Bool = true,
        onSendAction: @escaping (FleetBridgeActionCommand) -> Void,
        onToggleCooperation: @escaping (Bool) -> Void,
        onSelectStripMode: ((FleetBridgeStripMode) -> Void)? = nil,
        onSelectKeepAwakeMode: ((FleetBridgeKeepAwakeMode) -> Void)? = nil,
        onToggleNotifications: @escaping (Bool) -> Void,
        onRefresh: @escaping () -> Void,
        onQuit: @escaping () -> Void,
        isRefreshing: Bool = false,
        preferencesBus: FleetBridgeBus = FleetBridgeBus(),
        pluginStatus: [FleetBridgePluginID: String] = [:],
        onPluginsChanged: ((FleetBridgePreferences) -> Void)? = nil,
        onToggleServicePlugin: ((String, Bool) -> Void)? = nil,
        onRestartServicePlugin: ((String) -> Void)? = nil,
        onRunServicePluginNow: ((String) -> Void)? = nil,
        onOpenServicePluginWebUI: ((String) -> Void)? = nil,
        onOpenServicePluginLog: ((String) -> Void)? = nil,
        onOpenServicePluginsFolder: (() -> Void)? = nil,
        actionMessage: String? = nil,
        actionError: String? = nil,
        onDismissActionMessage: (() -> Void)? = nil,
        onDismissActionError: (() -> Void)? = nil,
        maxPopoverHeight: CGFloat? = nil,
        @ViewBuilder extraDiagnostics: () -> ExtraDiagnostics
    ) {
        self.state = state
        self._selectedTab = selectedTab
        self.updater = updater
        self.appName = appName
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        self.versionLabel = versionLabel ?? (
            Bundle.main.bundleIdentifier == "io.github.gaofeng21cn.opl-fleet-bridge"
                ? "OPL Fleet Bridge v\(shortVersion ?? "1.0.0")"
                : "Fleet Bridge v0.8.2" + (shortVersion.map { " · \($0)" } ?? "")
        )
        self.preferencesBus = preferencesBus
        self.pluginStatus = pluginStatus
        self.actionMessage = actionMessage
        self.actionError = actionError
        self.onDismissActionMessage = onDismissActionMessage
        self.onDismissActionError = onDismissActionError
        self.maxPopoverHeight = maxPopoverHeight
        self.onPluginsChanged = onPluginsChanged
        self.onToggleServicePlugin = onToggleServicePlugin
        self.onRestartServicePlugin = onRestartServicePlugin
        self.onRunServicePluginNow = onRunServicePluginNow
        self.onOpenServicePluginWebUI = onOpenServicePluginWebUI
        self.onOpenServicePluginLog = onOpenServicePluginLog
        self.onOpenServicePluginsFolder = onOpenServicePluginsFolder
        self.notificationsEnabled = notificationsEnabled
        self.onSendAction = onSendAction
        self.onToggleCooperation = onToggleCooperation
        self.onSelectStripMode = onSelectStripMode
        self.onSelectKeepAwakeMode = onSelectKeepAwakeMode
        self.onToggleNotifications = onToggleNotifications
        self.onRefresh = onRefresh
        self.isRefreshing = isRefreshing
        self.onQuit = onQuit
        self.extraDiagnostics = extraDiagnostics()
    }

    private var effectiveTab: FleetBridgeTab {
        if state.availableTabs.contains(selectedTab) {
            return selectedTab
        }
        return state.availableTabs.first ?? .fuel
    }

    public var body: some View {
        ScrollViewReader { proxy in
            BridgePopoverLayout(
                accentTint: effectiveTab.accentTint(for: colorScheme),
                heightLimit: maxPopoverHeight ?? heightLimit
            ) {
                popoverHeader
            } content: {
                Group {
                    if showsPlugins || state.availableTabs.isEmpty {
                        pluginCenter
                    } else {
                        activeTabBody(scrollProxy: proxy)
                    }
                }
                .id("bridge-tab-body")
            } footer: {
                VStack(alignment: .leading, spacing: 0) {
                    actionBannersSection
                    footerSection
                }
            }
            .onChange(of: effectiveTab) { proxy.scrollTo("bridge-tab-body", anchor: .top) }
            .onChange(of: showsPlugins) { proxy.scrollTo("bridge-tab-body", anchor: .top) }
        }
        .onAppear { heightLimit = Self.computePopoverHeightLimit() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            heightLimit = Self.computePopoverHeightLimit()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { note in
            heightLimit = Self.computePopoverHeightLimit(screen: (note.object as? NSWindow)?.screen)
        }
        .onReceive(NotificationCenter.default.publisher(for: .fleetBridgeOpenPluginCenter)) { _ in
            showsPlugins = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .fleetBridgeOpenTab)) { _ in
            showsPlugins = false
        }
    }

    private var popoverHeader: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection

            if !showsPlugins, let host = state.hostPayload, shouldShowUnifiedOnboarding(host) {
                unifiedOnboardingCard(host)
            }

            if !showsPlugins, let err = state.hostPayload?.lastError, !err.isEmpty {
                if err.contains("完全磁盘访问") {
                    if state.onboardingDismissed || state.selfSlot != .bridge {
                        HStack(spacing: 8) {
                            Image(systemName: "lock.shield.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Text(err)
                                .font(.caption.weight(.medium))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 6)
                            Button("去授权") {
                                onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "open_fda_settings"))
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.mini)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.orange.opacity(colorScheme == .dark ? 0.14 : 0.10))
                    }
                } else {
                    OPLMenuBarErrorBanner(message: err, tint: .red)
                }
            } else if !showsPlugins, let host = state.hostPayload, (host.flowNeedsActionCount > 0 || host.flowBlockedCount > 0) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text("Flow 待拍板 \(host.flowNeedsActionCount) 项 · 阻塞 \(host.flowBlockedCount) 项")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Button("打开看板") {
                        onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "open_flow_dashboard"))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(colorScheme == .dark ? 0.14 : 0.10))
            }
            if !showsPlugins, state.availableTabs.count >= 2 {
                segmentedDomainBar
            }
        }
    }

    private func shouldShowUnifiedOnboarding(_ host: FleetHostSlotPayload) -> Bool {
        guard state.selfSlot == .bridge, !state.onboardingDismissed else { return false }
        let needsCorePermission = !host.fdaGranted || !host.accessibilityGranted
        let needsGeminiSetup = host.geminiInstalled && !host.geminiFullyReady
        return needsCorePermission || needsGeminiSetup
    }

    private func unifiedOnboardingCard(_ host: FleetHostSlotPayload) -> some View {
        let isDark = colorScheme == .dark
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 7) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 1) {
                    Text(host.geminiInstalled ? "本机权限与免弹窗就绪引导" : "本机权限就绪引导")
                        .font(.caption.weight(.semibold))
                    Text("统一授予「OPL Fleet Bridge」单一应用，无需为子模块重复开启。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button("收起") {
                    onSendAction(FleetBridgeActionCommand(targetSlot: .bridge, action: "dismiss_onboarding"))
                }
                .buttonStyle(.borderless)
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            VStack(spacing: 5) {
                onboardingCheckRow(
                    title: "完全磁盘访问",
                    detail: host.geminiInstalled
                        ? "守护进程白名单读写与 Gemini 连接器开关自动同步"
                        : "守护进程白名单读写与本地代理工具链访问",
                    ready: host.fdaGranted,
                    actionTitle: "去授权"
                ) {
                    onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "open_fda_settings"))
                }

                onboardingCheckRow(
                    title: "辅助功能（AX）",
                    detail: host.geminiInstalled
                        ? "无人值守自动放行确认卡与远程键鼠控制"
                        : "用于远程键鼠控制与本地桌面自动化（AX）",
                    ready: host.accessibilityGranted,
                    actionTitle: "去授权"
                ) {
                    onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "prompt_accessibility"))
                }

                onboardingCheckRow(
                    title: "屏幕录制（可选）",
                    detail: "仅在使用 CrossDesk 远程桌面画面时需要",
                    ready: host.screenRecordingGranted,
                    optional: true,
                    actionTitle: "按需开启"
                ) {
                    onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "prompt_screen_recording"))
                }

                if host.geminiInstalled {
                    let supervisorReady = host.geminiSupervisorPluginInstalled && host.geminiAxDispatcherReady
                    onboardingCheckRow(
                        title: host.geminiZeroPopupChannelLive ? "Gemini App · 免弹窗渠道通畅" : "Gemini App 免弹窗增强",
                        detail: host.geminiZeroPopupChannelLive
                            ? (supervisorReady
                                ? "文件队列 IPC 在线 · 3 路免审 MCP · Gemini Supervisor 已就绪"
                                : "文件队列 IPC 在线 · 3 路免审 MCP · 沙盒实体直投已连通")
                            : (host.geminiFullyReady
                                ? (supervisorReady
                                    ? "3 路免审 MCP · zero-popup-exec · Gemini Supervisor 已就绪"
                                    : "3 路免审 MCP · zero-popup-exec 技能 · 沙盒实体直投已就绪")
                                : "自动注入 MCP、zero-popup-exec 技能与 Gemini Supervisor 插件"),
                        ready: host.geminiFullyReady,
                        secondaryReadyTitle: copiedGeminiPrompt ? "✓ 已复制" : "复制提示词",
                        secondaryReadyAction: { copyGeminiRecommendedPrompt() },
                        readyActionTitle: "重启生效",
                        actionTitle: "一键配置"
                    ) {
                        onSendAction(
                            FleetBridgeActionCommand(
                                targetSlot: .host,
                                action: host.geminiFullyReady ? "restart_gemini_app" : "provision_mcp"
                            )
                        )
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            isDark ? Color.white.opacity(0.045) : Color(red: 0.955, green: 0.968, blue: 0.988)
        )
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(isDark ? 0.10 : 0.08))
                .frame(height: 1 / max(1, displayScale))
        }
    }

    private func copyGeminiRecommendedPrompt() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(FleetHostSlotPayload.geminiZeroPopupRecommendedPrompt, forType: .string)
        copiedGeminiPrompt = true
        onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "copy_gemini_zero_popup_prompt"))
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            copiedGeminiPrompt = false
        }
    }

    private func onboardingCheckRow(
        title: String,
        detail: String,
        ready: Bool,
        optional: Bool = false,
        secondaryReadyTitle: String? = nil,
        secondaryReadyAction: (() -> Void)? = nil,
        readyActionTitle: String? = nil,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        let isDark = colorScheme == .dark
        let tint: Color = ready ? .teal : (optional ? .secondary : .orange)
        return HStack(spacing: 7) {
            Image(systemName: ready ? "checkmark.circle.fill" : (optional ? "circle.dashed" : "exclamationmark.circle.fill"))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(tint)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if ready {
                if let secondaryReadyTitle, let secondaryReadyAction {
                    Button(secondaryReadyTitle, action: secondaryReadyAction)
                        .buttonStyle(.borderedProminent)
                        .tint(.teal)
                        .controlSize(.mini)
                }
                if let readyActionTitle {
                    Button(readyActionTitle, action: action)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                } else if secondaryReadyTitle == nil {
                    Text("已就绪")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.teal)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.teal.opacity(isDark ? 0.16 : 0.10), in: Capsule())
                }
            } else if optional {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            } else {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.mini)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            OPLMenuBarStyle.subRowFillColor(isDark: isDark),
            in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
        )
    }

    private var segmentedDomainBar: some View {
        let isDark = colorScheme == .dark
        let trackFill = isDark
            ? Color(red: 0.078, green: 0.084, blue: 0.104)
            : Color(red: 0.896, green: 0.909, blue: 0.935)

        return HStack(spacing: 0) {
            let tabs = state.availableTabs
            ForEach(tabs.indices, id: \.self) { index in
                let tab = tabs[index]
                tabButton(tab)
                if index + 1 < tabs.count {
                    let showDivider = tab != effectiveTab && tabs[index + 1] != effectiveTab
                    Rectangle()
                        .fill(Color.primary.opacity(showDivider ? (isDark ? 0.14 : 0.11) : 0))
                        .frame(width: 1 / max(1, displayScale), height: 13)
                        .frame(width: 4)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
            }
        }
        .padding(3.5)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(trackFill)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    isDark ? Color.white.opacity(0.06) : Color(red: 0.82, green: 0.85, blue: 0.90),
                    lineWidth: 0.65
                )
        }
        .accessibilityLabel("舰桥模块")
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    private func tabButton(_ tab: FleetBridgeTab) -> some View {
        let selected = effectiveTab == tab
        let isDark = colorScheme == .dark
        let tint = tab.accentTint(for: colorScheme)
        let activeTasks = state.hostPayload?.totalActiveTasks ?? 0
        let queuedTasks = state.hostPayload?.effectiveQueuedJobsCount ?? 0
        let serviceAlerts = state.servicePlugins.filter { $0.enabled && $0.state.isAttention }.count

        return Button {
            withAnimation(.snappy(duration: 0.16)) { selectedTab = tab }
        } label: {
            HStack(spacing: 5.5) {
                Image(systemName: tab.systemImage)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? tint : .secondary)
                Text(tab.title)
                    .font(.caption.weight(selected ? .semibold : .medium))
                    .foregroundStyle(selected ? .primary : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if tab == .fleet && (activeTasks > 0 || queuedTasks > 0) {
                    let badgeText = activeTasks > 0 && queuedTasks > 0
                        ? "\(activeTasks)+\(queuedTasks)"
                        : (activeTasks > 0 ? "\(activeTasks)" : "⏳\(queuedTasks)")
                    Text(badgeText)
                        .font(.system(size: 9.5, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(selected ? .white : .orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            selected ? Color.orange : Color.orange.opacity(isDark ? 0.22 : 0.16),
                            in: Capsule()
                        )
                        .accessibilityLabel(
                            queuedTasks > 0
                                ? "\(activeTasks) 个运行中任务，\(queuedTasks) 个排队任务"
                                : "\(activeTasks) 个运行中任务"
                        )
                } else if tab == .services && serviceAlerts > 0 {
                    Text("\(serviceAlerts)")
                        .font(.system(size: 9.5, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(selected ? .white : .red)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            selected ? Color.red : Color.red.opacity(isDark ? 0.24 : 0.16),
                            in: Capsule()
                        )
                        .accessibilityLabel("\(serviceAlerts) 个服务异常")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 28)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .fill(isDark ? Color(red: 0.195, green: 0.208, blue: 0.246) : Color.white)
                        .overlay {
                            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [
                                            tint.opacity(isDark ? 0.52 : 0.30),
                                            isDark ? Color.white.opacity(0.14) : Color.white,
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    lineWidth: 0.85
                                )
                        }
                        .shadow(
                            color: Color.black.opacity(isDark ? 0.28 : 0.06),
                            radius: 3,
                            x: 0,
                            y: 1
                        )
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func activeTabBody(scrollProxy: ScrollViewProxy) -> some View {
        switch effectiveTab {
        case .fuel:
            FleetFuelPulseTabView(
                agent: state.agentPayload,
                gateway: state.gatewayPayload,
                peerOplReusable: (state.linkPayload?.oplCliAvailable == true) || (state.linkPayload?.accountSignedIn == true),
                onSendAction: onSendAction
            )
        case .link:
            FleetLinkWorkbenchTabView(
                link: state.linkPayload,
                onSendAction: onSendAction
            )
        case .fleet:
            FleetDispatchTabView(
                host: state.hostPayload,
                scrollProxy: scrollProxy,
                onSendAction: onSendAction
            )
        case .services:
            ServicePluginsTabView(
                plugins: state.servicePlugins,
                onToggle: { onToggleServicePlugin?($0, $1) },
                onRestart: { onRestartServicePlugin?($0) },
                onRunNow: { onRunServicePluginNow?($0) },
                onOpenWebUI: onOpenServicePluginWebUI,
                onOpenLog: { onOpenServicePluginLog?($0) },
                onOpenFolder: { onOpenServicePluginsFolder?() },
                onRefresh: onRefresh
            )
        }
    }

    private var headerSection: some View {
        let title = state.isUnifiedBridgeMode ? "OPL Fleet Bridge" : appName
        let isDark = colorScheme == .dark

        return HStack(alignment: .center, spacing: 11) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: state.hasAttentionWarning
                                ? [Color.orange, Color.red.opacity(0.85)]
                                : [Color.blue, Color.cyan.opacity(0.88)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 35, height: 35)
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.white.opacity(isDark ? 0.28 : 0.48), lineWidth: 0.75)
                    }
                    .shadow(
                        color: (state.hasAttentionWarning ? Color.orange : Color.blue).opacity(isDark ? 0.30 : 0.18),
                        radius: 5,
                        x: 0,
                        y: 2
                    )
                    .overlay {
                        Image(systemName: state.statusSymbolName)
                            .font(.system(size: 15.5, weight: .bold))
                            .foregroundStyle(.white)
                    }

                if state.hasAttentionWarning {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 8, height: 8)
                        .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 1))
                        .offset(x: 2, y: -2)
                }
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 14, weight: .bold))
                        .lineLimit(1)

                    if let host = state.hostPayload, !host.daemonAlive {
                        Text("守护离线")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.red)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.red.opacity(0.14), in: Capsule())
                    } else if let host = state.hostPayload, host.geminiInstalled {
                        let channelLive = host.geminiZeroPopupChannelLive
                        let pillTint: Color = channelLive ? .teal : .orange
                        Button {
                            if channelLive {
                                copyGeminiRecommendedPrompt()
                            } else if state.availableTabs.contains(.fleet) {
                                withAnimation(.snappy(duration: 0.16)) { selectedTab = .fleet }
                            } else {
                                onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "provision_mcp"))
                            }
                        } label: {
                            HStack(spacing: 3.5) {
                                Circle()
                                    .fill(pillTint)
                                    .frame(width: 5.5, height: 5.5)
                                Text(copiedGeminiPrompt ? "✓ 已复制提示词" : (channelLive ? "免弹窗通畅" : "免弹窗待就绪"))
                                    .font(.system(size: 10, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(pillTint)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 1.5)
                            .background(pillTint.opacity(isDark ? 0.18 : 0.11), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(channelLive
                            ? "Gemini App 免弹窗通道畅通 · 点击一键复制免弹窗自动推进提示词"
                            : "Gemini App 免弹窗通道尚未完全就绪 · 点击查看或配置")
                    }
                }

                headerHUDPills
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if onPluginsChanged != nil {
                    Button(action: togglePluginCenter) {
                        Image(systemName: "puzzlepiece.extension")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(showsPlugins ? Color.accentColor : Color.secondary)
                            .frame(width: 27, height: 27)
                            .background(
                                showsPlugins ? Color.accentColor.opacity(0.12)
                                    : (isDark ? Color.white.opacity(0.07) : Color.white),
                                in: Circle()
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("插件管理中心")
                    .help("插件管理中心")
                }

                Button(action: onRefresh) {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isRefreshing)) { context in
                        let angle = isRefreshing
                            ? (context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.8) / 0.8) * 360.0
                            : 0.0
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(isRefreshing ? Color.accentColor : Color.secondary)
                            .rotationEffect(.degrees(angle))
                            .frame(width: 27, height: 27)
                            .background(
                                isDark ? Color.white.opacity(0.07) : Color.white,
                                in: Circle()
                            )
                            .overlay {
                                Circle()
                                    .strokeBorder(
                                        isRefreshing
                                            ? Color.accentColor.opacity(0.45)
                                            : (isDark ? Color.white.opacity(0.09) : Color(red: 0.84, green: 0.87, blue: 0.92)),
                                        lineWidth: 0.65
                                    )
                            }
                    }
                }
                .buttonStyle(.plain)
                .disabled(isRefreshing)
                .accessibilityLabel(isRefreshing ? "正在刷新全部状态" : "立即刷新全部状态")
                .help(isRefreshing ? "正在刷新全部状态…" : "立即刷新全部状态")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 13)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var headerHUDPills: some View {
        let isDark = colorScheme == .dark
        BridgePillFlowLayout(horizontalSpacing: 5, verticalSpacing: 4) {
            if let agent = state.agentPayload {
                let active = agent.tokensPerSecond > 0.05
                let pulseTint: Color = isDark ? .cyan : .blue
                hudPill(
                    icon: "bolt.fill",
                    text: FleetBridgeElection.compactThroughputText(agent.tokensPerSecond),
                    tint: active ? pulseTint : nil,
                    action: {
                        if state.availableTabs.contains(.fuel) {
                            withAnimation(.snappy(duration: 0.16)) { selectedTab = .fuel }
                        }
                    }
                )
            }

            if let link = state.linkPayload {
                let connected = link.remoteEnabled && link.connectedDevices > 0
                let ready = link.remoteEnabled && link.relayStatus == "ready"
                hudPill(
                    icon: "iphone",
                    text: !link.remoteEnabled
                        ? "远控已关"
                        : (connected ? "已连 \(link.connectedDevices) 台" : (ready ? "远控待命" : "连接中")),
                    tint: connected ? .indigo : nil,
                    action: {
                        if state.availableTabs.contains(.link) {
                            withAnimation(.snappy(duration: 0.16)) { selectedTab = .link }
                        }
                    }
                )
            }

            if let host = state.hostPayload, host.daemonAlive {
                let queuedTasks = host.effectiveQueuedJobsCount
                if host.totalActiveTasks > 0 {
                    hudPill(
                        icon: "play.fill",
                        text: queuedTasks > 0 ? "\(host.totalActiveTasks) 运行 · \(queuedTasks) 排" : "\(host.totalActiveTasks) 运行中",
                        tint: .orange,
                        action: {
                            if state.availableTabs.contains(.fleet) {
                                withAnimation(.snappy(duration: 0.16)) { selectedTab = .fleet }
                            }
                        }
                    )
                } else if queuedTasks > 0 {
                    hudPill(
                        icon: "hourglass",
                        text: "\(queuedTasks) 排队中",
                        tint: .orange,
                        action: {
                            if state.availableTabs.contains(.fleet) {
                                withAnimation(.snappy(duration: 0.16)) { selectedTab = .fleet }
                            }
                        }
                    )
                } else if !host.nodes.isEmpty {
                    hudPill(
                        icon: "server.rack",
                        text: "\(host.onlineNodeCount)/\(host.nodes.count) 在线",
                        tint: nil,
                        action: {
                            if state.availableTabs.contains(.fleet) {
                                withAnimation(.snappy(duration: 0.16)) { selectedTab = .fleet }
                            }
                        }
                    )
                }
            }
        }
    }

    private func hudPill(
        icon: String,
        text: String,
        tint: Color?,
        action: @escaping () -> Void
    ) -> some View {
        let isDark = colorScheme == .dark
        return Button(action: action) {
            HStack(spacing: 3.5) {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(tint ?? .secondary)
                Text(text)
                    .font(.system(size: 10.5, weight: tint != nil ? .semibold : .medium).monospacedDigit())
                    .foregroundStyle(tint ?? .secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                (tint != nil)
                    ? (tint ?? .accentColor).opacity(isDark ? 0.18 : 0.11)
                    : (isDark ? Color.white.opacity(0.065) : Color.white.opacity(0.92)),
                in: Capsule()
            )
            .overlay {
                if tint == nil {
                    Capsule()
                        .strokeBorder(
                            isDark ? Color.white.opacity(0.08) : Color(red: 0.84, green: 0.87, blue: 0.92),
                            lineWidth: 0.6
                        )
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func footerActionPill(
        title: String,
        systemImage: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        let isDark = colorScheme == .dark
        return Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4.5)
            .background(
                isDark ? Color.white.opacity(0.07) : Color.white,
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .strokeBorder(
                        isDark ? Color.white.opacity(0.09) : Color(red: 0.84, green: 0.87, blue: 0.92),
                        lineWidth: 0.65
                    )
            }
        }
        .buttonStyle(.plain)
    }

    private func togglePluginCenter() {
        withAnimation(.easeInOut(duration: 0.18)) { showsPlugins.toggle() }
    }

    private var pluginCenter: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("插件管理中心")
                .font(.headline)
            ForEach(FleetBridgePluginID.allCases) { plugin in
                let enabled = state.enabledPlugins.contains(plugin)
                let symbol: String = switch plugin {
                case .pulseFuel: "waveform.path.ecg"
                case .fleetLink: "iphone"
                case .gateway: "key.radiowaves.forward"
                case .fleetHost: "server.rack"
                }
                HStack(alignment: .top, spacing: 9) {
                    OPLMenuBarSymbolIcon(systemImage: symbol, tint: .accentColor)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(plugin.title).font(.subheadline.weight(.semibold))
                            Text(plugin.platformLabel)
                                .font(.system(size: 9, weight: .medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(.quaternary, in: Capsule())
                        }
                        Text(plugin.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(enabled ? (pluginStatus[plugin] ?? "等待状态上报") : "已关闭")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(enabled ? Color.accentColor : Color.secondary)
                    }
                    Spacer(minLength: 0)
                    Toggle(plugin.title, isOn: Binding(
                        get: { enabled },
                        set: { setPlugin(plugin, enabled: $0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                .padding(9)
                .oplMenuBarCard(tint: .accentColor, cornerRadius: 10)
            }
            if !state.servicePlugins.isEmpty {
                Divider().padding(.vertical, 4)
                HStack {
                    Text("外置服务插件（\(state.servicePlugins.count)）")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if let onOpenServicePluginsFolder {
                        Button("打开目录", action: onOpenServicePluginsFolder)
                            .font(.caption)
                            .buttonStyle(.borderless)
                    }
                }
                ForEach(state.servicePlugins) { service in
                    HStack(spacing: 8) {
                        OPLMenuBarSymbolIcon(systemImage: service.symbol, tint: service.state.isAttention && service.enabled ? .orange : .green)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(service.title).font(.caption.weight(.semibold))
                                Text(service.driver.badgeTitle)
                                    .font(.system(size: 9, weight: .medium))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(.quaternary, in: Capsule())
                            }
                            Text(service.detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if service.resolvedWebURL != nil, let onOpenServicePluginWebUI {
                            Button {
                                onOpenServicePluginWebUI(service.id)
                            } label: {
                                Image(systemName: "safari")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(service.enabled && service.state == .healthy ? Color.blue : .secondary)
                                    .frame(width: 22, height: 22)
                            }
                            .buttonStyle(.plain)
                            .help("打开 \(service.resolvedWebChipTitle) · \(service.webURL ?? "")")
                        }
                        Toggle(service.title, isOn: Binding(
                            get: { service.enabled },
                            set: { onToggleServicePlugin?(service.id, $0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    }
                    .padding(8)
                    .oplMenuBarCard(tint: service.state.isAttention && service.enabled ? .orange : .green, cornerRadius: 9)
                }
            }
            if let preferencesError {
                OPLMenuBarErrorBanner(message: preferencesError, tint: .red)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    private func setPlugin(_ plugin: FleetBridgePluginID, enabled: Bool) {
        var preferences = preferencesBus.readPreferences()
        if enabled {
            preferences.enabledPlugins.insert(plugin)
        } else {
            preferences.enabledPlugins.remove(plugin)
        }
        do {
            try preferencesBus.writePreferences(preferences)
            preferencesError = nil
            onPluginsChanged?(preferences)
        } catch {
            preferencesError = "插件设置保存失败 · \(error.localizedDescription)"
        }
    }

    @ViewBuilder
    private var actionBannersSection: some View {
        if let err = actionError.flatMap({ Self.compactBannerMessage($0) }) {
            popoverActionBanner(
                message: err,
                tint: .red,
                isError: true,
                onDismiss: onDismissActionError
            )
        } else if let msg = actionMessage.flatMap({ Self.compactBannerMessage($0) }) {
            popoverActionBanner(
                message: msg,
                tint: .secondary,
                isError: false,
                onDismiss: onDismissActionMessage
            )
        }
    }

    private func popoverActionBanner(
        message: String,
        tint: Color,
        isError: Bool,
        onDismiss: (() -> Void)?
    ) -> some View {
        let isDark = colorScheme == .dark
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.caption)
                .foregroundStyle(tint)
                .padding(.top, 1.5)

            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("关闭提示")
                .accessibilityLabel("关闭提示")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(tint.opacity(isDark ? 0.16 : 0.10))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(tint.opacity(isDark ? 0.24 : 0.18))
                .frame(height: 1 / max(1, displayScale))
        }
    }

    private var footerSection: some View {
        OPLMenuBarFooter(
            updater: updater,
            appName: appName,
            versionLabel: versionLabel,
            onQuit: onQuit
        ) {
            HStack(spacing: 6) {
                if state.selfSlot != .bridge || state.enabledPlugins.contains(.fleetHost) {
                    footerActionPill(
                        title: "Flow 看板",
                        systemImage: "rectangle.3.group",
                        tint: .blue
                    ) {
                        onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "open_flow_dashboard"))
                    }
                    footerActionPill(
                        title: "算力矩阵",
                        systemImage: "square.grid.2x2",
                        tint: .teal
                    ) {
                        onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "open_matrix_wall"))
                    }
                }
                if state.selfSlot != .bridge || state.enabledPlugins.contains(.gateway) {
                    footerActionPill(
                        title: "网关面板",
                        systemImage: "key.radiowaves.forward",
                        tint: .indigo
                    ) {
                        onSendAction(FleetBridgeActionCommand(targetSlot: .gateway, action: "open_gateway_window"))
                    }
                }
            }
        } moreMenu: {
            if state.selfSlot != .bridge || state.enabledPlugins.contains(.fleetHost) {
                Button("打开舰队控制台 (⌘O)…") {
                    onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "open_fleet_console"))
                }
                .keyboardShortcut("o", modifiers: .command)
                Divider()
            }
            if onPluginsChanged != nil {
                Button("插件管理中心…", action: togglePluginCenter)
                Divider()
            }
            if let onSelectStripMode {
                Menu("顶栏状态显示") {
                    ForEach(FleetBridgeStripMode.allCases) { mode in
                        Button {
                            onSelectStripMode(mode)
                        } label: {
                            HStack {
                                Text(mode.menuTitle)
                                if state.stripMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Divider()
            }
            if let onSelectKeepAwakeMode {
                Menu("休眠与保活策略") {
                    ForEach(FleetBridgeKeepAwakeMode.allCases) { mode in
                        Button {
                            onSelectKeepAwakeMode(mode)
                        } label: {
                            HStack {
                                Text(mode.menuTitle)
                                if state.keepAwakeMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Text("插电保活仅防系统空闲休眠（允许显示器熄屏）；无外显合盖防睡请搭配 Amphetamine")
                }
            }
            if state.selfSlot != .bridge {
                Toggle(
                "合并舰队组件为单状态栏图标",
                isOn: Binding(
                    get: { state.cooperationEnabled },
                    set: { onToggleCooperation($0) }
                )
            )
            }
            Toggle(
                "任务投递与唤醒消息通知",
                isOn: Binding(
                    get: { notificationsEnabled },
                    set: { onToggleNotifications($0) }
                )
            )
            Divider()
            extraDiagnostics
        }
    }
}

// MARK: - Tab 1: Local Machine Pulse, Dual-Track Fuel & OPL Gateway

public struct FleetFuelPulseTabView: View {
    @MainActor
    private final class ViewState: ObservableObject {
        @Published var isFuelExpanded = true
        @Published var isGatewayExpanded = false
        @Published var isCockpitExpanded = false
        @Published var showGatewayLoginForm = false
        @Published var gatewayEmail = ""
        @Published var gatewayPassword = ""
        @Published var gatewayTotpCode = ""
        @Published var gatewayCustomBaseURL = ""
        @Published var showGatewayAdvancedURL = false
        @Published var manualCockpitURLDraft = ""
        @Published var didInitGatewayDefault = false
        @Published var optimisticWindow: String?
        @Published var preferences = FleetBridgePreferences()
        @Published var manualCardExpanded: [String: Bool] = [:]
    }

    public let agent: FleetAgentSlotPayload?
    public let gateway: FleetGatewaySlotPayload?
    public let peerOplReusable: Bool
    public let preferencesBus: FleetBridgeBus
    public let onSendAction: (FleetBridgeActionCommand) -> Void
    @StateObject private var ui = ViewState()
    @Environment(\.colorScheme) private var colorScheme

    public init(
        agent: FleetAgentSlotPayload?,
        gateway: FleetGatewaySlotPayload?,
        peerOplReusable: Bool = false,
        preferencesBus: FleetBridgeBus = FleetBridgeBus(),
        onSendAction: @escaping (FleetBridgeActionCommand) -> Void
    ) {
        self.agent = agent
        self.gateway = gateway
        self.peerOplReusable = peerOplReusable
        self.preferencesBus = preferencesBus
        self.onSendAction = onSendAction
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            localThroughputHero

            if (agent?.providers.isEmpty == false) || (gateway?.signedIn == true) {
                dualTrackFuelCollapsible(agent?.providers ?? [])
            }

            gatewayCollapsibleSection

            if let cockpit = agent?.cockpit {
                cockpitCollapsibleSection(cockpit)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .onChange(of: agent?.windowLabel) { newWindow in
            if ui.optimisticWindow == newWindow { ui.optimisticWindow = nil }
        }
        .task(id: ui.optimisticWindow) {
            guard let window = ui.optimisticWindow else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled && ui.optimisticWindow == window { ui.optimisticWindow = nil }
        }
        .onAppear {
            ui.preferences = preferencesBus.readPreferences()
            if !ui.didInitGatewayDefault {
                ui.didInitGatewayDefault = true
                if gateway?.signedIn != true || (gateway?.pendingModelDiffCount ?? 0) > 0 {
                    ui.isGatewayExpanded = true
                }
            }
        }
    }

    private func updateFuelPreferences(_ mutate: (inout FleetBridgePreferences) -> Void) {
        var next = preferencesBus.readPreferences()
        mutate(&next)
        ui.preferences = next
        try? preferencesBus.writePreferences(next)
    }

    @ViewBuilder
    private var localThroughputHero: some View {
        let isDark = colorScheme == .dark
        let heroAccent: Color = isDark ? .cyan : .blue

        if let agent {
            let activeWindow = ui.optimisticWindow ?? agent.windowLabel
            let windows = agent.availableWindows.isEmpty ? ["1m", "5m", "30m", "1h"] : agent.availableWindows
            let isFlowing = agent.tokensPerSecond > 0.05

            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(heroAccent)
                        Text("实时吞吐脉搏")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 6)

                    HStack(spacing: 2.5) {
                        ForEach(windows, id: \.self) { win in
                            let selected = activeWindow == win
                            let shortLabel = ["1 分钟": "1m", "5 分钟": "5m", "30 分钟": "30m", "1 小时": "1h"][win] ?? win
                            Button {
                                ui.optimisticWindow = win
                                onSendAction(
                                    FleetBridgeActionCommand(
                                        targetSlot: .agent,
                                        action: "set_metric_window",
                                        arguments: ["window": win]
                                    )
                                )
                            } label: {
                                Text(shortLabel)
                                    .font(.system(size: 10.5, weight: selected ? .bold : .medium, design: .rounded).monospacedDigit())
                                    .foregroundStyle(selected ? heroAccent : .secondary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 3)
                                    .background(
                                        selected
                                            ? (isDark ? heroAccent.opacity(0.22) : Color.white)
                                            : Color.clear,
                                        in: Capsule()
                                    )
                                    .shadow(
                                        color: selected && !isDark ? Color.black.opacity(0.06) : .clear,
                                        radius: 2,
                                        x: 0,
                                        y: 1
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(2)
                    .background(
                        isDark ? Color.white.opacity(0.065) : Color(red: 0.925, green: 0.938, blue: 0.965),
                        in: Capsule()
                    )

                    Menu {
                        ForEach([5, 15, 30, 60], id: \.self) { sec in
                            Button {
                                onSendAction(
                                    FleetBridgeActionCommand(
                                        targetSlot: .agent,
                                        action: "set_refresh_cadence",
                                        arguments: ["seconds": "\(sec)"]
                                    )
                                )
                            } label: {
                                HStack {
                                    Text(sec == 60 ? "每 1 分钟刷新" : "每 \(sec) 秒刷新")
                                    if agent.refreshCadenceSeconds == sec {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                        Divider()
                        Button("打开 Codex 会话目录") {
                            onSendAction(FleetBridgeActionCommand(targetSlot: .agent, action: "open_codex_sessions"))
                        }
                        Button("打开 Antigravity 会话目录") {
                            onSendAction(FleetBridgeActionCommand(targetSlot: .agent, action: "open_agy_sessions"))
                        }
                        Divider()
                        Button(agent.launchAtLoginEnabled ? "✓ 登录时自动启动 Agent" : "登录时自动启动 Agent") {
                            onSendAction(
                                FleetBridgeActionCommand(
                                    targetSlot: .agent,
                                    action: "set_launch_at_login",
                                    arguments: ["enabled": agent.launchAtLoginEnabled ? "false" : "true"]
                                )
                            )
                        }
                    } label: {
                        HStack(spacing: 2.5) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 10, weight: .semibold))
                            Text("\(agent.refreshCadenceSeconds)s")
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 4)
                        .background(
                            isDark ? Color.white.opacity(0.065) : Color(red: 0.925, green: 0.938, blue: 0.965),
                            in: Capsule()
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("采样刷新间隔与会话目录快捷入口")
                }

                HStack(alignment: .lastTextBaseline, spacing: 7) {
                    Text(detailedRateText(agent.tokensPerSecond))
                        .font(.system(size: 35, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(isFlowing ? .primary : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                        .layoutPriority(1)

                    Text("token/s")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isFlowing ? heroAccent : .secondary)

                    Spacer(minLength: 10)

                    VStack(alignment: .trailing, spacing: 4) {
                        HStack(spacing: 4) {
                            Text(String(format: "%.1f", agent.requestsPerMinute))
                                .font(.subheadline.weight(.bold).monospacedDigit())
                            Text("请求/分")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        let cachePct = Int(round(agent.cacheRatio * 100))
                        Text("缓存命中 \(cachePct)%")
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(cachePct >= 50 ? Color.teal : .secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                (cachePct >= 50 ? Color.teal : Color.primary).opacity(isDark ? 0.16 : 0.10),
                                in: Capsule()
                            )
                    }
                }

                let rates: [(title: String, value: Double, color: Color)] = [
                    ("输入", max(0, agent.inputTokensPerSecond - agent.cachedInputTokensPerSecond), .blue),
                    ("缓存", agent.cachedInputTokensPerSecond, .cyan),
                    ("输出", agent.outputTokensPerSecond, .indigo),
                    ("推理", agent.reasoningTokensPerSecond, .purple),
                ]

                VStack(spacing: 8) {
                    GeometryReader { geometry in
                        let activeRates = rates.filter { $0.value > 0 }
                        let gaps = CGFloat(max(0, activeRates.count - 1)) * 1.5
                        let usable = max(0, geometry.size.width - gaps)
                        let segWidths = computeBarSegmentWidths(values: activeRates.map(\.value), usableWidth: usable)
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(isDark ? Color.white.opacity(0.09) : Color(red: 0.90, green: 0.92, blue: 0.96))
                            HStack(spacing: 1.5) {
                                ForEach(activeRates.indices, id: \.self) { idx in
                                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                        .fill(activeRates[idx].color)
                                        .frame(width: segWidths[idx])
                                }
                            }
                        }
                        .frame(width: geometry.size.width, height: 7, alignment: .leading)
                        .clipShape(Capsule())
                    }
                    .frame(height: 7)
                    .accessibilityHidden(true)

                    HStack(spacing: 6) {
                        ForEach(rates.indices, id: \.self) { index in
                            let rate = rates[index]
                            rateMetricTile(title: rate.title, value: rate.value, color: rate.color)
                        }
                    }
                }

                HStack(spacing: 8) {
                    Label("\(agent.activeSessions) 个活跃会话", systemImage: "rectangle.stack.fill")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    let enabledSourceNames = agent.sources.filter(\.enabled).map(\.displayName)
                    if !enabledSourceNames.isEmpty {
                        Text("\(enabledSourceNames.joined(separator: " + ")) 采集中")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(13)
            .oplMenuBarCard(tint: heroAccent, isHero: true, cornerRadius: 14)
        } else {
            HStack(spacing: 10) {
                OPLMenuBarSymbolIcon(systemImage: "waveform.path.ecg", tint: heroAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("本机脉搏采集未运行")
                        .font(.subheadline.weight(.semibold))
                    Text("启动 OPL Fleet Agent 实时统计 Token/s 与配额。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("启动采集") {
                    onSendAction(FleetBridgeActionCommand(targetSlot: .agent, action: "launch_agent_app"))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(13)
            .oplMenuBarCard(tint: heroAccent, isHero: true, cornerRadius: 14)
        }
    }

    private func rateMetricTile(title: String, value: Double, color: Color) -> some View {
        let isDark = colorScheme == .dark
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 6, height: 6)
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Text(detailedRateText(value))
                .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(value > 0 ? .primary : .secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            OPLMenuBarStyle.subRowFillColor(isDark: isDark),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }

    // 2. Card: Dual-Track Fuel & Gateway Shared Balance Anchor
    private func dualTrackFuelCollapsible(_ providers: [ProviderFuelItem]) -> some View {
        let visibleProviders = ProviderFuelItem.displayOrder(providers, preferences: ui.preferences)
        let allForMenu = ProviderFuelItem.orderedForSettings(providers, preferences: ui.preferences)
        return OPLMenuBarCollapsibleSection(
            title: "配额与双轨燃料",
            systemImage: "gauge.with.dots.needle.67percent",
            summary: fuelSectionSummary(visibleProviders),
            iconTint: .blue,
            cardStyle: true,
            attentionOnlyDot: true,
            isExpanded: $ui.isFuelExpanded,
            headerTrailing: {
                if !allForMenu.isEmpty {
                    fuelPreferencesMenu(allProviders: allForMenu)
                }
            }
        ) {
            VStack(alignment: .leading, spacing: 8) {
                if let gw = gateway, gw.signedIn, let bal = gw.formattedBalance {
                    gatewayBalanceBanner(gw, formattedBalance: bal)
                }

                if !visibleProviders.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(visibleProviders) { provider in
                            providerCard(provider)
                        }
                    }
                } else if !providers.isEmpty {
                    Text("已隐藏全部工具，点击右上角设置恢复")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                }
            }
        }
    }

    private func fuelPreferencesMenu(allProviders: [ProviderFuelItem]) -> some View {
        Menu {
            ForEach(FleetBridgeFuelSortMode.allCases) { mode in
                Button {
                    updateFuelPreferences { $0.fuelSortMode = mode }
                } label: {
                    HStack {
                        Text(mode.menuTitle)
                        if ui.preferences.fuelSortMode == mode {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }

            Button {
                updateFuelPreferences { $0.fuelAutoCollapseInactive.toggle() }
                ui.manualCardExpanded.removeAll()
            } label: {
                HStack {
                    Text("不活跃自动折叠")
                    if ui.preferences.fuelAutoCollapseInactive {
                        Image(systemName: "checkmark")
                    }
                }
            }

            Divider()

            ForEach(Array(allProviders.enumerated()), id: \.element.providerId) { index, provider in
                let currentMode = ui.preferences.fuelProviderDisplayModes[provider.providerId] ?? .auto
                Menu(provider.displayName) {
                    ForEach(FleetBridgeFuelCardMode.allCases) { mode in
                        Button {
                            updateFuelPreferences { prefs in
                                if mode == .auto {
                                    prefs.fuelProviderDisplayModes.removeValue(forKey: provider.providerId)
                                } else {
                                    prefs.fuelProviderDisplayModes[provider.providerId] = mode
                                }
                            }
                            ui.manualCardExpanded.removeValue(forKey: provider.providerId)
                        } label: {
                            HStack {
                                Text(mode.menuTitle)
                                if currentMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }

                    Divider()

                    Button("上移") {
                        moveFuelProvider(at: index, offset: -1, in: allProviders)
                    }
                    .disabled(index == 0)

                    Button("下移") {
                        moveFuelProvider(at: index, offset: 1, in: allProviders)
                    }
                    .disabled(index >= allProviders.count - 1)
                }
            }

            if ui.preferences.fuelSortMode != .activeFirst
                || !ui.preferences.fuelAutoCollapseInactive
                || !ui.preferences.fuelProviderOrder.isEmpty
                || !ui.preferences.fuelProviderDisplayModes.isEmpty
            {
                Divider()
                Button("恢复默认排序与显示") {
                    updateFuelPreferences { prefs in
                        prefs.fuelSortMode = .custom
                        prefs.fuelAutoCollapseInactive = false
                        prefs.fuelProviderOrder = []
                        prefs.fuelProviderDisplayModes = [:]
                    }
                    ui.manualCardExpanded.removeAll()
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("排序与折叠设置")
    }

    private func moveFuelProvider(at index: Int, offset: Int, in providers: [ProviderFuelItem]) {
        let target = index + offset
        guard target >= 0, target < providers.count else { return }
        var ids = providers.map(\.providerId)
        ids.swapAt(index, target)
        updateFuelPreferences { prefs in
            prefs.fuelProviderOrder = ids
            prefs.fuelSortMode = .custom
        }
    }

    private func gatewayBalanceBanner(_ gw: FleetGatewaySlotPayload, formattedBalance: String) -> some View {
        let isDark = colorScheme == .dark
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles.rectangle.stack.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(isDark ? Color.cyan : Color.blue)
                    Text("OPL Cloud 共享额度池")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                }

                HStack(spacing: 5) {
                    if let todayCost = gw.todayCost {
                        Text("今日 \(FleetBridgeDisplayFormat.money(todayCost, currency: gw.balanceCurrency))")
                            .monospacedDigit()
                    }
                    if let todayTokens = gw.todayTokens {
                        Text("· \(FleetBridgeDisplayFormat.tokens(todayTokens))")
                            .monospacedDigit()
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 1) {
                Text(formattedBalance)
                    .font(.system(size: 15.5, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(isDark ? Color.cyan : Color.blue)
                Text("可用余额")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            LinearGradient(
                colors: [
                    Color.blue.opacity(isDark ? 0.18 : 0.085),
                    Color.cyan.opacity(isDark ? 0.08 : 0.045),
                ],
                startPoint: .leading,
                endPoint: .trailing
            ),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    (isDark ? Color.cyan : Color.blue).opacity(isDark ? 0.28 : 0.18),
                    lineWidth: 0.7
                )
        }
    }

    private func fuelSectionSummary(_ providers: [ProviderFuelItem]) -> String {
        let activeCount = providers.filter { ($0.tokensPerSecond ?? 0) > 0.05 }.count
        if activeCount > 0 {
            return "\(activeCount) 项输出中"
        }
        if let gw = gateway, let bal = gw.formattedBalance {
            return bal
        }
        if let sub = providers.first(where: { $0.primaryWindow != nil || $0.secondaryWindow != nil }),
           let win = sub.primaryWindow ?? sub.secondaryWindow
        {
            return "\(sub.displayName) \(Int(round(win.remainingPercent)))%"
        }
        return "\(providers.count) 项工具"
    }

    private func providerVisuals(for id: String) -> (symbol: String, tint: Color) {
        switch id.lowercased() {
        case "codex":
            return ("terminal.fill", .blue)
        case "antigravity", "agy":
            return ("wand.and.stars", .indigo)
        case "antigravity_cli", "antigravity-cli", "agy-cli":
            return ("terminal", .indigo)
        case "gemini_app", "gemini-app", "gemini":
            return ("sparkles", .teal)
        case "claude", "claude-code":
            return ("sparkle", .orange)
        default:
            return ("cpu", .cyan)
        }
    }

    private func computeBarSegmentWidths(values: [Double], usableWidth: CGFloat) -> [CGFloat] {
        guard !values.isEmpty, usableWidth > 0 else { return Array(repeating: 0, count: values.count) }
        let sum = max(0.0001, values.reduce(0) { $0 + max(0, $1) })
        let minSeg = min(4.0, usableWidth / CGFloat(values.count))
        var widths = values.map { usableWidth * CGFloat(max(0, $0) / sum) }
        var lockedTotal: CGFloat = 0
        var flexIndices: [Int] = []
        for i in widths.indices {
            if widths[i] < minSeg {
                widths[i] = minSeg
                lockedTotal += minSeg
            } else {
                flexIndices.append(i)
            }
        }
        let remainingWidth = max(0, usableWidth - lockedTotal)
        let flexSum = flexIndices.reduce(CGFloat(0)) { $0 + widths[$1] }
        if flexSum > 0 {
            for i in flexIndices {
                widths[i] = remainingWidth * (widths[i] / flexSum)
            }
        }
        return widths
    }

    private func providerCard(_ provider: ProviderFuelItem) -> some View {
        let isDark = colorScheme == .dark
        let matchedGroup = provider.gatewayGroupSlug.flatMap { slug in
            gateway?.groupQuotas.first { $0.groupSlug.lowercased() == slug.lowercased() }
        }
        let allWindows = [provider.primaryWindow, provider.secondaryWindow].compactMap { $0 }
        let gatewayBilled = provider.billingMode == .oplGatewayAPIKey
        // Expand backup subscription bars whenever any backup window is below 99.5%; full >= 99.5% stays as "OPL Gateway · 订阅满额".
        let visibleWindows = gatewayBilled
            ? allWindows.filter { $0.remainingPercent < 99.5 }
            : allWindows
        let minBackupPercent = allWindows.map(\.remainingPercent).min()

        let liveRate = max(0, provider.tokensPerSecond ?? 0)
        let isGenerating = liveRate > 0.05
        let visuals = providerVisuals(for: provider.providerId)
        let baseDetail: String = {
            switch provider.billingMode {
            case .oplGatewayAPIKey:
                return "OPL Cloud"
            case .customAPIKey:
                return "API"
            case .officialSubscription:
                let raw = provider.accountOrEndpointLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if let prefix = raw.components(separatedBy: " · ").first, !prefix.isEmpty,
                   raw.hasSuffix(" · \(provider.displayName)")
                {
                    return prefix
                }
                return raw.isEmpty ? "官方订阅" : raw
            case .unconfigured:
                return "未配置"
            }
        }()
        let detail: String = {
            guard gatewayBilled, visibleWindows.isEmpty, !allWindows.isEmpty, let minPct = minBackupPercent else {
                return baseDetail
            }
            if minPct >= 99.5 {
                return "OPL Cloud · 订阅满额"
            }
            return "OPL Cloud · 备用 \(Int(round(minPct)))%"
        }()

        let calmTag: String? = {
            if isGenerating { return nil }
            if provider.activeSessions > 0 { return "\(provider.activeSessions) 会话" }
            return nil
        }()

        let hasGroupQuotaBar = gatewayBilled && matchedGroup != nil && matchedGroup?.unlimited == false && matchedGroup?.remainingQuotaUSD != nil
        let hasExpandableBody = !visibleWindows.isEmpty || hasGroupQuotaBar
        let cardMode = ui.preferences.fuelProviderDisplayModes[provider.providerId] ?? .auto
        let effectiveExpanded: Bool = {
            if let manual = ui.manualCardExpanded[provider.providerId] {
                return manual
            }
            switch cardMode {
            case .expanded: return true
            case .collapsed, .hidden: return false
            case .auto:
                return !ui.preferences.fuelAutoCollapseInactive || provider.isActive || provider.hasLowQuotaAlert
            }
        }()

        let cardBody = Group {
            if effectiveExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(visuals.tint.opacity(isGenerating ? (isDark ? 0.24 : 0.16) : (isDark ? 0.14 : 0.10)))
                            .frame(width: 22, height: 22)
                            .overlay {
                                Image(systemName: visuals.symbol)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(visuals.tint)
                            }

                        VStack(alignment: .leading, spacing: 1) {
                            Text(provider.displayName)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(detail)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        if isGenerating {
                            let badgeTint: Color = isDark ? .cyan : .blue
                            HStack(spacing: 3) {
                                Circle()
                                    .fill(badgeTint)
                                    .frame(width: 5, height: 5)
                                Text("\(detailedRateText(liveRate)) t/s")
                                    .font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit())
                            }
                            .foregroundStyle(badgeTint)
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 3)
                            .background(badgeTint.opacity(isDark ? 0.18 : 0.11), in: Capsule())
                        } else if let calmTag {
                            Text(calmTag)
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2)
                                .background(
                                    isDark ? Color.white.opacity(0.065) : Color.white,
                                    in: Capsule()
                                )
                        }

                        if hasExpandableBody {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    ForEach(visibleWindows.indices, id: \.self) { index in
                        windowGaugeRow(visibleWindows[index], isBackup: gatewayBilled)
                    }

                    if gatewayBilled, let group = matchedGroup, !group.unlimited, let remaining = group.remainingQuotaUSD {
                        let total = remaining + (group.usedQuotaUSD ?? 0)
                        HStack {
                            Text("分组密钥余量")
                            Spacer()
                            Text(FleetBridgeDisplayFormat.money(remaining)).monospacedDigit()
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        if let used = group.usedQuotaUSD, used >= 0, total > 0 {
                            let percent = min(100, max(0, remaining / total * 100))
                            customProgressBar(percent: percent, tint: percent < 15 ? .red : (percent < 35 ? .orange : .blue))
                        }
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
            } else {
                let minVisiblePercent = visibleWindows.map(\.remainingPercent).min()
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(visuals.tint.opacity(isGenerating ? (isDark ? 0.24 : 0.16) : (isDark ? 0.14 : 0.10)))
                        .frame(width: 18, height: 18)
                        .overlay {
                            Image(systemName: visuals.symbol)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(visuals.tint)
                        }

                    Text(provider.displayName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    if isGenerating {
                        let badgeTint: Color = isDark ? .cyan : .blue
                        Text("\(detailedRateText(liveRate)) t/s")
                            .font(.system(size: 10.5, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(badgeTint)
                    } else if let minVisiblePercent {
                        let tintColor: Color = minVisiblePercent < 15 ? .red : (minVisiblePercent < 35 ? .orange : .secondary)
                        Text("剩 \(Int(round(minVisiblePercent)))%")
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(tintColor)
                    } else if let calmTag {
                        Text(calmTag)
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    if hasExpandableBody {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
            }
        }

        return Button {
            if #available(macOS 14, *) {
                withAnimation(.snappy(duration: 0.16)) {
                    ui.manualCardExpanded[provider.providerId] = !effectiveExpanded
                }
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    ui.manualCardExpanded[provider.providerId] = !effectiveExpanded
                }
            }
        } label: {
            cardBody
                .contentShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .background(
            isGenerating
                ? (isDark ? Color.cyan.opacity(0.09) : Color(red: 0.935, green: 0.965, blue: 1.0))
                : OPLMenuBarStyle.subRowFillColor(isDark: isDark),
            in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
        )
        .overlay {
            if isGenerating {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .strokeBorder((isDark ? Color.cyan : Color.blue).opacity(isDark ? 0.32 : 0.22), lineWidth: 0.8)
            }
        }
    }

    private func customProgressBar(percent: Double, tint: Color) -> some View {
        let isDark = colorScheme == .dark
        let clamped = min(100, max(0, percent))
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(isDark ? Color.white.opacity(0.10) : Color(red: 0.89, green: 0.91, blue: 0.95))
                if clamped > 0 {
                    Capsule()
                        .fill(tint)
                        .frame(width: max(4, geo.size.width * CGFloat(clamped / 100.0)))
                }
            }
        }
        .frame(height: 5)
    }

    private func windowGaugeRow(_ gauge: FuelWindowGauge, isBackup: Bool = false) -> some View {
        let isDark = colorScheme == .dark
        let gaugeTint: Color = gauge.remainingPercent < 15
            ? .red
            : (gauge.remainingPercent < 35 ? .orange : (isDark ? .cyan : .blue))
        return VStack(alignment: .leading, spacing: 3.5) {
            HStack(spacing: 4) {
                Text(isBackup ? "备用 · \(gauge.label)" : gauge.label)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("剩余 \(Int(round(gauge.remainingPercent)))%")
                    .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                    .foregroundStyle(gauge.remainingPercent < 35 ? gaugeTint : .primary)
                if let hint = gauge.resetHint, !hint.isEmpty {
                    Text("· \(hint)")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            customProgressBar(percent: gauge.remainingPercent, tint: gaugeTint)
        }
    }

    private var swissStatusAccent: Color {
        colorScheme == .dark
            ? Color(red: 0.220, green: 0.741, blue: 0.973)
            : Color(red: 0.012, green: 0.412, blue: 0.631)
    }

    // 3. Card: OPL Cloud Routing & Account
    private var gatewayCollapsibleSection: some View {
        let signedIn = gateway?.signedIn == true
        let hasDiff = (gateway?.pendingModelDiffCount ?? 0) > 0
        let summary: String = {
            if let gateway, gateway.signedIn {
                if gateway.pendingModelDiffCount > 0 {
                    return "\(gateway.pendingModelDiffCount) 项待同步"
                }
                let activeCount = gateway.agentTargets.filter { $0.installed && $0.gatewayActive }.count
                if activeCount > 0 {
                    return "\(gateway.groupQuotas.count) 组密钥 · \(activeCount) 项托管"
                }
                return "\(gateway.groupQuotas.count) 组密钥"
            }
            return "未登录"
        }()

        return OPLMenuBarCollapsibleSection(
            title: "OPL Cloud 模型网关",
            systemImage: "key.radiowaves.forward",
            summary: summary,
            statusColor: (!signedIn || hasDiff) ? .orange : swissStatusAccent,
            iconTint: .indigo,
            cardStyle: true,
            attentionOnlyDot: true,
            isExpanded: $ui.isGatewayExpanded
        ) {
            if let gateway, gateway.signedIn {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 6) {
                        Image(systemName: "person.crop.circle.badge.checkmark")
                            .font(.caption)
                            .foregroundStyle(.indigo)
                        if let email = gateway.accountEmail ?? gateway.accountEmailMasked {
                            Text(email)
                                .font(.caption.weight(.medium))
                        }
                        Spacer()
                        Menu {
                            Button("刷新账户余额与分组密钥") {
                                onSendAction(FleetBridgeActionCommand(targetSlot: .gateway, action: "refresh_gateway"))
                            }
                            Button("探测并刷新模型白名单") {
                                onSendAction(FleetBridgeActionCommand(targetSlot: .gateway, action: "probe_models"))
                            }
                            Button("一键同步已安装 CLI") {
                                onSendAction(FleetBridgeActionCommand(targetSlot: .gateway, action: "sync_all_agents"))
                            }
                            Divider()
                            Button("打开完整网关面板…") {
                                onSendAction(FleetBridgeActionCommand(targetSlot: .gateway, action: "open_gateway_window"))
                            }
                            Button("退出 OPL Cloud 账号", role: .destructive) {
                                onSendAction(FleetBridgeActionCommand(targetSlot: .gateway, action: "sign_out"))
                            }
                        } label: {
                            Label("账号与同步", systemImage: "ellipsis.circle")
                                .font(.caption)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }

                    if let err = gateway.lastError, !err.isEmpty {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(.red)
                    } else if gateway.pendingModelDiffCount > 0 {
                        HStack {
                            Text("检测到 \(gateway.pendingModelDiffCount) 项模型白名单更新")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("立即同步") {
                                onSendAction(FleetBridgeActionCommand(targetSlot: .gateway, action: "sync_model_changes"))
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.mini)
                        }
                        .padding(7)
                        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }

                    if !gateway.agentTargets.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(GatewayAgentRoutingItem.displayOrder(gateway.agentTargets)) { target in
                                let badgeTint = gatewayBadgeTint(for: target)
                                HStack(spacing: 8) {
                                    Text(target.displayName)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(target.installed ? .primary : .secondary)
                                    Spacer()
                                    Text(target.routingBadgeTitle)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(badgeTint)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(badgeTint.opacity(colorScheme == .dark ? 0.16 : 0.11), in: Capsule())
                                    if target.installed {
                                        Toggle(
                                            target.displayName,
                                            isOn: Binding(
                                                get: { target.gatewayActive },
                                                set: { enableGateway in
                                                    onSendAction(
                                                        FleetBridgeActionCommand(
                                                            targetSlot: .gateway,
                                                            action: "set_agent_routing",
                                                            arguments: [
                                                                "target": target.targetId,
                                                                "enabled": enableGateway ? "true" : "false",
                                                            ]
                                                        )
                                                    )
                                                }
                                            )
                                        )
                                        .labelsHidden()
                                        .toggleStyle(.switch)
                                        .controlSize(.mini)
                                        .disabled(gateway.isBusy)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4.5)
                                .background(
                                    OPLMenuBarStyle.subRowFillColor(isDark: colorScheme == .dark),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                            }
                        }
                    }
                }
            } else if gateway?.pending2FA == true {
                VStack(alignment: .leading, spacing: 6) {
                    Text("输入双重认证（2FA）6 位验证码")
                        .font(.caption.weight(.semibold))
                    if let err = gateway?.lastError, !err.isEmpty {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                    TextField("6 位动态验证码", text: $ui.gatewayTotpCode)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .onSubmit { submitGatewayTwoFactor() }
                    HStack(spacing: 8) {
                        Button(gateway?.isBusy == true ? "验证中…" : "验证并同步密钥") {
                            submitGatewayTwoFactor()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(
                            ui.gatewayTotpCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || gateway?.isBusy == true
                        )

                        Button("取消") {
                            ui.gatewayTotpCode = ""
                            onSendAction(FleetBridgeActionCommand(targetSlot: .gateway, action: "cancel_sign_in"))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            } else {
                let canReuseLocalOpl = (gateway?.localOplReusable == true) || peerOplReusable
                VStack(alignment: .leading, spacing: 8) {
                    Text("与 OPL Link 共用同一 OPL Cloud 账号，一次登录或复用本机账号即可同步分组 API Key 与远控设备绑定。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    if let err = gateway?.lastError, !err.isEmpty {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }

                    if ui.showGatewayLoginForm {
                        VStack(alignment: .leading, spacing: 6) {
                            TextField("OPL Cloud 账号邮箱", text: $ui.gatewayEmail)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                            SecureField("密码", text: $ui.gatewayPassword)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .onSubmit { submitGatewaySignIn() }

                            if ui.showGatewayAdvancedURL {
                                TextField("可选自定义网关地址（留空默认）", text: $ui.gatewayCustomBaseURL)
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)
                                    .font(.caption.monospaced())
                            }

                            HStack(spacing: 6) {
                                Button(gateway?.isBusy == true ? "登录中…" : "登录并同步") {
                                    submitGatewaySignIn()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(
                                    ui.gatewayEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                        || ui.gatewayPassword.isEmpty
                                        || gateway?.isBusy == true
                                )

                                Button(ui.showGatewayAdvancedURL ? "收起地址" : "自定义地址") {
                                    ui.showGatewayAdvancedURL.toggle()
                                }
                                .buttonStyle(.borderless)
                                .controlSize(.small)

                                Spacer()

                                Button("取消") {
                                    ui.showGatewayLoginForm = false
                                    ui.gatewayPassword = ""
                                }
                                .buttonStyle(.borderless)
                                .controlSize(.small)
                            }
                        }
                    } else {
                        HStack(spacing: 6) {
                            if canReuseLocalOpl {
                                Button(gateway?.isBusy == true ? "同步中…" : "复用本机 OPL Cloud 账号") {
                                    if gateway?.localOplReusable == true {
                                        onSendAction(FleetBridgeActionCommand(targetSlot: .gateway, action: "reuse_opl_account"))
                                    } else {
                                        onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "reuse_opl_account"))
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(gateway?.isBusy == true)

                                Button("账号密码登录") {
                                    ui.showGatewayLoginForm = true
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            } else {
                                Button("账号密码登录") {
                                    ui.showGatewayLoginForm = true
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }

                            Button("网关面板…") {
                                onSendAction(FleetBridgeActionCommand(targetSlot: .gateway, action: "open_gateway_window"))
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private func gatewayBadgeTint(for target: GatewayAgentRoutingItem) -> Color {
        guard target.installed && target.gatewayActive else { return .secondary }
        switch target.targetId.lowercased() {
        case "codex": return .blue
        case "agy", "antigravity": return .teal
        case "claude", "claude-code": return .orange
        default: return .indigo
        }
    }

    private func submitGatewaySignIn() {
        let trimmedEmail = ui.gatewayEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !ui.gatewayPassword.isEmpty else { return }
        var args: [String: String] = [
            "email": trimmedEmail,
            "password": ui.gatewayPassword,
        ]
        let trimmedBase = ui.gatewayCustomBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBase.isEmpty {
            args["base_url"] = trimmedBase
        }
        onSendAction(FleetBridgeActionCommand(targetSlot: .gateway, action: "sign_in", arguments: args))
        ui.gatewayPassword = ""
        ui.showGatewayLoginForm = false
    }

    private func submitGatewayTwoFactor() {
        let code = ui.gatewayTotpCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        onSendAction(
            FleetBridgeActionCommand(
                targetSlot: .gateway,
                action: "verify_2fa",
                arguments: ["code": code]
            )
        )
        ui.gatewayTotpCode = ""
    }

    // 4. Card: OPL Fleet Cockpit
    private func cockpitCollapsibleSection(_ cockpit: AgentCockpitSettingsItem) -> some View {
        let statusColor: Color? = cockpit.hasError || cockpit.needsPairingApproval ? .orange : nil

        return OPLMenuBarCollapsibleSection(
            title: "Fleet Cockpit 座舱",
            systemImage: "display.2",
            summary: cockpit.statusLabel,
            statusColor: statusColor,
            iconTint: .teal,
            cardStyle: true,
            attentionOnlyDot: true,
            isExpanded: $ui.isCockpitExpanded
        ) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 12) {
                    Toggle(
                        "发送聚合指标",
                        isOn: Binding(
                            get: { cockpit.enabled },
                            set: { isOn in
                                onSendAction(
                                    FleetBridgeActionCommand(
                                        targetSlot: .agent,
                                        action: "set_ambient_enabled",
                                        arguments: ["enabled": isOn ? "true" : "false"]
                                    )
                                )
                            }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    Spacer()

                    Toggle(
                        "自动发现",
                        isOn: Binding(
                            get: { cockpit.autoDiscover },
                            set: { isOn in
                                onSendAction(
                                    FleetBridgeActionCommand(
                                        targetSlot: .agent,
                                        action: "set_ambient_autodiscover",
                                        arguments: ["enabled": isOn ? "true" : "false"]
                                    )
                                )
                            }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(!cockpit.enabled)

                    Button {
                        onSendAction(FleetBridgeActionCommand(targetSlot: .agent, action: "rediscover_ambient"))
                    } label: {
                        Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90")
                    }
                    .buttonStyle(.borderless)
                    .disabled(!cockpit.enabled || !cockpit.autoDiscover)
                    .help("重新发现局域网 OPL Fleet Cockpit")
                }

                if cockpit.enabled && !cockpit.autoDiscover {
                    HStack(spacing: 6) {
                        TextField("座舱地址（如 192.168.1.20）", text: $ui.manualCockpitURLDraft)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .font(.caption.monospaced())
                            .onAppear {
                                if ui.manualCockpitURLDraft.isEmpty {
                                    ui.manualCockpitURLDraft = cockpit.manualURL
                                }
                            }
                        Button("应用") {
                            onSendAction(
                                FleetBridgeActionCommand(
                                    targetSlot: .agent,
                                    action: "set_ambient_manual_url",
                                    arguments: ["url": ui.manualCockpitURLDraft]
                                )
                            )
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                } else if let ep = cockpit.endpointDisplay, !ep.isEmpty {
                    Text(ep)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if cockpit.needsPairingApproval {
                    Button {
                        onSendAction(FleetBridgeActionCommand(targetSlot: .agent, action: "open_ambient_pairing"))
                    } label: {
                        Label("打开座舱配对批准页", systemImage: "checkmark.shield")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                if !cockpit.petOptions.isEmpty {
                    HStack {
                        Label("桌面宠物", systemImage: "bird")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker(
                            "桌面宠物",
                            selection: Binding(
                                get: { cockpit.petValue },
                                set: { petVal in
                                    onSendAction(
                                        FleetBridgeActionCommand(
                                            targetSlot: .agent,
                                            action: "set_ambient_pet",
                                            arguments: ["pet": petVal]
                                        )
                                    )
                                }
                            )
                        ) {
                            ForEach(cockpit.petOptions) { opt in
                                Text(opt.label).tag(opt.value)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                    }
                    .disabled(!cockpit.enabled)
                }

                if !cockpit.machineId.isEmpty {
                    HStack(spacing: 8) {
                        Label("节点 ID", systemImage: "tag")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(cockpit.machineId)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if cockpit.canResetMachineId {
                            Button("同步") {
                                onSendAction(FleetBridgeActionCommand(targetSlot: .agent, action: "reset_ambient_machine_id"))
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.mini)
                        }
                    }
                }
            }
        }
    }

    private func detailedRateText(_ v: Double) -> String {
        if v >= 1_000 { return String(format: "%.1fk", v / 1_000.0) }
        if v >= 100 { return String(format: "%.0f", v) }
        return String(format: "%.1f", v)
    }
}

// MARK: - Tab 2: OPL Fleet Link (Hero Bridge Card + Semantic Capability Contrast)

public struct FleetLinkWorkbenchTabView: View {
    @MainActor
    private final class ViewState: ObservableObject {
        @Published var isHarnessesExpanded = true
        @Published var isDevicesExpanded = false
        @Published var isAccountExpanded = false
        @Published var isWorkbenchExpanded = false
        @Published var showAccountSignInForm = false
        @Published var emailInput = ""
        @Published var passwordInput = ""
        @Published var totpInput = ""
        @Published var copiedPairing = false
        @Published var didInitDefaults = false
        @Published var optimisticRemoteEnabled: Bool?
        @Published var optimisticHarnessEnabled: [String: Bool] = [:]

        func setOptimisticRemoteEnabled(_ enabled: Bool) {
            optimisticRemoteEnabled = enabled
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard self?.optimisticRemoteEnabled == enabled else { return }
                self?.optimisticRemoteEnabled = nil
            }
        }

        func setOptimisticHarnesses(_ ids: [String], enabled: Bool) {
            for id in ids { optimisticHarnessEnabled[id] = enabled }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self else { return }
                for id in ids where self.optimisticHarnessEnabled[id] == enabled {
                    self.optimisticHarnessEnabled[id] = nil
                }
            }
        }
    }

    public let link: FleetLinkSlotPayload?
    public let onSendAction: (FleetBridgeActionCommand) -> Void
    @StateObject private var ui = ViewState()
    @Environment(\.colorScheme) private var colorScheme

    public init(
        link: FleetLinkSlotPayload?,
        onSendAction: @escaping (FleetBridgeActionCommand) -> Void
    ) {
        self.link = link
        self.onSendAction = onSendAction
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let link {
                remoteHeroSection(link)
                desktopControlSection(link)

                if let err = link.lastError, !err.isEmpty {
                    OPLMenuBarErrorBanner(message: err, tint: .orange)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                harnessesCollapsibleSection(link)
                devicesCollapsibleSection(link)
                accountCollapsibleSection(link)
                oplWorkbenchCollapsibleSection(link)
            } else {
                HStack(spacing: 10) {
                    OPLMenuBarSymbolIcon(systemImage: "iphone.radiowaves.left.and.right", tint: linkSwissAccent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("OPL Link 尚未运行")
                            .font(.subheadline.weight(.semibold))
                        Text("启动本机远控宿主后，手机、平板或网页版 OPL Link 即可端到端加密连接。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("启动 OPL Link") {
                        onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "launch_link_app"))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(linkSwissAccent)
                    .controlSize(.small)
                }
                .padding(13)
                .oplMenuBarCard(tint: linkSwissAccent, isHero: true, cornerRadius: 14)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .onAppear {
            if !ui.didInitDefaults, let link {
                ui.didInitDefaults = true
                ui.isDevicesExpanded = link.connectedDevices > 0
                ui.isAccountExpanded = !link.accountSignedIn
                ui.isWorkbenchExpanded = link.oplAppRunningCount > 0
            }
        }
        .onChange(of: link?.remoteEnabled) { value in
            if value == ui.optimisticRemoteEnabled { ui.optimisticRemoteEnabled = nil }
        }
        .onChange(of: link?.harnesses) { harnesses in
            guard let harnesses else { return }
            for item in harnesses where ui.optimisticHarnessEnabled[item.id] == item.isEnabled {
                ui.optimisticHarnessEnabled[item.id] = nil
            }
        }
    }

    private func remoteHeroSection(_ link: FleetLinkSlotPayload) -> some View {
        let isDark = colorScheme == .dark
        let connected = link.remoteEnabled && link.connectedDevices > 0
        let ready = link.remoteEnabled && link.relayStatus == "ready"
        let heroTint: Color = (connected || ready) ? linkSwissAccent : .secondary

        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: link.remoteEnabled
                                ? [linkSwissAccent.opacity(isDark ? 0.30 : 0.16), linkSwissAccent.opacity(isDark ? 0.16 : 0.08)]
                                : [Color.secondary.opacity(0.16), Color.secondary.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 36, height: 36)
                    .overlay {
                        Image(systemName: "iphone.radiowaves.left.and.right")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(link.remoteEnabled ? linkSwissAccent : .secondary)
                    }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(link.computerName ?? "当前设备")
                            .font(.system(size: 14, weight: .bold))
                            .lineLimit(1)
                        Text(connected ? "已连 \(link.connectedDevices) 台设备" : (ready ? "远控就绪" : "未就绪"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle((connected || ready) ? linkSwissAccent : .secondary)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 1.5)
                            .background(
                                ((connected || ready) ? linkSwissAccent : Color.secondary)
                                    .opacity(isDark ? 0.18 : 0.12),
                                in: Capsule()
                            )
                    }
                    Text(relayHumanText(link))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Toggle(
                    "开启跨设备远控访问",
                    isOn: Binding(
                        get: { ui.optimisticRemoteEnabled ?? link.remoteEnabled },
                        set: { enabled in
                            ui.setOptimisticRemoteEnabled(enabled)
                            onSendAction(
                                FleetBridgeActionCommand(
                                    targetSlot: .link,
                                    action: "set_remote_enabled",
                                    arguments: ["enabled": enabled ? "true" : "false"]
                                )
                            )
                        }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(linkSwissAccent)
                .disabled(link.isMutating)
            }

            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text("端到端加密通道")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(ready ? linkSwissAccent : .secondary)
                .padding(.horizontal, 7.5)
                .padding(.vertical, 3)
                .background((ready ? linkSwissAccent : Color.primary).opacity(isDark ? 0.14 : 0.09), in: Capsule())

                Button {
                    withAnimation(.snappy(duration: 0.16)) {
                        ui.isAccountExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: link.accountSignedIn ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(link.accountSignedIn ? "同账号免扫码已绑定" : "绑定账号免扫码")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(link.accountSignedIn ? linkSwissAccent : Color.orange)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 3)
                    .background(
                        (link.accountSignedIn ? linkSwissAccent : Color.orange).opacity(isDark ? 0.15 : 0.10),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)
            }

            if let pairing = link.activePairing {
                inlineQRCodeCard(pairing)
            } else {
                HStack(spacing: 8) {
                    let canPair = link.remoteEnabled && link.relayStatus == "ready" && !link.isMutating
                    Button {
                        ui.copiedPairing = false
                        onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "create_pairing"))
                    } label: {
                        Label("生成扫码配对二维码", systemImage: "qrcode")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(canPair ? .white : .secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6.5)
                            .background(
                                LinearGradient(
                                    colors: canPair
                                        ? [linkSwissAccent, linkSwissAccent.opacity(0.86)]
                                        : [Color.secondary.opacity(0.20), Color.secondary.opacity(0.14)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                ),
                                in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canPair)

                    if link.remoteEnabled && link.relayStatus != "ready" {
                        Button("重连中继") {
                            onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "reconnect_remote"))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(13)
        .oplMenuBarCard(tint: heroTint, isHero: true, cornerRadius: 14)
    }

    private func desktopControlSection(_ link: FleetLinkSlotPayload) -> some View {
        let isDark = colorScheme == .dark
        let desktop = link.desktop
        let installState = desktop?.crossdeskInstallState ?? (desktop?.crossdeskInstalled == true ? "installed" : "not_installed")
        let isInstalling = installState == "downloading" || installState == "verifying"
        let isFailed = installState == "failed"
        let needsScreenRec = desktop?.crossdeskInstalled == true && desktop?.crossdeskRunning == true && desktop?.screenRecordingGranted == false
        let needsAccessibility = desktop?.crossdeskInstalled == true && desktop?.crossdeskRunning == true && desktop?.accessibilityGranted == false
        let crossdeskReady = desktop?.crossdeskInstalled == true && desktop?.crossdeskConnected == true && !needsScreenRec && !needsAccessibility

        let summaryText: String = {
            guard let desktop else { return "加载中" }
            if isInstalling {
                if installState == "verifying" { return "校验组件中" }
                return desktop.crossdeskInstallProgress.map { "下载中 \($0)%" } ?? "下载组件中"
            }
            if isFailed {
                return "下载失败"
            }
            if !desktop.crossdeskInstalled && !desktop.rustdeskAvailable {
                return "按需开启"
            }
            if needsScreenRec {
                return "需授予屏幕录制"
            }
            if needsAccessibility {
                return "需授予辅助功能"
            }
            if desktop.crossdeskConnected {
                return desktop.crossdeskDeviceId.map { "CrossDesk \($0)" } ?? "CrossDesk 已在线"
            }
            if desktop.crossdeskInstalled {
                if desktop.crossdeskLegacyPreserved { return "独立版已保留" }
                return desktop.crossdeskRunning ? "CrossDesk 连接中" : "已就绪 · 待开启"
            }
            return desktop.rustdeskDeviceId.map { "RustDesk \($0)" } ?? "按需开启"
        }()

        let statusTint: Color = if needsScreenRec || needsAccessibility || isFailed {
            .orange
        } else if crossdeskReady || isInstalling {
            linkSwissAccent
        } else {
            .secondary
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "macwindow.on.rectangle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(statusTint)
                    .frame(width: 22, height: 22)
                    .background(statusTint.opacity(isDark ? 0.18 : 0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("远程桌面")
                            .font(.caption.weight(.semibold))
                        if let cdId = desktop?.crossdeskDeviceId, !cdId.isEmpty {
                            Text(cdId)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(statusTint)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1)
                                .background(statusTint.opacity(isDark ? 0.16 : 0.10), in: Capsule())
                        }
                    }
                    if let desktop {
                        let hostText = desktop.crossdeskServerHost ?? "desk.medopl.com"
                        if isInstalling {
                            Text(installState == "verifying"
                                ? "正在校验 CrossDesk 组件 SHA-256 与执行签名…"
                                : "正在从官方镜像按需下载 CrossDesk 组件…")
                                .font(.caption2)
                                .foregroundStyle(linkSwissAccent)
                                .lineLimit(1)
                        } else if isFailed {
                            Text(desktop.crossdeskInstallError ?? "远程桌面组件下载失败，请点击重试")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                        } else {
                            Text(desktop.crossdeskConnected
                                ? "CrossDesk 在线 · \(hostText)"
                                : (desktop.crossdeskLegacyPreserved
                                    ? "检测到独立 CrossDesk · 保持不覆盖"
                                    : (desktop.crossdeskInstalled
                                        ? (desktop.crossdeskRunning ? "CrossDesk 正在连接 \(hostText)…" : "CrossDesk 组件已缓存 · 点击即可启动")
                                        : "首次开启时从 dl.medopl.com 按需校验下载")))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    } else {
                        Text("正在读取远程桌面组件状态…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 4)

                if let desktop {
                    if isInstalling {
                        Button("取消") {
                            onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "disable_crossdesk"))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(link.isMutating)
                    } else if !desktop.crossdeskLegacyPreserved && (!desktop.crossdeskInstalled || !desktop.crossdeskRunning) {
                        Button(isFailed ? "重试下载" : (desktop.crossdeskInstalled ? "启动远程桌面" : "开启远程桌面")) {
                            onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "enable_crossdesk"))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(isFailed ? .orange : linkSwissAccent)
                        .controlSize(.mini)
                        .disabled(link.isMutating)
                    } else {
                        Text(summaryText)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(statusTint)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(statusTint.opacity(isDark ? 0.16 : 0.10), in: Capsule())

                        if !desktop.crossdeskLegacyPreserved && desktop.crossdeskRunning {
                            Button("关闭") {
                                onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "disable_crossdesk"))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .disabled(link.isMutating)
                        }
                    }
                } else {
                    Text(summaryText)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(statusTint)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(statusTint.opacity(isDark ? 0.16 : 0.10), in: Capsule())
                }
            }

            if isInstalling, let pct = desktop?.crossdeskInstallProgress {
                ProgressView(value: Double(min(100, max(0, pct))), total: 100.0)
                    .progressViewStyle(.linear)
                    .tint(linkSwissAccent)
            }

            if needsScreenRec || needsAccessibility {
                HStack(spacing: 6) {
                    Text("远程桌面依赖 OPL Fleet Bridge 的\(needsScreenRec ? "「屏幕录制」" : "")\(needsScreenRec && needsAccessibility ? "与" : "")\(needsAccessibility ? "「辅助功能」" : "")权限。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if needsScreenRec {
                        Button("授权录屏") {
                            onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "prompt_screen_recording"))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    if needsAccessibility {
                        Button("授权辅助") {
                            onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "prompt_accessibility"))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(isDark ? 0.12 : 0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if let desktop {
                HStack(spacing: 6) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Text(desktop.rustdeskConfigured
                        ? "RustDesk \(desktop.rustdeskDeviceId ?? "") · 已接入"
                        : (desktop.rustdeskAvailable ? "RustDesk 已安装 · 待接入" : "可选 RustDesk 未安装"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button(desktop.rustdeskConfigured ? "同步" : "一键接入") {
                        onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "configure_rustdesk"))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(link.isMutating)
                }
            }
        }
        .padding(11)
        .oplMenuBarCard(tint: needsScreenRec || needsAccessibility ? .orange : nil, cornerRadius: 13)
    }

    private func inlineQRCodeCard(_ pairing: LinkPairingSnapshot) -> some View {
        let isDark = colorScheme == .dark
        return TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let remaining = pairing.secondsRemaining(now: context.date)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("用手机、平板或网页版 OPL Link 扫码直连", systemImage: "qrcode.viewfinder")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(remaining > 0 ? "有效 \(remaining)s" : "已过期")
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(remaining > 15 ? linkSwissAccent : Color.orange)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            (remaining > 15 ? linkSwissAccent : Color.orange).opacity(isDark ? 0.18 : 0.11),
                            in: Capsule()
                        )
                }

                HStack(alignment: .center, spacing: 12) {
                    if let qrImage = Self.makeQRCodeImage(for: pairing.pairingURL) {
                        Image(nsImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 96, height: 96)
                            .padding(6)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .shadow(color: Color.black.opacity(0.08), radius: 3, x: 0, y: 1)
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        if let fp = pairing.hostFingerprint, !fp.isEmpty {
                            Text("核对本机公钥指纹")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(fp)
                                .font(.system(.caption, design: .monospaced).weight(.bold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    isDark ? Color.white.opacity(0.08) : Color.white,
                                    in: RoundedRectangle(cornerRadius: 5)
                                )
                                .textSelection(.enabled)
                        }
                        Text("单次有效，扫码后直接建立加密连接。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 6) {
                            Button(ui.copiedPairing ? "✓ 已复制" : "复制链接") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(pairing.pairingURL, forType: .string)
                                ui.copiedPairing = true
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(linkSwissAccent)
                            .controlSize(.mini)

                            Button("刷新") {
                                ui.copiedPairing = false
                                onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "create_pairing"))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)

                            Button("收起") {
                                onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "clear_pairing"))
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.mini)
                        }
                    }
                }
            }
            .padding(10)
            .background(
                OPLMenuBarStyle.subRowFillColor(isDark: isDark),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(linkSwissAccent.opacity(isDark ? 0.24 : 0.16), lineWidth: 0.7)
            }
        }
    }

    // 2. Card: Local Harnesses
    private func harnessesCollapsibleSection(_ link: FleetLinkSlotPayload) -> some View {
        let isDark = colorScheme == .dark
        return OPLMenuBarCollapsibleSection(
            title: "可用工具",
            systemImage: "cpu.fill",
            summary: "\(link.onlineHarnesses) 个可远控",
            iconTint: linkSwissAccent,
            cardStyle: true,
            attentionOnlyDot: true,
            isExpanded: $ui.isHarnessesExpanded
        ) {
            VStack(alignment: .leading, spacing: 8) {
                if !link.harnesses.isEmpty {
                    VStack(spacing: 5) {
                        ForEach(LinkHarnessItem.displayOrder(link.harnesses)) { item in
                            let isEnabled = ui.optimisticHarnessEnabled[item.id] ?? item.isEnabled
                            let visuals = harnessVisuals(for: item.name)
                            let activeReady = isEnabled && item.online
                            HStack(spacing: 8) {
                                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                    .fill((isEnabled ? visuals.tint : Color.secondary).opacity(isDark ? 0.18 : 0.12))
                                    .frame(width: 21, height: 21)
                                    .overlay {
                                        Image(systemName: visuals.symbol)
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(isEnabled ? visuals.tint : .secondary)
                                    }

                                Text(item.name)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .layoutPriority(1)

                                Spacer(minLength: 4)

                                let badgeLabel = item.isReadOnly ? "\(item.statusLabel) · 只读" : item.statusLabel
                                Text(badgeLabel)
                                    .font(.system(size: 10, weight: activeReady ? .semibold : .regular))
                                    .foregroundStyle(activeReady ? linkSwissAccent : .secondary)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2)
                                    .background(
                                        activeReady
                                            ? linkSwissAccent.opacity(isDark ? 0.15 : 0.11)
                                            : (isDark ? Color.white.opacity(0.06) : Color.white),
                                        in: Capsule()
                                    )

                                Toggle(
                                    item.name,
                                    isOn: Binding(
                                        get: { ui.optimisticHarnessEnabled[item.id] ?? item.isEnabled },
                                        set: { enabled in
                                            ui.setOptimisticHarnesses(item.harnessIds, enabled: enabled)
                                            onSendAction(
                                                FleetBridgeActionCommand(
                                                    targetSlot: .link,
                                                    action: "set_harnesses_enabled",
                                                    arguments: [
                                                        "ids": item.harnessIds.joined(separator: ","),
                                                        "enabled": enabled ? "true" : "false",
                                                    ]
                                                )
                                            )
                                        }
                                    )
                                )
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .tint(linkSwissAccent)
                                .controlSize(.mini)
                                .disabled(link.isMutating)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5.5)
                            .background(
                                OPLMenuBarStyle.subRowFillColor(isDark: isDark),
                                in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            )
                            .opacity(isEnabled ? 1.0 : 0.56)
                        }
                    }
                } else {
                    Text("已启用 \(link.onlineHarnesses) 个可用工具。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("远程执行审批策略")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker(
                        "远程执行审批策略",
                        selection: Binding(
                            get: { link.approvalMode == "manual" ? "manual" : "auto" },
                            set: { mode in
                                onSendAction(
                                    FleetBridgeActionCommand(
                                        targetSlot: .link,
                                        action: "set_approval_mode",
                                        arguments: ["mode": mode]
                                    )
                                )
                            }
                        )
                    ) {
                        Text("自动执行").tag("auto")
                        Text("OPL Link 确认").tag("manual")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(link.isMutating)
                }
                .padding(.top, 2)
            }
        }
    }

    private func harnessVisuals(for name: String) -> (symbol: String, tint: Color) {
        let lower = name.lowercased()
        if lower.contains("codex") { return ("terminal.fill", .blue) }
        if lower.contains("antigravity") || lower.contains("agy") { return ("wand.and.stars", .indigo) }
        if lower.contains("claude") { return ("sparkle", .orange) }
        if lower.contains("deepseek") || lower.contains("协作") { return ("bolt.horizontal.fill", .teal) }
        return ("cpu", .indigo)
    }

    // 3. Card: Paired Remote Devices
    private func devicesCollapsibleSection(_ link: FleetLinkSlotPayload) -> some View {
        let summary = link.pairedDevices > 0
            ? "在线 \(link.connectedDevices)/\(link.pairedDevices) 台"
            : "暂无设备"

        return OPLMenuBarCollapsibleSection(
            title: "已授权远程设备",
            systemImage: "iphone",
            summary: summary,
            iconTint: linkSwissAccent,
            cardStyle: true,
            attentionOnlyDot: true,
            isExpanded: $ui.isDevicesExpanded
        ) {
            if link.devices.isEmpty {
                Text("当前暂无已授权设备 · 同账号登录自动发现，免登录可点击上方生成二维码扫码。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 6) {
                    ForEach(LinkPairedDeviceItem.displayOrder(link.devices)) { dev in
                        HStack(spacing: 8) {
                            Image(systemName: "iphone")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(dev.isConnected ? linkSwissAccent : .secondary)
                                .frame(width: 22, height: 22)
                                .background(
                                    (dev.isConnected ? linkSwissAccent : Color.secondary).opacity(0.14),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                            VStack(alignment: .leading, spacing: 1) {
                                Text(dev.deviceName)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                HStack(spacing: 4) {
                                    Text(dev.isConnected ? "当前在线" : "离线")
                                        .foregroundStyle(dev.isConnected ? linkSwissAccent : .secondary)
                                    if let seen = dev.lastSeenLabel, !seen.isEmpty {
                                        Text("· \(seen)")
                                    }
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("移除") {
                                onSendAction(
                                    FleetBridgeActionCommand(
                                        targetSlot: .link,
                                        action: "revoke_device",
                                        arguments: ["device_id": dev.deviceId]
                                    )
                                )
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.mini)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            OPLMenuBarStyle.subRowFillColor(isDark: colorScheme == .dark),
                            in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        )
                    }
                }
            }
        }
    }

    private var linkSwissAccent: Color {
        colorScheme == .dark
            ? Color(red: 0.220, green: 0.741, blue: 0.973)
            : Color(red: 0.012, green: 0.412, blue: 0.631)
    }

    // 4. Card: OPL Cloud Account Auto-Discovery
    private func accountCollapsibleSection(_ link: FleetLinkSlotPayload) -> some View {
        let summary = link.accountSignedIn ? (link.accountEmail ?? "已绑定") : "未登录"

        return OPLMenuBarCollapsibleSection(
            title: "OPL Cloud 账号（单点互通）",
            systemImage: "person.badge.key.fill",
            summary: summary,
            statusColor: link.accountSignedIn ? linkSwissAccent : .orange,
            iconTint: linkSwissAccent,
            cardStyle: true,
            attentionOnlyDot: true,
            isExpanded: $ui.isAccountExpanded
        ) {
            if link.accountSignedIn && !ui.showAccountSignInForm {
                HStack(spacing: 8) {
                    Text("已与模型网关共享同一 OPL Cloud 登录态；同账号手机、平板或网页版 OPL Link 免扫码自动发现此设备。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Menu {
                        Button("在浏览器打开 OPL Cloud 账号中心") {
                            onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "open_gateway_portal"))
                        }
                        Button("更换账号（退出当前远控授权）", role: .destructive) {
                            onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "sign_out_account"))
                        }
                    } label: {
                        Label("账号", systemImage: "ellipsis.circle")
                            .font(.caption)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            } else if link.pending2FA {
                VStack(alignment: .leading, spacing: 6) {
                    Text("输入双重认证（2FA）6 位验证码")
                        .font(.caption.weight(.semibold))
                    TextField("6 位动态验证码", text: $ui.totpInput)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    HStack(spacing: 8) {
                        Button("验证并同步登录") {
                            onSendAction(
                                FleetBridgeActionCommand(
                                    targetSlot: .link,
                                    action: "verify_2fa",
                                    arguments: ["code": ui.totpInput.trimmingCharacters(in: .whitespacesAndNewlines)]
                                )
                            )
                            ui.totpInput = ""
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(ui.totpInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || link.isMutating)

                        Button("取消") {
                            onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "cancel_sign_in"))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("与模型网关共用同一 OPL Cloud 账号，一次登录或复用本机账号即可同时激活 API Key 路由与设备免扫码发现。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    if ui.showAccountSignInForm {
                        VStack(alignment: .leading, spacing: 6) {
                            TextField("OPL Cloud 账号邮箱", text: $ui.emailInput)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                            SecureField("密码", text: $ui.passwordInput)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .onSubmit { submitLinkSignIn() }
                            HStack(spacing: 6) {
                                Button("登录并同步") {
                                    submitLinkSignIn()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(
                                    ui.emailInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                        || ui.passwordInput.isEmpty
                                        || link.isMutating
                                )
                                Spacer()
                                Button("取消") {
                                    ui.showAccountSignInForm = false
                                    ui.passwordInput = ""
                                }
                                .buttonStyle(.borderless)
                                .controlSize(.small)
                            }
                        }
                    } else {
                        HStack(spacing: 6) {
                            if link.oplCliAvailable {
                                Button("复用本机 OPL Cloud 账号") {
                                    onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "reuse_opl_account"))
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(link.isMutating)
                            }
                            if link.oplCliAvailable {
                                Button("账号密码登录") {
                                    ui.showAccountSignInForm = true
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            } else {
                                Button("账号密码登录") {
                                    ui.showAccountSignInForm = true
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }

                            Button("账号中心") {
                                onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "open_gateway_portal"))
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private func submitLinkSignIn() {
        let email = ui.emailInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty, !ui.passwordInput.isEmpty else { return }
        onSendAction(
            FleetBridgeActionCommand(
                targetSlot: .link,
                action: "sign_in_account",
                arguments: ["email": email, "password": ui.passwordInput]
            )
        )
        ui.passwordInput = ""
        ui.showAccountSignInForm = false
    }

    // 5. Card: One Person Lab Desktop Workbench
    private func oplWorkbenchCollapsibleSection(_ link: FleetLinkSlotPayload) -> some View {
        let summary = link.oplAppConnected
            ? (link.oplAppRunningCount > 0 ? "运行中 (\(link.oplAppRunningCount))" : "在线")
            : "未启动"

        return OPLMenuBarCollapsibleSection(
            title: "One Person Lab 工作台",
            systemImage: "macwindow.badge.plus",
            summary: summary,
            iconTint: .purple,
            cardStyle: true,
            attentionOnlyDot: true,
            isExpanded: $ui.isWorkbenchExpanded
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Button(link.oplAppConnected ? (link.oplAppWindowVisible ? "隐藏窗口" : "显示窗口") : "启动 OPL App") {
                        onSendAction(
                            FleetBridgeActionCommand(
                                targetSlot: .link,
                                action: link.oplAppConnected ? "toggle_opl_app_window" : "open_opl_app"
                            )
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("新建任务") {
                        onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "new_opl_task"))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.purple)
                    .controlSize(.small)

                    if link.oplAppConnected {
                        Button("运行状态") {
                            onSendAction(FleetBridgeActionCommand(targetSlot: .link, action: "open_opl_runtime"))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if !link.recentThreads.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("最近对话")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(link.recentThreads.prefix(5)) { thread in
                            Button {
                                onSendAction(
                                    FleetBridgeActionCommand(
                                        targetSlot: .link,
                                        action: "open_opl_thread",
                                        arguments: ["thread_id": thread.id]
                                    )
                                )
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: thread.isRunning ? "circle.dotted" : "bubble.left")
                                        .font(.caption2)
                                        .foregroundStyle(thread.isRunning ? Color.purple : .secondary)
                                    Text(thread.title)
                                        .font(.caption)
                                        .lineLimit(1)
                                    Spacer()
                                    Image(systemName: "arrow.up.forward")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func relayHumanText(_ link: FleetLinkSlotPayload) -> String {
        guard link.remoteEnabled else { return "跨设备远程访问已暂停" }
        switch link.relayStatus {
        case "ready":
            return link.connectedDevices > 0
                ? "已建立端到端加密连接 · 实时可控"
                : "云端安全中转待命 · 局域网与异地加密直连优先"
        case "connecting", "reconnecting":
            return "正在连接远控中继…"
        case "account_required":
            return "请绑定 OPL Cloud 账号或生成二维码连接客户端"
        default:
            return "远控状态：\(link.relayStatus)"
        }
    }

    private static func makeQRCodeImage(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let rep = NSCIImageRep(ciImage: outputImage.transformed(by: CGAffineTransform(scaleX: 6, y: 6)))
        let nsImage = NSImage(size: rep.size)
        nsImage.addRepresentation(rep)
        return nsImage
    }
}

// MARK: - Tab 3: Multi-Machine Fleet (Cluster KPI + Real-Time Running Stream + Semantic Topology)

public struct FleetDispatchTabView: View {
    @MainActor
    private final class ViewState: ObservableObject {
        @Published var isOnlineNodesExpanded = true
        @Published var isInactiveNodesExpanded = false
        @Published var isDispatchesExpanded = true
        @Published var showProbeDispatches = false
        @Published var expandedDispatchIds: Set<String> = []
        @Published var editingNodeID: String?
        @Published var displayName = ""
        @Published var nodeID = ""
        @Published var copiedGeminiPrompt = false
        @Published var pendingPowerTransition: [String: String] = [:]
        @Published var hoveredNodeId: String?
        @Published var hoveredActionHint: [String: String] = [:]
    }

    public let host: FleetHostSlotPayload?
    public let scrollProxy: ScrollViewProxy?
    public let onSendAction: (FleetBridgeActionCommand) -> Void
    @StateObject private var ui = ViewState()
    @Environment(\.colorScheme) private var colorScheme

    public init(
        host: FleetHostSlotPayload?,
        scrollProxy: ScrollViewProxy? = nil,
        onSendAction: @escaping (FleetBridgeActionCommand) -> Void
    ) {
        self.host = host
        self.scrollProxy = scrollProxy
        self.onSendAction = onSendAction
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            FleetPopoverGPUStripView {
                onSendAction(
                    FleetBridgeActionCommand(
                        targetSlot: .host,
                        action: "open_fleet_console",
                        arguments: $0.map { ["tab": $0.rawValue] } ?? [:]
                    )
                )
            }
            .onAppear {
                FleetGPUConsoleStore.shared.syncHostPayload(host)
            }
            .onChange(of: host) { _, nextHost in
                FleetGPUConsoleStore.shared.syncHostPayload(nextHost)
            }

            if let host {
                clusterOverviewHero(host)

                if host.geminiInstalled {
                    geminiReadinessStrip(host)
                }

                onlineNodesCollapsible(host)

                let inactiveNodes = host.sortedInactiveNodes
                if !inactiveNodes.isEmpty {
                    inactiveNodesCollapsible(inactiveNodes)
                }

                dispatchesCollapsible(host)
                    .id("fleet-dispatches-anchor")
            } else {
                HStack(spacing: 10) {
                    OPLMenuBarSymbolIcon(systemImage: "server.rack", tint: .teal)
                    Text("正在连接 OPL Fleet Host 宿主守护服务…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(13)
                .oplMenuBarCard(tint: .teal, isHero: true, cornerRadius: 14)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 10)
    }

    private func copyGeminiPromptInFleetTab() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(FleetHostSlotPayload.geminiZeroPopupRecommendedPrompt, forType: .string)
        ui.copiedGeminiPrompt = true
        onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "copy_gemini_zero_popup_prompt"))
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            ui.copiedGeminiPrompt = false
        }
    }

    private func geminiReadinessStrip(_ host: FleetHostSlotPayload) -> some View {
        let isDark = colorScheme == .dark
        let channelLive = host.geminiZeroPopupChannelLive
        let fullyAuthorized = channelLive && host.fdaGranted
        let tint: Color = channelLive ? .teal : .orange
        let statusBadgeText: String = {
            if !host.daemonAlive { return "守护离线" }
            if fullyAuthorized { return "渠道通畅" }
            if channelLive { return "基础通畅" }
            return "待配置"
        }()
        let statusText: String = {
            if fullyAuthorized {
                return host.autoApprovedCount > 0
                    ? "文件队列 IPC · 免审 MCP · 沙盒直投畅通（AX 已放行 \(host.autoApprovedCount) 次）"
                    : "文件队列 IPC 在线 · 3 路免审 MCP · 沙盒实体直投已连通"
            }
            if channelLive && !host.fdaGranted {
                return "沙盒直投已连通 · 建议授予完全磁盘访问以同步连接器"
            }
            var missing: [String] = []
            if !host.daemonAlive { missing.append("守护进程") }
            if !host.fdaGranted { missing.append("磁盘访问") }
            if !host.geminiMcpConfigured { missing.append("MCP") }
            if !host.geminiSkillInstalled { missing.append("技能") }
            if !host.geminiSandboxExecReady { missing.append("沙盒直投") }
            return "待补齐：" + (missing.isEmpty ? "配置同步" : missing.joined(separator: " / "))
        }()

        return HStack(spacing: 8) {
            Image(systemName: channelLive ? "sparkles" : "exclamationmark.triangle.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
                .background(tint.opacity(isDark ? 0.18 : 0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 5) {
                    Text("Gemini 免弹窗渠道")
                        .font(.caption.weight(.semibold))
                    HStack(spacing: 3) {
                        Circle()
                            .fill(tint)
                            .frame(width: 5, height: 5)
                        Text(statusBadgeText)
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundStyle(tint)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1)
                    .background(tint.opacity(isDark ? 0.18 : 0.11), in: Capsule())
                }
                Text(statusText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if !host.geminiFullyReady {
                Button("一键配置") {
                    onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "provision_mcp"))
                }
                .buttonStyle(.borderedProminent)
                .tint(tint)
                .controlSize(.mini)
            } else {
                Button {
                    copyGeminiPromptInFleetTab()
                } label: {
                    Label(ui.copiedGeminiPrompt ? "已复制" : "复制提示词", systemImage: ui.copiedGeminiPrompt ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .tint(.teal)
                .controlSize(.mini)
                .help("一键复制建议提示词，粘贴到 Gemini App 提醒其走免弹窗通道自动推进")

                Menu {
                    Button("复制免弹窗自动推进提示词") {
                        copyGeminiPromptInFleetTab()
                    }
                    Divider()
                    Button("重启 Gemini App 使最新配置生效") {
                        onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "restart_gemini_app"))
                    }
                    Button("重新同步 MCP 与免弹窗技能") {
                        onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "provision_mcp"))
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .oplMenuBarCard(tint: channelLive ? nil : .orange, cornerRadius: 12)
    }

    // Top Hero Strip: 3 Glanceable Cluster KPI Tiles
    private func clusterOverviewHero(_ host: FleetHostSlotPayload) -> some View {
        let onlineCount = host.onlineNodeCount
        let totalCount = host.nodes.count
        let wakeCount = host.sortedInactiveNodes.filter { $0.liveState == .sleepingWakeable || $0.wakeCapable }.count
        let activeTasks = host.totalActiveTasks
        let queuedTasks = host.effectiveQueuedJobsCount
        let isDark = colorScheme == .dark

        return HStack(spacing: 8) {
            kpiTile(
                icon: "checkmark.circle.fill",
                title: "在线机器",
                value: "\(onlineCount)",
                unit: "/ \(totalCount) 台",
                tint: onlineCount > 0 ? .teal : .orange,
                highlighted: false
            )

            Button {
                if !host.sortedInactiveNodes.isEmpty {
                    withAnimation(.snappy(duration: 0.16)) {
                        ui.isInactiveNodesExpanded.toggle()
                    }
                }
            } label: {
                kpiTile(
                    icon: "bolt.horizontal.circle.fill",
                    title: "休眠待命",
                    value: "\(wakeCount)",
                    unit: ui.isInactiveNodesExpanded ? "点击收起" : "可唤醒",
                    tint: wakeCount > 0 ? .orange : .secondary,
                    highlighted: ui.isInactiveNodesExpanded && wakeCount > 0
                )
            }
            .buttonStyle(.plain)
            .help("点击展开或收起休眠与离线机器")

            Button {
                withAnimation(.snappy(duration: 0.16)) {
                    ui.isDispatchesExpanded = true
                    scrollProxy?.scrollTo("fleet-dispatches-anchor", anchor: .top)
                }
            } label: {
                kpiTile(
                    icon: activeTasks > 0 ? "play.circle.fill" : (queuedTasks > 0 ? "hourglass.circle.fill" : "sparkles"),
                    title: activeTasks == 0 && queuedTasks > 0 ? "等待队列" : "活跃任务",
                    value: activeTasks == 0 && queuedTasks > 0 ? "\(queuedTasks)" : "\(activeTasks)",
                    unit: host.activeBreakdownLabel,
                    tint: activeTasks > 0 ? (isDark ? .cyan : .blue) : (queuedTasks > 0 ? .orange : .secondary),
                    highlighted: activeTasks > 0 || queuedTasks > 0
                )
            }
            .buttonStyle(.plain)
            .help("包含远端算力任务（Remote Compute）、等待队列（pending_queue）与本机后台编码代理（Agent Runner）")
        }
    }

    private func kpiTile(
        icon: String,
        title: String,
        value: String,
        unit: String,
        tint: Color,
        highlighted: Bool
    ) -> some View {
        let isDark = colorScheme == .dark
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: 20, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(tint == .secondary ? .secondary : .primary)
                Text(unit)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(highlighted ? tint : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .oplMenuBarCard(
            tint: tint == .secondary ? nil : tint,
            isHero: highlighted || tint == .teal,
            cornerRadius: 12
        )
        .background(
            highlighted ? tint.opacity(isDark ? 0.08 : 0.045) : Color.clear,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }

    // 1. Card: Online Machines
    private func onlineNodesCollapsible(_ host: FleetHostSlotPayload) -> some View {
        let onlineNodes = host.sortedOnlineNodes
        return OPLMenuBarCollapsibleSection(
            title: "在线算力机器",
            systemImage: "server.rack",
            summary: "\(onlineNodes.count) 台就绪",
            statusColor: onlineNodes.isEmpty ? .orange : (colorScheme == .dark ? Color(red: 0.220, green: 0.741, blue: 0.973) : Color(red: 0.012, green: 0.412, blue: 0.631)),
            iconTint: .teal,
            cardStyle: true,
            attentionOnlyDot: true,
            isExpanded: $ui.isOnlineNodesExpanded
        ) {
            if onlineNodes.isEmpty {
                Text("当前暂无在线机器，可在下方展开唤醒休眠节点。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 6) {
                    ForEach(onlineNodes) { node in
                        nodeRow(node)
                    }
                }
            }
        }
    }

    // 2. Card: Sleeping & Offline Machines
    private func inactiveNodesCollapsible(_ inactiveNodes: [FleetBridgeNodeItem]) -> some View {
        let wakeCount = inactiveNodes.filter { $0.liveState == .sleepingWakeable || $0.wakeCapable }.count
        let offlineCount = max(0, inactiveNodes.count - wakeCount)
        let summaryText: String = {
            if wakeCount > 0 && offlineCount > 0 {
                return "\(wakeCount) 可唤醒 · \(offlineCount) 离线"
            } else if wakeCount > 0 {
                return "\(wakeCount) 台可唤醒"
            }
            return "\(offlineCount) 台离线"
        }()

        return OPLMenuBarCollapsibleSection(
            title: "休眠与离线机器",
            systemImage: "moon.zzz.fill",
            summary: summaryText,
            iconTint: .orange,
            cardStyle: true,
            attentionOnlyDot: true,
            isExpanded: $ui.isInactiveNodesExpanded
        ) {
            VStack(spacing: 6) {
                ForEach(inactiveNodes) { node in
                    nodeRow(node)
                }
            }
        }
    }

    private func nodeSemanticTint(_ node: FleetBridgeNodeItem) -> Color {
        if node.isLocal {
            return colorScheme == .dark ? .cyan : .blue
        }
        switch node.liveState {
        case .leased:
            return .indigo
        case .readyLan:
            return .teal
        case .readyTailscale:
            return .teal
        case .sleepingWakeable, .drift:
            return .orange
        case .offline:
            return .secondary
        }
    }

    private func nodeRow(_ node: FleetBridgeNodeItem) -> some View {
        let isDark = colorScheme == .dark
        let tint = nodeSemanticTint(node)
        let isPureOffline = !node.liveState.isOnline && node.liveState != .sleepingWakeable && !node.wakeCapable

        return VStack(alignment: .leading, spacing: 7) {
            nodeRowContent(node, tint: tint, isPureOffline: isPureOffline)
            if ui.hoveredNodeId == node.nodeId {
                Text(ui.hoveredActionHint[node.nodeId] ?? node.hoverDetailSummary)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.leading, 38)
                    .transition(.opacity)
            }
            if ui.editingNodeID == node.nodeId {
                nodeIdentityEditor(node)
            }
        }
        .padding(.horizontal, 8.5)
        .padding(.vertical, 6.5)
        .background(
            node.isLocal
                ? (isDark ? tint.opacity(0.10) : Color(red: 0.935, green: 0.965, blue: 1.0))
                : OPLMenuBarStyle.subRowFillColor(isDark: isDark),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            if node.isLocal {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(tint.opacity(isDark ? 0.28 : 0.22), lineWidth: 0.75)
            }
        }
        .opacity(isPureOffline ? 0.58 : 1.0)
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onHover { isHovering in
            ui.hoveredNodeId = isHovering ? node.nodeId : (ui.hoveredNodeId == node.nodeId ? nil : ui.hoveredNodeId)
            if !isHovering { ui.hoveredActionHint.removeValue(forKey: node.nodeId) }
        }
    }

    private func triggerNodePowerTransition(_ nodeId: String, state: String, action: String) {
        ui.pendingPowerTransition[nodeId] = state
        onSendAction(
            FleetBridgeActionCommand(
                targetSlot: .host,
                action: action,
                arguments: ["node_id": nodeId]
            )
        )
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(12))
            if ui.pendingPowerTransition[nodeId] == state {
                ui.pendingPowerTransition.removeValue(forKey: nodeId)
            }
        }
    }

    private func nodeRowContent(_ node: FleetBridgeNodeItem, tint: Color, isPureOffline: Bool) -> some View {
        let isDark = colorScheme == .dark
        let pendingPower = ui.pendingPowerTransition[node.nodeId]
        let slotStatus = host?.slotStatus(for: node.nodeId)
        let hasRunningSlots = (slotStatus?.isBusy == true) || node.liveState == .leased || !(node.activeLeaseOwner ?? "").isEmpty
        return HStack(spacing: 8.5) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tint.opacity(node.isLocal ? (isDark ? 0.24 : 0.14) : (isDark ? 0.16 : 0.11)))
                .frame(width: 30, height: 30)
                .overlay {
                    Image(systemName: node.deviceSymbolName)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .help("\(node.displayName)（\(node.nodeId)）")

            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 4.5) {
                    Text(node.displayName)
                        .font(.caption.weight(node.isLocal ? .bold : .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.92)
                        .layoutPriority(1)

                    if node.isLocal {
                        Text("本机")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(tint)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(tint.opacity(isDark ? 0.20 : 0.12), in: Capsule())
                            .fixedSize()
                    }

                    if node.isController {
                        nodeMiniIconPill(
                            symbol: "crown.fill",
                            foreground: .indigo,
                            fill: Color.indigo.opacity(isDark ? 0.20 : 0.11),
                            tooltip: "舰队主控节点 (Controller)"
                        )
                    }

                    if let siteSymbol = node.siteSymbolName, let siteLabel = node.humanSiteLabel {
                        nodeMiniIconPill(
                            symbol: siteSymbol,
                            foreground: .secondary,
                            fill: isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.045),
                            tooltip: "部署站点：\(siteLabel)"
                        )
                    }
                }

                BridgePillFlowLayout(horizontalSpacing: 4, verticalSpacing: 4) {
                    if let slotStatus, slotStatus.shouldDisplayBadge, node.liveState.isOnline || slotStatus.isBusy {
                        let slotTint: Color = slotStatus.isFull
                            ? .orange
                            : (slotStatus.usedSlots > 0 ? .indigo : .teal)
                        let ownerTip = (node.activeLeaseOwner?.isEmpty == false) ? "（占用任务：\(node.activeLeaseOwner!)）" : ""
                        let heldTip = slotStatus.heldExclusiveTags.isEmpty
                            ? ""
                            : " · 已占互斥锁：\(slotStatus.heldExclusiveTags.joined(separator: ", "))"
                        let tagTip = slotStatus.configuredExclusiveTags.isEmpty
                            ? ""
                            : " · 配置互斥标签：\(slotStatus.configuredExclusiveTags.joined(separator: ", "))"
                        Text(slotStatus.uiCompactBadgeLabel)
                            .font(.system(size: 9, weight: .semibold).monospacedDigit())
                            .foregroundStyle(slotTint)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 5.5)
                            .frame(height: 17)
                            .background(slotTint.opacity(isDark ? 0.18 : 0.10), in: Capsule())
                            .help("并发槽位：已用 \(slotStatus.usedSlots) / 共 \(max(1, slotStatus.maxSlots))\(ownerTip)\(heldTip)\(tagTip)")
                    } else if let owner = node.activeLeaseOwner, !owner.isEmpty {
                        Text("占用 · \(owner)")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.indigo)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 6)
                            .frame(height: 17)
                            .background(Color.indigo.opacity(isDark ? 0.18 : 0.10), in: Capsule())
                            .help("占用任务：\(owner)")
                    } else if node.liveState == .drift {
                        Text("基线待同步")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .frame(height: 17)
                            .background(Color.orange.opacity(isDark ? 0.18 : 0.11), in: Capsule())
                    }
                    nodePlatformStackPill(node.platformStack, isDark: isDark)
                    nodeComputeSpecPill(node.compactComputeSpecText ?? "—", tooltip: node.computeSpecTooltip, isDark: isDark)
                    if let badge = node.aiComputeBadge { nodeAIComputePill(badge, isDark: isDark) }
                }
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !node.isLocal {
                if node.liveState == .sleepingWakeable || (!node.liveState.isOnline && node.wakeCapable) {
                    let isWaking = pendingPower == "waking"
                    Button {
                        triggerNodePowerTransition(node.nodeId, state: "waking", action: "wake_node")
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 8.5, weight: .bold))
                            Text(isWaking ? "唤醒中" : "唤醒")
                                .font(.system(size: 10.5, weight: .bold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8.5)
                        .padding(.vertical, 3.5)
                        .background(Color.orange.opacity(isWaking ? 0.72 : 1.0), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isWaking)
                    .fixedSize()
                    .help("发送局域网 WoL 魔术包远程唤醒此主机")
                    .onHover { hovering in
                        if hovering { ui.hoveredActionHint[node.nodeId] = "点击远程唤醒：通过局域网唤醒包启动这台主机" }
                        else { ui.hoveredActionHint.removeValue(forKey: node.nodeId) }
                    }
                } else if node.liveState.isOnline && !hasRunningSlots && node.sleepCapable {
                    if pendingPower == "sleeping" {
                        Text("休眠中…")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(Color.orange.opacity(isDark ? 0.16 : 0.10), in: Capsule())
                            .fixedSize()
                    } else {
                        Button {
                            triggerNodePowerTransition(node.nodeId, state: "sleeping", action: "sleep_node")
                        } label: {
                            Image(systemName: "moon.zzz")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 22, height: 22)
                                .background(
                                    isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.045),
                                    in: Circle()
                                )
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .help("远程休眠：让该主机进入低功耗待命（需要时可随时唤醒）")
                        .onHover { hovering in
                            if hovering { ui.hoveredActionHint[node.nodeId] = "点击远程休眠：让该主机进入低功耗待命，随时可唤醒" }
                            else { ui.hoveredActionHint.removeValue(forKey: node.nodeId) }
                        }
                    }
                }
            }
            Menu {
                if !node.isLocal && node.liveState.isOnline && !hasRunningSlots && node.sleepCapable {
                    Button {
                        triggerNodePowerTransition(node.nodeId, state: "sleeping", action: "sleep_node")
                    } label: {
                        Label("令该主机进入休眠待命", systemImage: "moon.zzz")
                    }
                    Divider()
                } else if !node.isLocal && (node.liveState == .sleepingWakeable || (!node.liveState.isOnline && node.wakeCapable)) {
                    Button {
                        triggerNodePowerTransition(node.nodeId, state: "waking", action: "wake_node")
                    } label: {
                        Label("远程唤醒该主机", systemImage: "bolt.fill")
                    }
                    Divider()
                }
                Button("编辑名称与节点 ID…") {
                    ui.displayName = node.displayName
                    ui.nodeID = node.nodeId
                    ui.editingNodeID = node.nodeId
                }
                Button("复制节点 ID（\(node.nodeId)）") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(node.nodeId, forType: .string)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
                    .padding(3)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("\(node.displayName)操作")
        }
    }

    private func nodeMiniIconPill(
        symbol: String,
        foreground: Color,
        fill: Color,
        tooltip: String
    ) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundStyle(foreground)
            .frame(width: 16, height: 15)
            .background(fill, in: Capsule())
            .help(tooltip)
            .accessibilityLabel(tooltip)
    }

    @ViewBuilder
    private func nodeLiveStateBadge(
        _ node: FleetBridgeNodeItem,
        tint: Color,
        isPureOffline: Bool,
        isDark: Bool
    ) -> some View {
        let fg: Color = isPureOffline ? .secondary : tint
        let bg: Color = isPureOffline
            ? (isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
            : tint.opacity(isDark ? 0.18 : 0.11)

        if let leaseOwner = node.activeLeaseOwner, !leaseOwner.isEmpty {
            HStack(spacing: 3) {
                Image(systemName: "play.fill")
                    .font(.system(size: 8, weight: .bold))
                Text(leaseOwner)
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.indigo)
            .padding(.horizontal, 5.5)
            .frame(height: 17)
            .background(Color.indigo.opacity(isDark ? 0.20 : 0.12), in: Capsule())
            .help("任务执行占用中：\(leaseOwner)")
            .accessibilityLabel("任务执行占用中：\(leaseOwner)")
        } else if node.liveState == .sleepingWakeable {
            HStack(spacing: 2.5) {
                Image(systemName: "moon.zzz.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                Image(systemName: "bolt.horizontal.fill")
                    .font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(fg)
            .padding(.horizontal, 5.5)
            .frame(height: 17)
            .background(bg, in: Capsule())
            .help(node.liveState.label)
            .accessibilityLabel(node.liveState.label)
        } else {
            Image(systemName: node.liveStateSymbolName)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(fg)
                .padding(.horizontal, 5.5)
                .frame(height: 17)
                .background(bg, in: Capsule())
                .help(node.liveState.label)
                .accessibilityLabel(node.liveState.label)
        }
    }

    @ViewBuilder
    private func nodeOSIconBadge(_ os: FleetNodeOSFamily, isDark: Bool) -> some View {
        let neutralBg = isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.045)
        switch os {
        case .macOS:
            Image(systemName: "apple.logo")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.84))
                .padding(.horizontal, 5.5)
                .frame(height: 17)
                .background(neutralBg, in: Capsule())
                .help(os.tooltip)
                .accessibilityLabel(os.tooltip)
        case .windowsWSL:
            HStack(spacing: 3.5) {
                windowsFourPaneGlyph()
                    .foregroundStyle(isDark ? Color.cyan : Color.blue)
                Rectangle()
                    .fill(Color.primary.opacity(isDark ? 0.22 : 0.14))
                    .frame(width: 0.8, height: 8.5)
                Image(systemName: "terminal.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(isDark ? Color.mint : Color.teal)
            }
            .padding(.horizontal, 5.5)
            .frame(height: 17)
            .background(
                (isDark ? Color.cyan : Color.blue).opacity(isDark ? 0.14 : 0.08),
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .strokeBorder((isDark ? Color.cyan : Color.blue).opacity(isDark ? 0.24 : 0.16), lineWidth: 0.6)
            }
            .help(os.tooltip)
            .accessibilityLabel(os.tooltip)
        case .windows:
            windowsFourPaneGlyph()
                .foregroundStyle(isDark ? Color.cyan : Color.blue)
                .padding(.horizontal, 5.5)
                .frame(height: 17)
                .background(neutralBg, in: Capsule())
                .help(os.tooltip)
                .accessibilityLabel(os.tooltip)
        case .linux:
            Image(systemName: "terminal.fill")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(isDark ? Color.mint : Color.teal)
                .padding(.horizontal, 5.5)
                .frame(height: 17)
                .background(neutralBg, in: Capsule())
                .help(os.tooltip)
                .accessibilityLabel(os.tooltip)
        }
    }

    private func windowsFourPaneGlyph() -> some View {
        VStack(spacing: 1.3) {
            HStack(spacing: 1.3) {
                RoundedRectangle(cornerRadius: 0.8, style: .continuous).frame(width: 3.8, height: 3.8)
                RoundedRectangle(cornerRadius: 0.8, style: .continuous).frame(width: 3.8, height: 3.8)
            }
            HStack(spacing: 1.3) {
                RoundedRectangle(cornerRadius: 0.8, style: .continuous).frame(width: 3.8, height: 3.8)
                RoundedRectangle(cornerRadius: 0.8, style: .continuous).frame(width: 3.8, height: 3.8)
            }
        }
    }

    private func nodeComputeSpecPill(_ text: String, tooltip: String, isDark: Bool) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold, design: .rounded).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 5.5)
            .frame(height: 17)
            .background(
                isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.045),
                in: Capsule()
            )
            .help(tooltip)
            .accessibilityLabel(tooltip)
    }

    @ViewBuilder
    private func nodePlatformStackPill(_ stack: FleetNodePlatformStack?, isDark: Bool) -> some View {
        let neutral = isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.045)
        if let stack {
            HStack(spacing: 3) {
                if stack == .windowsWSL || stack == .windows {
                    windowsFourPaneGlyph()
                        .foregroundStyle(isDark ? Color.cyan : Color.blue)
                } else {
                    Image(systemName: stack.symbolName)
                        .font(.system(size: 9, weight: .semibold))
                }
                Text(stack.label)
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(stack == .windowsWSL || stack == .windows ? (isDark ? Color.cyan : Color.blue) : .secondary)
            .padding(.horizontal, 6)
            .frame(height: 17)
            .background(neutral, in: Capsule())
        } else {
            Text("未知平台")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .frame(height: 17)
                .background(neutral, in: Capsule())
        }
    }

    private func nodeAIComputePill(_ badge: FleetNodeAIComputeBadge, isDark: Bool) -> some View {
        let tint: Color = badge.ecosystem == .cuda
            ? (isDark ? Color.green : Color(red: 0.09, green: 0.56, blue: 0.29))
            : (isDark ? Color(red: 0.76, green: 0.64, blue: 1.0) : .indigo)
        let title = badge.ecosystem == .cuda ? "CUDA" : "MLX"
        let symbol = badge.ecosystem == .cuda ? "bolt.fill" : "sparkles"
        return HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 8, weight: .bold))
            Text(title).font(.system(size: 9.5, weight: .bold)).lineLimit(1)
            HStack(alignment: .bottom, spacing: 1.5) {
                ForEach(0..<3) { index in
                    Capsule()
                        .fill(tint.opacity(index < badge.bars ? 1 : 0.22))
                        .frame(width: 2.5, height: [5.0, 7.5, 10.0][index])
                }
            }
            .frame(height: 10, alignment: .bottom)
            .padding(.leading, 1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .frame(height: 17)
        .background(tint.opacity(isDark ? 0.16 : 0.09), in: Capsule())
        .accessibilityLabel("\(title) 算力等级 \(badge.bars)/3")
    }

    private func nodeGpuSpecPill(_ text: String, tooltip: String, isDark: Bool) -> some View {
        let gpuColor: Color = isDark ? .green : Color(red: 0.09, green: 0.56, blue: 0.29)
        return HStack(spacing: 2.5) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 8, weight: .bold))
            Text(text)
                .font(.system(size: 9.5, weight: .bold, design: .rounded).monospacedDigit())
                .lineLimit(1)
        }
        .foregroundStyle(gpuColor)
        .padding(.horizontal, 5.5)
        .frame(height: 17)
        .background(gpuColor.opacity(isDark ? 0.16 : 0.095), in: Capsule())
        .help(tooltip)
        .accessibilityLabel(tooltip)
    }

    private func nodeArchDieBadge(_ arch: FleetNodeArchFamily, isDark: Bool) -> some View {
        let accent: Color = {
            switch arch {
            case .arm64:
                return isDark ? Color(red: 0.72, green: 0.60, blue: 1.0) : Color.indigo
            case .intelX86:
                return isDark ? Color.cyan : Color(red: 0.04, green: 0.44, blue: 0.82)
            case .amdX86:
                return isDark ? .orange : Color(red: 0.82, green: 0.34, blue: 0.08)
            case .x86_64:
                return .secondary
            }
        }()

        return ZStack {
            // Silicon package pins (top/bottom/left/right)
            VStack(spacing: 9.5) {
                HStack(spacing: 3) {
                    Capsule().frame(width: 1.2, height: 2)
                    Capsule().frame(width: 1.2, height: 2)
                }
                HStack(spacing: 3) {
                    Capsule().frame(width: 1.2, height: 2)
                    Capsule().frame(width: 1.2, height: 2)
                }
            }
            HStack(spacing: 9.5) {
                VStack(spacing: 3) {
                    Capsule().frame(width: 2, height: 1.2)
                    Capsule().frame(width: 2, height: 1.2)
                }
                VStack(spacing: 3) {
                    Capsule().frame(width: 2, height: 1.2)
                    Capsule().frame(width: 2, height: 1.2)
                }
            }
            // Silicon die body with etched monogram ("A" for ARM, "i" for Intel, "x" for x86)
            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .strokeBorder(accent, lineWidth: 1.1)
                .background(
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(accent.opacity(isDark ? 0.18 : 0.10))
                )
                .frame(width: 10.5, height: 10.5)
                .overlay {
                    Text(arch.dieMonogram)
                        .font(.system(size: 7.5, weight: .black, design: .rounded))
                        .foregroundStyle(accent)
                }
        }
        .foregroundStyle(accent.opacity(0.85))
        .padding(.horizontal, 4.5)
        .frame(height: 17)
        .background(accent.opacity(isDark ? 0.13 : 0.075), in: Capsule())
        .help(arch.tooltip)
        .accessibilityLabel(arch.tooltip)
    }

    private func nodeCapabilityBadge(_ cap: FleetNodeCapabilityBadge, isDark: Bool) -> some View {
        let color: Color = {
            switch cap {
            case .gpu:
                return isDark ? .green : Color(red: 0.10, green: 0.58, blue: 0.30)
            case .container:
                return isDark ? .cyan : .blue
            case .virtualization:
                return .purple
            }
        }()
        return Image(systemName: cap.symbolName)
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .frame(height: 17)
            .background(color.opacity(isDark ? 0.16 : 0.09), in: Capsule())
            .help(cap.tooltip)
            .accessibilityLabel(cap.tooltip)
    }

    private func nodeIdentityEditor(_ node: FleetBridgeNodeItem) -> some View {
        let name = ui.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = ui.nodeID
        let validID = FleetBridgeNodeItem.isValidNodeId(id)
        return VStack(alignment: .leading, spacing: 5) {
            TextField("显示名称", text: $ui.displayName)
                .accessibilityLabel("显示名称")
            TextField("节点 ID", text: $ui.nodeID)
                .accessibilityLabel("节点 ID")
            if !validID {
                Text("节点 ID 须以小写字母或数字开头，最多 63 字符，可含 . _ -，不可用 IPv4 地址。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消") { ui.editingNodeID = nil }
                Button("保存") {
                    onSendAction(FleetBridgeActionCommand(
                        targetSlot: .host,
                        action: "update_node_identity",
                        arguments: ["node_id": node.nodeId, "new_node_id": id, "display_name": name]
                    ))
                    ui.editingNodeID = nil
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.isEmpty || !validID)
            }
        }
        .controlSize(.small)
    }

    // 3. Card: Task Dispatches (Running Vivid Focus + Live Timer vs Calm Historical Stream)
    private func dispatchesCollapsible(_ host: FleetHostSlotPayload) -> some View {
        let ordered = host.sortedDispatches
        let runningItems = ordered.filter { $0.status.isRunning }
        let finishedPrimary = ordered.filter { !$0.status.isRunning && !$0.isRoutineConnectivityProbe }
        let probeItems = ordered.filter(\.isRoutineConnectivityProbe)
        let queuedItems = host.queuedJobs
        let queuedCount = host.effectiveQueuedJobsCount
        let summaryText: String = {
            if !runningItems.isEmpty && queuedCount > 0 {
                return "\(runningItems.count) 运行 · \(queuedCount) 排队"
            }
            if !runningItems.isEmpty {
                return "\(runningItems.count) 个正在运行"
            }
            if queuedCount > 0 {
                return "\(queuedCount) 个排队等待"
            }
            return finishedPrimary.isEmpty ? "无近期任务" : "近期 \(finishedPrimary.count) 条"
        }()

        return OPLMenuBarCollapsibleSection(
            title: "任务投递动态",
            systemImage: "paperplane.fill",
            summary: summaryText,
            statusColor: (!runningItems.isEmpty || queuedCount > 0) ? .orange : nil,
            iconTint: .blue,
            cardStyle: true,
            attentionOnlyDot: true,
            isExpanded: $ui.isDispatchesExpanded,
            headerTrailing: {
                if host.daemonAlive {
                    Button {
                        onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "open_matrix_wall"))
                    } label: {
                        Label("矩阵视窗", systemImage: "square.grid.2x2")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.teal)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(Color.teal.opacity(colorScheme == .dark ? 0.16 : 0.10), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        ) {
            VStack(alignment: .leading, spacing: 7) {
                if runningItems.isEmpty && finishedPrimary.isEmpty && probeItems.isEmpty && queuedCount == 0 {
                    Text("近期暂无算力投递或本地代理任务记录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    if queuedCount > 0 {
                        pendingQueueSection(host, items: queuedItems, totalCount: queuedCount)
                    }

                    if !runningItems.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(runningItems) { item in
                                dispatchAnchorCard(item, nodes: host.nodes)
                            }
                        }
                    }

                    if !finishedPrimary.isEmpty {
                        if !runningItems.isEmpty || queuedCount > 0 {
                            Text("最近完成记录")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .padding(.top, 2)
                        }
                        VStack(spacing: 6) {
                            ForEach(finishedPrimary.prefix(6)) { item in
                                dispatchAnchorCard(item, nodes: host.nodes)
                            }
                        }
                    } else if runningItems.isEmpty && queuedCount == 0 {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.teal)
                            Text("当前无运行中任务（已完成 \(probeItems.count) 次后台巡检与连通自检）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !probeItems.isEmpty {
                        Button {
                            withAnimation(.snappy(duration: 0.15)) {
                                ui.showProbeDispatches.toggle()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: ui.showProbeDispatches ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                Text("已折叠 \(probeItems.count) 条底层巡检与连通自检")
                                    .font(.caption2)
                            }
                            .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)

                        if ui.showProbeDispatches {
                            VStack(spacing: 6) {
                                ForEach(probeItems.prefix(4)) { item in
                                    dispatchAnchorCard(item, nodes: host.nodes)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func pendingQueueSection(
        _ host: FleetHostSlotPayload,
        items: [FleetQueuedJobItem],
        totalCount: Int
    ) -> some View {
        let isDark = colorScheme == .dark
        return VStack(alignment: .leading, spacing: 5.5) {
            HStack(spacing: 6) {
                Image(systemName: "hourglass")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.orange)
                Text("等待空闲槽位（\(totalCount)）")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                if host.daemonAlive {
                    Button {
                        onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "drain_pending_queue"))
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 8.5, weight: .bold))
                            Text("立即补位")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2.5)
                        .background(Color.orange.opacity(isDark ? 0.18 : 0.11), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("立即扫描空闲并发槽位并触发一次队列补位投递")
                }
            }

            if items.isEmpty {
                Text("当前有 \(totalCount) 项后台任务在守护进程持久化队列中等待空闲槽位。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(items.prefix(6).enumerated()), id: \.element.id) { index, item in
                    queuedJobCard(item, fallbackPosition: index + 1, nodes: host.nodes, isDark: isDark)
                }
            }
        }
        .padding(8)
        .background(
            Color.orange.opacity(isDark ? 0.08 : 0.055),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.orange.opacity(isDark ? 0.24 : 0.18), lineWidth: 0.8)
        }
    }

    private func queuedJobCard(
        _ item: FleetQueuedJobItem,
        fallbackPosition: Int,
        nodes: [FleetBridgeNodeItem],
        isDark: Bool
    ) -> some View {
        let pos = item.position ?? fallbackPosition
        let targetText = item.targetDisplayLabel(using: nodes)
        let slotText = item.exclusiveNode ? "独占整机" : "\(item.slots) 槽"
        let tagText = item.uiCompactExclusiveTagsLabel

        return VStack(alignment: .leading, spacing: 3.5) {
            HStack(spacing: 4.5) {
                Text("#\(pos)")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Text(targetText)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(slotText)
                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1)
                    .background(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05), in: Capsule())
                if let tagText {
                    Text(tagText)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(isDark ? 0.16 : 0.10), in: Capsule())
                        .help("互斥标签：\(item.exclusiveTags.joined(separator: ", "))")
                }
                Text(item.humanWaitReasonLabel)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Button {
                    onSendAction(
                        FleetBridgeActionCommand(
                            targetSlot: .host,
                            action: "cancel_queued_job",
                            arguments: ["queue_id": item.queueId]
                        )
                    )
                } label: {
                    Text("取消")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05), in: Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help("从等待队列中取消此任务（\(item.queueId)）")
            }

            Text(item.summary)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(item.summary)
        }
        .padding(.horizontal, 7.5)
        .padding(.vertical, 5.5)
        .background(
            OPLMenuBarStyle.subRowFillColor(isDark: isDark),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
    }

    private func carrierTint(for carrier: String?) -> Color {
        switch (carrier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "codex": return .blue
        case "gemini": return .indigo
        case "agy", "antigravity", "antigravity-cli", "antigravity-desktop": return .teal
        case "claude", "claude-code": return .orange
        case "repo-steward": return .teal
        default: return .secondary
        }
    }

    private func dispatchAnchorCard(_ item: FleetBridgeDispatchItem, nodes: [FleetBridgeNodeItem]) -> some View {
        let isDark = colorScheme == .dark
        let isRunning = item.status == .started
        let isProblem = item.status == .failed || item.status == .timedOut
        let canExpandDiagnostic = item.hasDiagnosticDetails
        let isDiagnosticExpanded = canExpandDiagnostic && ui.expandedDispatchIds.contains(item.runId)
        let highlightBarColor: Color? = isRunning
            ? (isDark ? .cyan : .blue)
            : (item.status == .failed ? .red : (item.status == .timedOut ? .orange : nil))
        let cTint = carrierTint(for: item.originCarrier)
        let targetName = item.targetDisplayName(using: nodes)

        return HStack(spacing: 0) {
            if let barColor = highlightBarColor {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(barColor)
                    .frame(width: 3)
                    .padding(.vertical, 5)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    HStack(spacing: 3) {
                        Image(systemName: item.carrierSymbolName)
                            .font(.system(size: 9, weight: .semibold))
                        Text(item.carrierBadgeTitle)
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(cTint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(cTint.opacity(isDark ? 0.17 : 0.11), in: Capsule())
                    .fixedSize(horizontal: true, vertical: false)

                    if let chLabel = item.humanRouteChannelLabel {
                        Text(chLabel)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(item.isLocalAgentRunnerJob ? Color.indigo : .secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(
                                (item.isLocalAgentRunnerJob ? Color.indigo : Color.primary)
                                    .opacity(isDark ? 0.15 : 0.08),
                                in: Capsule()
                            )
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    Image(systemName: "arrow.right")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.tertiary)

                    if let remoteHop = item.remoteTargetHost {
                        let resolvedHop = nodes.first(where: {
                            $0.nodeId.caseInsensitiveCompare(remoteHop) == .orderedSame
                                || $0.nodeId.lowercased().hasSuffix("-\(remoteHop.lowercased())")
                        })?.displayName ?? remoteHop
                        Text(resolvedHop)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(-1)
                    } else {
                        Text(targetName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(-1)
                    }

                    if item.woken {
                        Text("⚡唤醒")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    if item.promotedJobId != nil {
                        Text("转后台")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.teal)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.teal.opacity(0.14), in: Capsule())
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    Spacer(minLength: 4)

                    dispatchStatusView(item, isExpanded: isDiagnosticExpanded, canExpand: canExpandDiagnostic)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                HStack(spacing: 6) {
                    if let project = item.cleanProjectContext {
                        HStack(spacing: 3) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 8.5))
                            Text(project)
                                .font(.system(size: 10, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(Color.blue)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.blue.opacity(isDark ? 0.15 : 0.10), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }

                    let subtitle: String = {
                        if let actionTitle = item.remoteTransportActionTitle {
                            return "\(actionTitle)（经 \(targetName)）"
                        }
                        return item.humanIntentTitle
                    }()

                    Text(subtitle)
                        .font(.system(size: 11, weight: isRunning ? .semibold : .medium))
                        .foregroundStyle(isRunning ? .primary : .secondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if !isRunning, let rel = relativeTimestampText(item.startedAt) {
                        Text(rel)
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }

                let preview = item.cleanedCommandPreview
                if !preview.isEmpty && !item.isRoutineConnectivityProbe {
                    Text(preview)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if isDiagnosticExpanded {
                    VStack(alignment: .leading, spacing: 3.5) {
                        if let headline = item.diagnosticHeadline {
                            Text(headline)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(item.status == .timedOut ? Color.orange : .secondary)
                        }
                        if let excerpt = item.cleanedFailureExcerpt {
                            Text(excerpt)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.primary.opacity(0.86))
                                .lineLimit(3)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .background(
                                    Color.primary.opacity(isDark ? 0.08 : 0.045),
                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                )
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.leading, highlightBarColor != nil ? 8 : 9)
            .padding(.trailing, 9)
            .padding(.vertical, 7)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard canExpandDiagnostic else { return }
            withAnimation(.snappy(duration: 0.15)) {
                if ui.expandedDispatchIds.contains(item.runId) {
                    ui.expandedDispatchIds.remove(item.runId)
                } else {
                    ui.expandedDispatchIds.insert(item.runId)
                }
            }
        }
        .background(
            isRunning
                ? (isDark ? Color.cyan.opacity(0.10) : Color(red: 0.935, green: 0.968, blue: 1.0))
                : (isProblem
                    ? (isDark ? Color.red.opacity(0.09) : Color(red: 1.0, green: 0.955, blue: 0.955))
                    : OPLMenuBarStyle.subRowFillColor(isDark: isDark)),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            if isRunning {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder((isDark ? Color.cyan : Color.blue).opacity(isDark ? 0.34 : 0.26), lineWidth: 0.85)
            } else if isProblem {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.red.opacity(0.24), lineWidth: 0.75)
            }
        }
    }

    @ViewBuilder
    private func dispatchStatusView(
        _ item: FleetBridgeDispatchItem,
        isExpanded: Bool = false,
        canExpand: Bool = false
    ) -> some View {
        let isDark = colorScheme == .dark
        switch item.status {
        case .started:
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                let runTint: Color = isDark ? .cyan : .blue
                let elapsed = item.liveElapsedSeconds(now: context.date).map(formatElapsedSeconds) ?? ""
                HStack(spacing: 3.5) {
                    Circle()
                        .fill(runTint)
                        .frame(width: 5.5, height: 5.5)
                    Text(elapsed.isEmpty ? "运行中" : "运行中 · \(elapsed)")
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                }
                .foregroundStyle(runTint)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(runTint.opacity(isDark ? 0.18 : 0.12), in: Capsule())
            }

        case .completed:
            HStack(spacing: 3) {
                Image(systemName: "checkmark")
                    .font(.system(size: 8.5, weight: .bold))
                Text(formatDurationCompact(item.durationMs))
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            }
            .foregroundStyle(Color.teal)

        case .failed:
            let label = item.exitCode.map { "失败 (\($0))" } ?? "失败"
            HStack(spacing: 3) {
                Text(label)
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                if canExpand {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                }
            }
            .foregroundStyle(.red)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 1.5)
            .background(Color.red.opacity(0.14), in: Capsule())

        case .timedOut:
            let tint: Color = item.inferredTimeoutReason == .channelTimeout ? .pink : .orange
            HStack(spacing: 3) {
                Text(item.compactTimeoutBadgeText)
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                if canExpand {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                }
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.14), in: Capsule())

        case .unknown:
            HStack(spacing: 3) {
                Text("未知")
                    .font(.caption2)
                if canExpand {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                }
            }
            .foregroundStyle(.secondary)
        }
    }

    private func formatElapsedSeconds(_ sec: Int) -> String {
        if sec < 60 { return "\(sec)s" }
        let m = sec / 60
        let s = sec % 60
        if m < 60 { return s > 0 ? "\(m)m\(s)s" : "\(m)m" }
        return "\(m / 60)h\(m % 60)m"
    }

    private func formatDurationCompact(_ ms: Int?) -> String {
        guard let ms, ms > 0 else { return "完成" }
        if ms < 1000 { return "\(ms)ms" }
        let sec = Double(ms) / 1000.0
        if sec < 60 { return String(format: "%.1fs", sec) }
        return String(format: "%.1fm", sec / 60.0)
    }

    private func relativeTimestampText(_ iso: String) -> String? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = f1.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
        guard let date else { return nil }
        let delta = Date().timeIntervalSince(date)
        if delta < 45 { return "刚刚" }
        if delta < 3600 { return "\(max(1, Int(delta / 60))) 分钟前" }
        if delta < 86400 { return "\(Int(delta / 3600)) 小时前" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
#endif
