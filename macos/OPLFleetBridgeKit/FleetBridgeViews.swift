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
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private extension FleetBridgeTab {
    func accentTint(for scheme: ColorScheme) -> Color {
        switch self {
        case .fuel: scheme == .dark ? .cyan : .blue
        case .link: scheme == .dark ? Color(red: 0.220, green: 0.741, blue: 0.973) : Color(red: 0.012, green: 0.412, blue: 0.631)
        case .fleet: .teal
        case .services: scheme == .dark ? .mint : .green
        }
    }
}

private func swissAccentColor(_ scheme: ColorScheme) -> Color {
    scheme == .dark ? Color(red: 0.220, green: 0.741, blue: 0.973) : Color(red: 0.012, green: 0.412, blue: 0.631)
}

@MainActor
private func copyGeminiPrompt(onSendAction: (FleetBridgeActionCommand) -> Void, setCopied: @escaping @MainActor (Bool) -> Void) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(FleetHostSlotPayload.geminiZeroPopupRecommendedPrompt, forType: .string)
    setCopied(true)
    onSendAction(FleetBridgeActionCommand(targetSlot: .host, action: "copy_gemini_zero_popup_prompt"))
    Task { @MainActor in
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        setCopied(false)
    }
}

private func iconBadgeBox(_ symbol: String, tint: Color, isDark: Bool, size: CGFloat = 22, iconSize: CGFloat = 10.5, corner: CGFloat = 6, fillOpacity: Double? = nil) -> some View {
    RoundedRectangle(cornerRadius: corner, style: .continuous)
        .fill(tint.opacity(fillOpacity ?? (isDark ? 0.18 : 0.12)))
        .frame(width: size, height: size)
        .overlay { Image(systemName: symbol).font(.system(size: iconSize, weight: .semibold)).foregroundStyle(tint) }
}

private func subRowShell<Content: View>(isDark: Bool, hPad: CGFloat = 8, vPad: CGFloat = 5, corner: CGFloat = 7.5, @ViewBuilder _ content: () -> Content) -> some View {
    content().padding(.horizontal, hPad).padding(.vertical, vPad)
        .background(OPLMenuBarStyle.subRowFillColor(isDark: isDark), in: RoundedRectangle(cornerRadius: corner, style: .continuous))
}

public typealias FleetBridgeStripLabel = OPLFleetBridgeKit.FleetBridgeStripLabel

/// Left-aligned wrapping flow layout for metadata pills inside the 408pt popover.
struct BridgePillFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 4
    var verticalSpacing: CGFloat = 4
    private struct RowElement { let index: Int; let size: CGSize }
    private struct Row { var elements: [RowElement] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func computeRows(maxWidth: CGFloat?, subviews: Subviews) -> [Row] {
        guard !subviews.isEmpty else { return [] }
        let limit = maxWidth.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        var rows: [Row] = [], current = Row()
        for index in subviews.indices {
            let subview = subviews[index], natural = subview.sizeThatFits(.unspecified)
            let fitted: CGSize
            if let limit {
                if !current.elements.isEmpty && (current.width + horizontalSpacing + natural.width > limit + 0.5) { rows.append(current); current = Row() }
                if natural.width > limit {
                    let clamped = subview.sizeThatFits(ProposedViewSize(width: limit, height: nil))
                    fitted = CGSize(width: min(limit, clamped.width), height: clamped.height)
                } else { fitted = natural }
            } else { fitted = natural }
            current.elements.append(RowElement(index: index, size: fitted))
            current.width += (current.elements.count == 1 ? 0 : horizontalSpacing) + fitted.width
            current.height = max(current.height, fitted.height)
        }
        if !current.elements.isEmpty { rows.append(current) }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = computeRows(maxWidth: proposal.width, subviews: subviews)
        guard !rows.isEmpty else { return .zero }
        let maxW = rows.map(\.width).max() ?? 0
        let totalH = rows.reduce(CGFloat(0)) { $0 + $1.height } + CGFloat(max(0, rows.count - 1)) * verticalSpacing
        return CGSize(width: (proposal.width?.isFinite == true) ? min(proposal.width!, maxW) : maxW, height: totalH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in computeRows(maxWidth: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for el in row.elements {
                subviews[el.index].place(at: CGPoint(x: x, y: y + floor((row.height - el.size.height) * 0.5)), anchor: .topLeading, proposal: ProposedViewSize(el.size))
                x += el.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }
}

/// Shared OPL Cloud 2FA / Email-Password sign-in widget used by Gateway & Link tabs.
private struct OPLCloudAuthForm: View {
    let description: String
    let pending2FA: Bool
    let isBusy: Bool
    let errorText: String?
    let canReuseLocalOpl: Bool
    let allowCustomBaseURL: Bool
    let secondaryButtonTitle: String
    let onReuse: () -> Void
    let onSecondary: () -> Void
    let onSubmitCredentials: (String, String, String?) -> Void
    let onSubmit2FA: (String) -> Void
    let onCancel2FA: () -> Void
    @Binding var showForm: Bool
    @Binding var email: String
    @Binding var password: String
    @Binding var totp: String
    @Binding var customBaseURL: String
    @State private var showAdvancedURL = false

    var body: some View {
        if pending2FA {
            VStack(alignment: .leading, spacing: 6) {
                Text("输入双重认证（2FA）6 位验证码").font(.caption.weight(.semibold))
                if let errorText, !errorText.isEmpty { Text(errorText).font(.caption2).foregroundStyle(.red) }
                TextField("6 位动态验证码", text: $totp).textFieldStyle(.roundedBorder).controlSize(.small).onSubmit(submit2FA)
                HStack(spacing: 8) {
                    Button(isBusy ? "验证中…" : "验证并同步登录", action: submit2FA).buttonStyle(.borderedProminent).controlSize(.small)
                        .disabled(totp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
                    Button("取消") { totp = ""; onCancel2FA() }.buttonStyle(.bordered).controlSize(.small)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(description).font(.caption2).foregroundStyle(.secondary)
                if let errorText, !errorText.isEmpty { Text(errorText).font(.caption2).foregroundStyle(.red) }
                if showForm {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("OPL Cloud 账号邮箱", text: $email).textFieldStyle(.roundedBorder).controlSize(.small)
                        SecureField("密码", text: $password).textFieldStyle(.roundedBorder).controlSize(.small).onSubmit(submitLogin)
                        if allowCustomBaseURL && showAdvancedURL {
                            TextField("可选自定义网关地址（留空默认）", text: $customBaseURL).textFieldStyle(.roundedBorder).controlSize(.small).font(.caption.monospaced())
                        }
                        HStack(spacing: 6) {
                            Button(isBusy ? "登录中…" : "登录并同步", action: submitLogin).buttonStyle(.borderedProminent).controlSize(.small)
                                .disabled(email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty || isBusy)
                            if allowCustomBaseURL {
                                Button(showAdvancedURL ? "收起地址" : "自定义地址") { showAdvancedURL.toggle() }.buttonStyle(.borderless).controlSize(.small)
                            }
                            Spacer()
                            Button("取消") { showForm = false; password = "" }.buttonStyle(.borderless).controlSize(.small)
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        if canReuseLocalOpl {
                            Button(isBusy ? "同步中…" : "复用本机 OPL Cloud 账号", action: onReuse).buttonStyle(.borderedProminent).controlSize(.small).disabled(isBusy)
                            Button("账号密码登录") { showForm = true }.buttonStyle(.bordered).controlSize(.small)
                        } else {
                            Button("账号密码登录") { showForm = true }.buttonStyle(.borderedProminent).controlSize(.small)
                        }
                        Button(secondaryButtonTitle, action: onSecondary).buttonStyle(.borderless).controlSize(.small)
                    }
                }
            }
        }
    }

    private func submitLogin() {
        let e = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !e.isEmpty, !password.isEmpty else { return }
        let base = customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        onSubmitCredentials(e, password, base.isEmpty ? nil : base)
        password = ""
        showForm = false
    }

    private func submit2FA() {
        let code = totp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        onSubmit2FA(code)
        totp = ""
    }
}

/// Bound both horizontal and vertical dimensions before MenuBarKit wraps the surface.
struct BridgePopoverLayout<Header: View, Content: View, Footer: View>: View {
    static var surfaceWidth: CGFloat { 408 }
    let accentTint: Color
    let heightLimit: CGFloat
    @ViewBuilder let header: Header
    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer
    @State private var contentHeight: CGFloat?

    var body: some View {
        let width = Self.surfaceWidth, maxH: CGFloat = 680
        let preferredH = min(contentHeight ?? maxH, maxH)
        VStack(alignment: .leading, spacing: 0) {
            header.frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            ScrollView(.vertical, showsIndicators: false) {
                content.frame(width: width, alignment: .leading).background {
                    GeometryReader { Color.clear.preference(key: BridgeTabHeightKey.self, value: $0.size.height) }
                }
            }
            .frame(width: width)
            .onPreferenceChange(BridgeTabHeightKey.self) { contentHeight = $0 }
            .frame(minHeight: 0, idealHeight: preferredH, maxHeight: preferredH)
            .layoutPriority(-1)
            footer.frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: width).frame(maxHeight: heightLimit).clipped()
        .oplMenuBarSurface(width: width, accentTint: accentTint)
    }
}

public struct FleetBridgeUnifiedPopover<ExtraDiagnostics: View>: View {
    public static func computePopoverHeightLimit(screen: NSScreen? = nil) -> CGFloat {
        let baseHeight = [NSScreen.main?.visibleFrame.height, screen?.visibleFrame.height].compactMap { $0 }.min() ?? 900
        return max(360, floor(baseHeight * 0.85))
    }

    public static func compactBannerMessage(_ raw: String, maxCharacters: Int = 180) -> String? {
        let collapsed = raw.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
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
        state: FleetBridgeState, selectedTab: Binding<FleetBridgeTab>, updater: OPLAppUpdater, appName: String,
        versionLabel: String? = nil, notificationsEnabled: Bool = true,
        onSendAction: @escaping (FleetBridgeActionCommand) -> Void, onToggleCooperation: @escaping (Bool) -> Void,
        onSelectStripMode: ((FleetBridgeStripMode) -> Void)? = nil, onSelectKeepAwakeMode: ((FleetBridgeKeepAwakeMode) -> Void)? = nil,
        onToggleNotifications: @escaping (Bool) -> Void, onRefresh: @escaping () -> Void, onQuit: @escaping () -> Void,
        isRefreshing: Bool = false, preferencesBus: FleetBridgeBus = FleetBridgeBus(),
        pluginStatus: [FleetBridgePluginID: String] = [:], onPluginsChanged: ((FleetBridgePreferences) -> Void)? = nil,
        onToggleServicePlugin: ((String, Bool) -> Void)? = nil, onRestartServicePlugin: ((String) -> Void)? = nil,
        onRunServicePluginNow: ((String) -> Void)? = nil, onOpenServicePluginWebUI: ((String) -> Void)? = nil,
        onOpenServicePluginLog: ((String) -> Void)? = nil, onOpenServicePluginsFolder: (() -> Void)? = nil,
        actionMessage: String? = nil, actionError: String? = nil,
        onDismissActionMessage: (() -> Void)? = nil, onDismissActionError: (() -> Void)? = nil,
        maxPopoverHeight: CGFloat? = nil, @ViewBuilder extraDiagnostics: () -> ExtraDiagnostics
    ) {
        self.state = state; self._selectedTab = selectedTab; self.updater = updater; self.appName = appName
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        self.versionLabel = versionLabel ?? (Bundle.main.bundleIdentifier == "io.github.gaofeng21cn.opl-fleet-bridge"
            ? "OPL Fleet Bridge v\(shortVersion ?? "1.0.0")"
            : "Fleet Bridge v0.8.2" + (shortVersion.map { " · \($0)" } ?? ""))
        self.preferencesBus = preferencesBus; self.pluginStatus = pluginStatus
        self.actionMessage = actionMessage; self.actionError = actionError
        self.onDismissActionMessage = onDismissActionMessage; self.onDismissActionError = onDismissActionError
        self.maxPopoverHeight = maxPopoverHeight; self.onPluginsChanged = onPluginsChanged
        self.onToggleServicePlugin = onToggleServicePlugin; self.onRestartServicePlugin = onRestartServicePlugin
        self.onRunServicePluginNow = onRunServicePluginNow; self.onOpenServicePluginWebUI = onOpenServicePluginWebUI
        self.onOpenServicePluginLog = onOpenServicePluginLog; self.onOpenServicePluginsFolder = onOpenServicePluginsFolder
        self.notificationsEnabled = notificationsEnabled; self.onSendAction = onSendAction
        self.onToggleCooperation = onToggleCooperation; self.onSelectStripMode = onSelectStripMode
        self.onSelectKeepAwakeMode = onSelectKeepAwakeMode; self.onToggleNotifications = onToggleNotifications
        self.onRefresh = onRefresh; self.isRefreshing = isRefreshing; self.onQuit = onQuit
        self.extraDiagnostics = extraDiagnostics()
    }

    private var effectiveTab: FleetBridgeTab { state.availableTabs.contains(selectedTab) ? selectedTab : (state.availableTabs.first ?? .fuel) }

    public var body: some View {
        ScrollViewReader { proxy in
            BridgePopoverLayout(accentTint: effectiveTab.accentTint(for: colorScheme), heightLimit: maxPopoverHeight ?? heightLimit) {
                popoverHeader
            } content: {
                Group { if showsPlugins || state.availableTabs.isEmpty { pluginCenter } else { activeTabBody(scrollProxy: proxy) } }.id("bridge-tab-body")
            } footer: {
                VStack(alignment: .leading, spacing: 0) { actionBannersSection; footerSection }
            }
            .onChange(of: effectiveTab) { proxy.scrollTo("bridge-tab-body", anchor: .top) }
            .onChange(of: showsPlugins) { proxy.scrollTo("bridge-tab-body", anchor: .top) }
        }
        .onAppear { heightLimit = Self.computePopoverHeightLimit() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in heightLimit = Self.computePopoverHeightLimit() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { heightLimit = Self.computePopoverHeightLimit(screen: ($0.object as? NSWindow)?.screen) }
        .onReceive(NotificationCenter.default.publisher(for: .fleetBridgeOpenPluginCenter)) { _ in showsPlugins = true }
        .onReceive(NotificationCenter.default.publisher(for: .fleetBridgeOpenTab)) { _ in showsPlugins = false }
    }

    private var popoverHeader: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            if !showsPlugins, let host = state.hostPayload, state.selfSlot == .bridge, !state.onboardingDismissed,
               (!host.fdaGranted || !host.accessibilityGranted || (host.geminiInstalled && !host.geminiFullyReady)) {
                unifiedOnboardingCard(host)
            }
            if !showsPlugins, let err = state.hostPayload?.lastError, !err.isEmpty {
                if err.contains("完全磁盘访问") {
                    if state.onboardingDismissed || state.selfSlot != .bridge {
                        inlineAlertStrip(icon: "lock.shield.fill", text: err, buttonTitle: "去授权") { onSendAction(.init(targetSlot: .host, action: "open_fda_settings")) }
                    }
                } else { OPLMenuBarErrorBanner(message: err, tint: .red) }
            } else if !showsPlugins, let host = state.hostPayload, (host.flowNeedsActionCount > 0 || host.flowBlockedCount > 0) {
                inlineAlertStrip(icon: "exclamationmark.circle.fill", text: "Flow 待拍板 \(host.flowNeedsActionCount) 项 · 阻塞 \(host.flowBlockedCount) 项", buttonTitle: "打开看板") {
                    onSendAction(.init(targetSlot: .host, action: "open_flow_dashboard"))
                }
            }
            if !showsPlugins, state.availableTabs.count >= 2 { segmentedDomainBar }
        }
    }

    private func inlineAlertStrip(icon: String, text: String, buttonTitle: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.caption).foregroundStyle(.orange)
            Text(text).font(.caption.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            Button(buttonTitle, action: action).buttonStyle(.borderedProminent).tint(.orange).controlSize(.mini)
        }.padding(.horizontal, 14).padding(.vertical, 8).background(Color.orange.opacity(colorScheme == .dark ? 0.14 : 0.10))
    }

    private func unifiedOnboardingCard(_ host: FleetHostSlotPayload) -> some View {
        let isDark = colorScheme == .dark
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 7) {
                Image(systemName: "checkmark.shield.fill").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 1) {
                    Text(host.geminiInstalled ? "本机权限与免弹窗就绪引导" : "本机权限就绪引导").font(.caption.weight(.semibold))
                    Text("统一授予「OPL Fleet Bridge」单一应用，无需为子模块重复开启。").font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button("收起") { onSendAction(.init(targetSlot: .bridge, action: "dismiss_onboarding")) }.buttonStyle(.borderless).font(.caption2).foregroundStyle(.secondary)
            }
            VStack(spacing: 5) {
                onboardingCheckRow(title: "完全磁盘访问", detail: host.geminiInstalled ? "守护进程白名单读写与 Gemini 连接器开关自动同步" : "守护进程白名单读写与本地代理工具链访问", ready: host.fdaGranted, actionTitle: "去授权") {
                    onSendAction(.init(targetSlot: .host, action: "open_fda_settings"))
                }
                onboardingCheckRow(title: "辅助功能（AX）", detail: host.geminiInstalled ? "无人值守自动放行确认卡与远程键鼠控制" : "用于远程键鼠控制与本地桌面自动化（AX）", ready: host.accessibilityGranted, actionTitle: "去授权") {
                    onSendAction(.init(targetSlot: .host, action: "prompt_accessibility"))
                }
                onboardingCheckRow(title: "屏幕录制（可选）", detail: "仅在使用 CrossDesk 远程桌面画面时需要", ready: host.screenRecordingGranted, optional: true, actionTitle: "按需开启") {
                    onSendAction(.init(targetSlot: .host, action: "prompt_screen_recording"))
                }
                if host.geminiInstalled {
                    let sup = host.geminiSupervisorPluginInstalled && host.geminiAxDispatcherReady
                    let detail = host.geminiZeroPopupChannelLive
                        ? (sup ? "文件队列 IPC 在线 · 3 路免审 MCP · Gemini Supervisor 已就绪" : "文件队列 IPC 在线 · 3 路免审 MCP · 沙盒实体直投已连通")
                        : (host.geminiFullyReady ? (sup ? "3 路免审 MCP · zero-popup-exec · Gemini Supervisor 已就绪" : "3 路免审 MCP · zero-popup-exec 技能 · 沙盒实体直投已就绪") : "自动注入 MCP、zero-popup-exec 技能与 Gemini Supervisor 插件")
                    onboardingCheckRow(
                        title: host.geminiZeroPopupChannelLive ? "Gemini App · 免弹窗渠道通畅" : "Gemini App 免弹窗增强",
                        detail: detail, ready: host.geminiFullyReady,
                        secondaryReadyTitle: copiedGeminiPrompt ? "✓ 已复制" : "复制提示词",
                        secondaryReadyAction: { copyGeminiPrompt(onSendAction: onSendAction) { copiedGeminiPrompt = $0 } },
                        readyActionTitle: "重启生效", actionTitle: "一键配置"
                    ) { onSendAction(.init(targetSlot: .host, action: host.geminiFullyReady ? "restart_gemini_app" : "provision_mcp")) }
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(isDark ? Color.white.opacity(0.045) : Color(red: 0.955, green: 0.968, blue: 0.988))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.primary.opacity(isDark ? 0.10 : 0.08)).frame(height: 1 / max(1, displayScale)) }
    }

    private func onboardingCheckRow(title: String, detail: String, ready: Bool, optional: Bool = false, secondaryReadyTitle: String? = nil, secondaryReadyAction: (() -> Void)? = nil, readyActionTitle: String? = nil, actionTitle: String, action: @escaping () -> Void) -> some View {
        let isDark = colorScheme == .dark, tint: Color = ready ? .teal : (optional ? .secondary : .orange)
        return subRowShell(isDark: isDark) {
            HStack(spacing: 7) {
                Image(systemName: ready ? "checkmark.circle.fill" : (optional ? "circle.dashed" : "exclamationmark.circle.fill")).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 11, weight: .semibold))
                    Text(detail).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if ready {
                    if let t = secondaryReadyTitle, let fn = secondaryReadyAction { Button(t, action: fn).buttonStyle(.borderedProminent).tint(.teal).controlSize(.mini) }
                    if let t = readyActionTitle { Button(t, action: action).buttonStyle(.bordered).controlSize(.mini) }
                    else if secondaryReadyTitle == nil { BridgeBadgePill(text: "已就绪", tint: .teal, isDark: isDark, fontSize: 10, horizontalPadding: 6, verticalPadding: 1.5) }
                } else if optional { Button(actionTitle, action: action).buttonStyle(.bordered).controlSize(.mini) }
                else { Button(actionTitle, action: action).buttonStyle(.borderedProminent).tint(.orange).controlSize(.mini) }
            }
        }
    }

    private var segmentedDomainBar: some View {
        let isDark = colorScheme == .dark, tabs = state.availableTabs
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return HStack(spacing: 0) {
            ForEach(tabs.indices, id: \.self) { i in
                tabButton(tabs[i])
                if i + 1 < tabs.count {
                    let show = tabs[i] != effectiveTab && tabs[i + 1] != effectiveTab
                    Rectangle().fill(Color.primary.opacity(show ? (isDark ? 0.14 : 0.11) : 0)).frame(width: 1 / max(1, displayScale), height: 13).frame(width: 4).accessibilityHidden(true).allowsHitTesting(false)
                }
            }
        }
        .padding(3.5)
        .background(shape.fill(isDark ? Color(red: 0.078, green: 0.084, blue: 0.104) : Color(red: 0.896, green: 0.909, blue: 0.935)))
        .overlay { shape.strokeBorder(isDark ? Color.white.opacity(0.06) : Color(red: 0.82, green: 0.85, blue: 0.90), lineWidth: 0.65) }
        .accessibilityLabel("舰桥模块").padding(.horizontal, 12).padding(.bottom, 6)
    }

    private func tabButton(_ tab: FleetBridgeTab) -> some View {
        let selected = effectiveTab == tab, isDark = colorScheme == .dark, tint = tab.accentTint(for: colorScheme)
        let activeTasks = state.hostPayload?.totalActiveTasks ?? 0, queuedTasks = state.hostPayload?.effectiveQueuedJobsCount ?? 0
        let alerts = state.servicePlugins.filter { $0.enabled && $0.state.isAttention }.count
        let shape = RoundedRectangle(cornerRadius: 8.5, style: .continuous)
        return Button { withAnimation(.snappy(duration: 0.16)) { selectedTab = tab } } label: {
            HStack(spacing: 5.5) {
                Image(systemName: tab.systemImage).font(.system(size: 11.5, weight: selected ? .semibold : .medium)).foregroundStyle(selected ? tint : .secondary)
                Text(tab.title).font(.caption.weight(selected ? .semibold : .medium)).foregroundStyle(selected ? .primary : .secondary).lineLimit(1).minimumScaleFactor(0.85)
                if tab == .fleet && (activeTasks > 0 || queuedTasks > 0) {
                    let text = activeTasks > 0 && queuedTasks > 0 ? "\(activeTasks)+\(queuedTasks)" : (activeTasks > 0 ? "\(activeTasks)" : "⏳\(queuedTasks)")
                    Text(text).font(.system(size: 9.5, weight: .bold, design: .rounded).monospacedDigit()).foregroundStyle(selected ? .white : .orange)
                        .padding(.horizontal, 5).padding(.vertical, 1).background(selected ? Color.orange : Color.orange.opacity(isDark ? 0.22 : 0.16), in: Capsule())
                        .accessibilityLabel(queuedTasks > 0 ? "\(activeTasks) 个运行中任务，\(queuedTasks) 个排队任务" : "\(activeTasks) 个运行中任务")
                } else if tab == .services && alerts > 0 {
                    Text("\(alerts)").font(.system(size: 9.5, weight: .bold, design: .rounded).monospacedDigit()).foregroundStyle(selected ? .white : .red)
                        .padding(.horizontal, 5).padding(.vertical, 1).background(selected ? Color.red : Color.red.opacity(isDark ? 0.24 : 0.16), in: Capsule())
                        .accessibilityLabel("\(alerts) 个服务异常")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 28)
            .background {
                if selected {
                    shape.fill(isDark ? Color(red: 0.195, green: 0.208, blue: 0.246) : .white)
                        .overlay { shape.strokeBorder(LinearGradient(colors: [tint.opacity(isDark ? 0.52 : 0.30), isDark ? Color.white.opacity(0.14) : .white], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.85) }
                        .shadow(color: Color.black.opacity(isDark ? 0.28 : 0.06), radius: 3, x: 0, y: 1)
                }
            }.contentShape(shape)
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func activeTabBody(scrollProxy: ScrollViewProxy) -> some View {
        switch effectiveTab {
        case .fuel: FleetFuelPulseTabView(agent: state.agentPayload, gateway: state.gatewayPayload, peerOplReusable: (state.linkPayload?.oplCliAvailable == true) || (state.linkPayload?.accountSignedIn == true), onSendAction: onSendAction)
        case .link: FleetLinkWorkbenchTabView(link: state.linkPayload, onSendAction: onSendAction)
        case .fleet: FleetDispatchTabView(host: state.hostPayload, scrollProxy: scrollProxy, onSendAction: onSendAction)
        case .services: ServicePluginsTabView(plugins: state.servicePlugins, onToggle: { onToggleServicePlugin?($0, $1) }, onRestart: { onRestartServicePlugin?($0) }, onRunNow: { onRunServicePluginNow?($0) }, onOpenWebUI: onOpenServicePluginWebUI, onOpenLog: { onOpenServicePluginLog?($0) }, onOpenFolder: { onOpenServicePluginsFolder?() }, onRefresh: onRefresh)
        }
    }

    private var headerSection: some View {
        let title = state.isUnifiedBridgeMode ? "OPL Fleet Bridge" : appName, isDark = colorScheme == .dark
        let iconShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return HStack(alignment: .center, spacing: 11) {
            ZStack(alignment: .topTrailing) {
                iconShape.fill(LinearGradient(colors: state.hasAttentionWarning ? [.orange, .red.opacity(0.85)] : [.blue, .cyan.opacity(0.88)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 35, height: 35)
                    .overlay { iconShape.strokeBorder(Color.white.opacity(isDark ? 0.28 : 0.48), lineWidth: 0.75) }
                    .shadow(color: (state.hasAttentionWarning ? Color.orange : .blue).opacity(isDark ? 0.30 : 0.18), radius: 5, x: 0, y: 2)
                    .overlay { Image(systemName: state.statusSymbolName).font(.system(size: 15.5, weight: .bold)).foregroundStyle(.white) }
                if state.hasAttentionWarning { Circle().fill(.orange).frame(width: 8, height: 8).overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 1)).offset(x: 2, y: -2) }
            }.accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(title).font(.system(size: 14, weight: .bold)).lineLimit(1)
                    if let host = state.hostPayload, !host.daemonAlive {
                        BridgeBadgePill(text: "守护离线", tint: .red, isDark: isDark, fontSize: 10, horizontalPadding: 6, verticalPadding: 1.5)
                    } else if let host = state.hostPayload, host.geminiInstalled {
                        let live = host.geminiZeroPopupChannelLive, pillTint: Color = live ? .teal : .orange
                        Button {
                            if live { copyGeminiPrompt(onSendAction: onSendAction) { copiedGeminiPrompt = $0 } }
                            else if state.availableTabs.contains(.fleet) { withAnimation(.snappy(duration: 0.16)) { selectedTab = .fleet } }
                            else { onSendAction(.init(targetSlot: .host, action: "provision_mcp")) }
                        } label: {
                            HStack(spacing: 3.5) {
                                Circle().fill(pillTint).frame(width: 5.5, height: 5.5)
                                Text(copiedGeminiPrompt ? "✓ 已复制提示词" : (live ? "免弹窗通畅" : "免弹窗待就绪")).font(.system(size: 10, weight: .semibold)).lineLimit(1)
                            }.foregroundStyle(pillTint).padding(.horizontal, 6.5).padding(.vertical, 1.5).background(pillTint.opacity(isDark ? 0.18 : 0.11), in: Capsule())
                        }.buttonStyle(.plain)
                        .help(live ? "Gemini App 免弹窗通道畅通 · 点击一键复制免弹窗自动推进提示词" : "Gemini App 免弹窗通道尚未完全就绪 · 点击查看或配置")
                    }
                }
                headerHUDPills
            }.frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if onPluginsChanged != nil {
                    Button { withAnimation(.easeInOut(duration: 0.18)) { showsPlugins.toggle() } } label: {
                        Image(systemName: "puzzlepiece.extension").font(.system(size: 12, weight: .semibold)).foregroundStyle(showsPlugins ? Color.accentColor : .secondary)
                            .frame(width: 27, height: 27).background(showsPlugins ? Color.accentColor.opacity(0.12) : (isDark ? Color.white.opacity(0.07) : .white), in: Circle())
                    }.buttonStyle(.plain).accessibilityLabel("插件管理中心").help("插件管理中心")
                }
                Button(action: onRefresh) {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isRefreshing)) { ctx in
                        let angle = isRefreshing ? (ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.8) / 0.8) * 360.0 : 0
                        Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .semibold)).foregroundStyle(isRefreshing ? Color.accentColor : .secondary)
                            .rotationEffect(.degrees(angle)).frame(width: 27, height: 27)
                            .background(isDark ? Color.white.opacity(0.07) : .white, in: Circle())
                            .overlay { Circle().strokeBorder(isRefreshing ? Color.accentColor.opacity(0.45) : (isDark ? Color.white.opacity(0.09) : Color(red: 0.84, green: 0.87, blue: 0.92)), lineWidth: 0.65) }
                    }
                }.buttonStyle(.plain).disabled(isRefreshing)
                .accessibilityLabel(isRefreshing ? "正在刷新全部状态" : "立即刷新全部状态").help(isRefreshing ? "正在刷新全部状态…" : "立即刷新全部状态")
            }
        }.padding(.horizontal, 14).padding(.top, 13).padding(.bottom, 10)
    }

    @ViewBuilder private var headerHUDPills: some View {
        let isDark = colorScheme == .dark
        BridgePillFlowLayout(horizontalSpacing: 5, verticalSpacing: 4) {
            if let agent = state.agentPayload {
                hudPill("bolt.fill", FleetBridgeElection.compactThroughputText(agent.tokensPerSecond), agent.tokensPerSecond > 0.05 ? (isDark ? .cyan : .blue) : nil, .fuel)
            }
            if let link = state.linkPayload {
                let connected = link.remoteEnabled && link.connectedDevices > 0, ready = link.remoteEnabled && link.relayStatus == "ready"
                hudPill("iphone", !link.remoteEnabled ? "远控已关" : (connected ? "已连 \(link.connectedDevices) 台" : (ready ? "远控待命" : "连接中")), connected ? .indigo : nil, .link)
            }
            if let host = state.hostPayload, host.daemonAlive {
                let q = host.effectiveQueuedJobsCount
                if host.totalActiveTasks > 0 { hudPill("play.fill", q > 0 ? "\(host.totalActiveTasks) 运行 · \(q) 排" : "\(host.totalActiveTasks) 运行中", .orange, .fleet) }
                else if q > 0 { hudPill("hourglass", "\(q) 排队中", .orange, .fleet) }
                else if !host.nodes.isEmpty { hudPill("server.rack", "\(host.onlineNodeCount)/\(host.nodes.count) 在线", nil, .fleet) }
            }
        }
    }

    private func hudPill(_ icon: String, _ text: String, _ tint: Color?, _ targetTab: FleetBridgeTab) -> some View {
        let isDark = colorScheme == .dark
        return Button { if state.availableTabs.contains(targetTab) { withAnimation(.snappy(duration: 0.16)) { selectedTab = targetTab } } } label: {
            HStack(spacing: 3.5) {
                Image(systemName: icon).font(.system(size: 9, weight: .bold)).foregroundStyle(tint ?? .secondary)
                Text(text).font(.system(size: 10.5, weight: tint != nil ? .semibold : .medium).monospacedDigit()).foregroundStyle(tint ?? .secondary).lineLimit(1)
            }
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .background(tint.map { $0.opacity(isDark ? 0.18 : 0.11) } ?? (isDark ? Color.white.opacity(0.065) : Color.white.opacity(0.92)), in: Capsule())
            .overlay { if tint == nil { Capsule().strokeBorder(isDark ? Color.white.opacity(0.08) : Color(red: 0.84, green: 0.87, blue: 0.92), lineWidth: 0.6) } }
        }.buttonStyle(.plain)
    }

    private func footerActionPill(_ title: String, _ systemImage: String, _ tint: Color, action: @escaping () -> Void) -> some View {
        let isDark = colorScheme == .dark
        return Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage).font(.system(size: 11, weight: .semibold)).foregroundStyle(tint)
                Text(title).font(.caption.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
            }
            .padding(.horizontal, 8.5).padding(.vertical, 4.5)
            .background(isDark ? Color.white.opacity(0.07) : .white, in: Capsule())
            .overlay { Capsule().strokeBorder(isDark ? Color.white.opacity(0.09) : Color(red: 0.84, green: 0.87, blue: 0.92), lineWidth: 0.65) }
        }.buttonStyle(.plain)
    }

    private var pluginCenter: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("插件管理中心").font(.headline)
            ForEach(FleetBridgePluginID.allCases) { plugin in
                let enabled = state.enabledPlugins.contains(plugin)
                let symbol = switch plugin {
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
                            Text(plugin.platformLabel).font(.system(size: 9, weight: .medium)).padding(.horizontal, 5).padding(.vertical, 2).background(.quaternary, in: Capsule())
                        }
                        Text(plugin.summary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Text(enabled ? (pluginStatus[plugin] ?? "等待状态上报") : "已关闭").font(.caption2.weight(.medium)).foregroundStyle(enabled ? Color.accentColor : .secondary)
                    }
                    Spacer(minLength: 0)
                    Toggle(plugin.title, isOn: Binding(get: { enabled }, set: { setPlugin(plugin, enabled: $0) })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }.padding(9).oplMenuBarCard(tint: .accentColor, cornerRadius: 10)
            }
            if !state.servicePlugins.isEmpty {
                Divider().padding(.vertical, 4)
                HStack {
                    Text("外置服务插件（\(state.servicePlugins.count)）").font(.subheadline.weight(.semibold))
                    Spacer()
                    if let onOpenServicePluginsFolder { Button("打开目录", action: onOpenServicePluginsFolder).font(.caption).buttonStyle(.borderless) }
                }
                ForEach(state.servicePlugins) { service in
                    HStack(spacing: 8) {
                        OPLMenuBarSymbolIcon(systemImage: service.symbol, tint: service.state.isAttention && service.enabled ? .orange : .green)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(service.title).font(.caption.weight(.semibold))
                                Text(service.driver.badgeTitle).font(.system(size: 9, weight: .medium)).padding(.horizontal, 5).padding(.vertical, 1).background(.quaternary, in: Capsule())
                            }
                            Text(service.detail).font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if service.resolvedWebURL != nil, let open = onOpenServicePluginWebUI {
                            Button { open(service.id) } label: { Image(systemName: "safari").font(.system(size: 11, weight: .semibold)).foregroundStyle(service.enabled && service.state == .healthy ? .blue : .secondary).frame(width: 22, height: 22) }
                                .buttonStyle(.plain).help("打开 \(service.resolvedWebChipTitle) · \(service.webURL ?? "")")
                        }
                        Toggle(service.title, isOn: Binding(get: { service.enabled }, set: { onToggleServicePlugin?(service.id, $0) })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }.padding(8).oplMenuBarCard(tint: service.state.isAttention && service.enabled ? .orange : .green, cornerRadius: 9)
                }
            }
            if let preferencesError { OPLMenuBarErrorBanner(message: preferencesError, tint: .red) }
        }.padding(.horizontal, 12).padding(.bottom, 10)
    }

    private func setPlugin(_ plugin: FleetBridgePluginID, enabled: Bool) {
        var preferences = preferencesBus.readPreferences()
        if enabled { preferences.enabledPlugins.insert(plugin) } else { preferences.enabledPlugins.remove(plugin) }
        do { try preferencesBus.writePreferences(preferences); preferencesError = nil; onPluginsChanged?(preferences) }
        catch { preferencesError = "插件设置保存失败 · \(error.localizedDescription)" }
    }

    @ViewBuilder private var actionBannersSection: some View {
        if let err = actionError.flatMap({ Self.compactBannerMessage($0) }) { popoverActionBanner(err, tint: .red, isError: true, onDismiss: onDismissActionError) }
        else if let msg = actionMessage.flatMap({ Self.compactBannerMessage($0) }) { popoverActionBanner(msg, tint: .secondary, isError: false, onDismiss: onDismissActionMessage) }
    }

    private func popoverActionBanner(_ message: String, tint: Color, isError: Bool, onDismiss: (() -> Void)?) -> some View {
        let isDark = colorScheme == .dark
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill").font(.caption).foregroundStyle(tint).padding(.top, 1.5)
            Text(message).font(.caption).foregroundStyle(.primary).lineLimit(3).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            if let onDismiss {
                Button(action: onDismiss) { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 18, height: 18).contentShape(Rectangle()) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("关闭提示").accessibilityLabel("关闭提示")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8).background(tint.opacity(isDark ? 0.16 : 0.10))
        .overlay(alignment: .top) { Rectangle().fill(tint.opacity(isDark ? 0.24 : 0.18)).frame(height: 1 / max(1, displayScale)) }
    }

    private var footerSection: some View {
        OPLMenuBarFooter(updater: updater, appName: appName, versionLabel: versionLabel, onQuit: onQuit) {
            HStack(spacing: 6) {
                if state.selfSlot != .bridge || state.enabledPlugins.contains(.fleetHost) {
                    footerActionPill("Flow 看板", "rectangle.3.group", .blue) { onSendAction(.init(targetSlot: .host, action: "open_flow_dashboard")) }
                    footerActionPill("算力矩阵", "square.grid.2x2", .teal) { onSendAction(.init(targetSlot: .host, action: "open_matrix_wall")) }
                }
                if state.selfSlot != .bridge || state.enabledPlugins.contains(.gateway) {
                    footerActionPill("网关面板", "key.radiowaves.forward", .indigo) { onSendAction(.init(targetSlot: .gateway, action: "open_gateway_window")) }
                }
            }
        } moreMenu: {
            if state.selfSlot != .bridge || state.enabledPlugins.contains(.fleetHost) {
                Button("打开舰队控制台 (⌘O)…") { onSendAction(.init(targetSlot: .host, action: "open_fleet_console")) }.keyboardShortcut("o", modifiers: .command)
                Divider()
            }
            if onPluginsChanged != nil { Button("插件管理中心…") { withAnimation(.easeInOut(duration: 0.18)) { showsPlugins.toggle() } }; Divider() }
            if let onSelectStripMode {
                Menu("顶栏状态显示") {
                    ForEach(FleetBridgeStripMode.allCases) { mode in
                        Button { onSelectStripMode(mode) } label: { HStack { Text(mode.menuTitle); if state.stripMode == mode { Image(systemName: "checkmark") } } }
                    }
                }; Divider()
            }
            if let onSelectKeepAwakeMode {
                Menu("休眠与保活策略") {
                    ForEach(FleetBridgeKeepAwakeMode.allCases) { mode in
                        Button { onSelectKeepAwakeMode(mode) } label: { HStack { Text(mode.menuTitle); if state.keepAwakeMode == mode { Image(systemName: "checkmark") } } }
                    }
                    Divider()
                    Text("插电保活仅防系统空闲休眠（允许显示器熄屏）；无外显合盖防睡请搭配 Amphetamine")
                }
            }
            if state.selfSlot != .bridge {
                Toggle("合并舰队组件为单状态栏图标", isOn: Binding(get: { state.cooperationEnabled }, set: { onToggleCooperation($0) }))
            }
            Toggle("任务投递与唤醒消息通知", isOn: Binding(get: { notificationsEnabled }, set: { onToggleNotifications($0) }))
            Divider()
            extraDiagnostics
        }
    }
}

// MARK: - Tab 1: Local Machine Pulse, Dual-Track Fuel & OPL Gateway

public struct FleetFuelPulseTabView: View {
    @MainActor private final class ViewState: ObservableObject {
        @Published var isFuelExpanded = true
        @Published var isGatewayExpanded = false
        @Published var isCockpitExpanded = false
        @Published var showGatewayLoginForm = false
        @Published var gatewayEmail = ""
        @Published var gatewayPassword = ""
        @Published var gatewayTotpCode = ""
        @Published var gatewayCustomBaseURL = ""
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

    public init(agent: FleetAgentSlotPayload?, gateway: FleetGatewaySlotPayload?, peerOplReusable: Bool = false, preferencesBus: FleetBridgeBus = FleetBridgeBus(), onSendAction: @escaping (FleetBridgeActionCommand) -> Void) {
        self.agent = agent; self.gateway = gateway; self.peerOplReusable = peerOplReusable; self.preferencesBus = preferencesBus; self.onSendAction = onSendAction
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            localThroughputHero
            if (agent?.providers.isEmpty == false) || (gateway?.signedIn == true) { dualTrackFuelCollapsible(agent?.providers ?? []) }
            gatewayCollapsibleSection
            if let cockpit = agent?.cockpit { cockpitCollapsibleSection(cockpit) }
        }
        .padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 10)
        .onChange(of: agent?.windowLabel) { _, newWindow in if ui.optimisticWindow == newWindow { ui.optimisticWindow = nil } }
        .task(id: ui.optimisticWindow) {
            guard let window = ui.optimisticWindow else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled && ui.optimisticWindow == window { ui.optimisticWindow = nil }
        }
        .onAppear {
            ui.preferences = preferencesBus.readPreferences()
            if !ui.didInitGatewayDefault {
                ui.didInitGatewayDefault = true
                if gateway?.signedIn != true || (gateway?.pendingModelDiffCount ?? 0) > 0 { ui.isGatewayExpanded = true }
            }
        }
    }

    private func updateFuelPreferences(_ mutate: (inout FleetBridgePreferences) -> Void) {
        var next = preferencesBus.readPreferences(); mutate(&next); ui.preferences = next; try? preferencesBus.writePreferences(next)
    }

    @ViewBuilder private var localThroughputHero: some View {
        let isDark = colorScheme == .dark, heroAccent: Color = isDark ? .cyan : .blue
        if let agent {
            let activeWindow = ui.optimisticWindow ?? agent.windowLabel
            let windows = agent.availableWindows.isEmpty ? ["1m", "5m", "30m", "1h"] : agent.availableWindows
            let isFlowing = agent.tokensPerSecond > 0.05
            let rates: [(String, Double, Color)] = [("输入", max(0, agent.inputTokensPerSecond - agent.cachedInputTokensPerSecond), .blue), ("缓存", agent.cachedInputTokensPerSecond, .cyan), ("输出", agent.outputTokensPerSecond, .indigo), ("推理", agent.reasoningTokensPerSecond, .purple)]
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "waveform.path.ecg").font(.system(size: 11, weight: .bold)).foregroundStyle(heroAccent)
                        Text("实时吞吐脉搏").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                    HStack(spacing: 2.5) {
                        ForEach(windows, id: \.self) { win in
                            let selected = activeWindow == win
                            let label = ["1 分钟": "1m", "5 分钟": "5m", "30 分钟": "30m", "1 小时": "1h"][win] ?? win
                            Button {
                                ui.optimisticWindow = win
                                onSendAction(.init(targetSlot: .agent, action: "set_metric_window", arguments: ["window": win]))
                            } label: {
                                Text(label).font(.system(size: 10.5, weight: selected ? .bold : .medium, design: .rounded).monospacedDigit()).foregroundStyle(selected ? heroAccent : .secondary)
                                    .lineLimit(1).fixedSize(horizontal: true, vertical: false).padding(.horizontal, 6.5).padding(.vertical, 3)
                                    .background(selected ? (isDark ? heroAccent.opacity(0.22) : .white) : .clear, in: Capsule())
                                    .shadow(color: selected && !isDark ? Color.black.opacity(0.06) : .clear, radius: 2, x: 0, y: 1)
                            }.buttonStyle(.plain)
                        }
                    }.padding(2).background(isDark ? Color.white.opacity(0.065) : Color(red: 0.925, green: 0.938, blue: 0.965), in: Capsule())

                    Menu {
                        ForEach([5, 15, 30, 60], id: \.self) { sec in
                            Button { onSendAction(.init(targetSlot: .agent, action: "set_refresh_cadence", arguments: ["seconds": "\(sec)"])) } label: {
                                HStack { Text(sec == 60 ? "每 1 分钟刷新" : "每 \(sec) 秒刷新"); if agent.refreshCadenceSeconds == sec { Image(systemName: "checkmark") } }
                            }
                        }
                        Divider()
                        Button("打开 Codex 会话目录") { onSendAction(.init(targetSlot: .agent, action: "open_codex_sessions")) }
                        Button("打开 Antigravity 会话目录") { onSendAction(.init(targetSlot: .agent, action: "open_agy_sessions")) }
                        Divider()
                        Button(agent.launchAtLoginEnabled ? "✓ 登录时自动启动 Agent" : "登录时自动启动 Agent") {
                            onSendAction(.init(targetSlot: .agent, action: "set_launch_at_login", arguments: ["enabled": agent.launchAtLoginEnabled ? "false" : "true"]))
                        }
                    } label: {
                        HStack(spacing: 2.5) { Image(systemName: "clock.arrow.circlepath").font(.system(size: 10, weight: .semibold)); Text("\(agent.refreshCadenceSeconds)s").font(.system(size: 10.5, weight: .medium).monospacedDigit()) }
                            .foregroundStyle(.secondary).padding(.horizontal, 6.5).padding(.vertical, 4).background(isDark ? Color.white.opacity(0.065) : Color(red: 0.925, green: 0.938, blue: 0.965), in: Capsule())
                    }.menuStyle(.borderlessButton).fixedSize().help("采样刷新间隔与会话目录快捷入口")
                }
                HStack(alignment: .lastTextBaseline, spacing: 7) {
                    Text(detailedRateText(agent.tokensPerSecond)).font(.system(size: 35, weight: .bold, design: .rounded)).monospacedDigit().foregroundStyle(isFlowing ? .primary : .secondary).lineLimit(1).minimumScaleFactor(0.72).layoutPriority(1)
                    Text("token/s").font(.caption.weight(.semibold)).foregroundStyle(isFlowing ? heroAccent : .secondary)
                    Spacer(minLength: 10)
                    VStack(alignment: .trailing, spacing: 4) {
                        HStack(spacing: 4) { Text(String(format: "%.1f", agent.requestsPerMinute)).font(.subheadline.weight(.bold).monospacedDigit()); Text("请求/分").font(.caption2).foregroundStyle(.secondary) }
                        let pct = Int(round(agent.cacheRatio * 100))
                        BridgeBadgePill(text: "缓存命中 \(pct)%", tint: pct >= 50 ? .teal : .secondary, isDark: isDark, horizontalPadding: 7, verticalPadding: 2, neutralWhenSecondary: true)
                    }
                }
                VStack(spacing: 8) {
                    GeometryReader { geo in
                        let active = rates.filter { $0.1 > 0 }, usable = max(0, geo.size.width - CGFloat(max(0, active.count - 1)) * 1.5)
                        let widths = computeBarSegmentWidths(values: active.map(\.1), usableWidth: usable)
                        ZStack(alignment: .leading) {
                            Capsule().fill(isDark ? Color.white.opacity(0.09) : Color(red: 0.90, green: 0.92, blue: 0.96))
                            HStack(spacing: 1.5) { ForEach(active.indices, id: \.self) { i in RoundedRectangle(cornerRadius: 3.5, style: .continuous).fill(active[i].2).frame(width: widths[i]) } }
                        }.frame(width: geo.size.width, height: 7, alignment: .leading).clipShape(Capsule())
                    }.frame(height: 7).accessibilityHidden(true)
                    HStack(spacing: 6) {
                        ForEach(rates.indices, id: \.self) { i in
                            subRowShell(isDark: isDark, vPad: 6, corner: 8) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 4) { Circle().fill(rates[i].2).frame(width: 6, height: 6); Text(rates[i].0).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary) }
                                    Text(detailedRateText(rates[i].1)).font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit()).foregroundStyle(rates[i].1 > 0 ? .primary : .secondary).lineLimit(1).minimumScaleFactor(0.75)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
                HStack(spacing: 8) {
                    Label("\(agent.activeSessions) 个活跃会话", systemImage: "rectangle.stack.fill").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                    Spacer()
                    let src = agent.sources.filter(\.enabled).map(\.displayName)
                    if !src.isEmpty { Text("\(src.joined(separator: " + ")) 采集中").font(.caption2).foregroundStyle(.tertiary).lineLimit(1) }
                }
            }.padding(13).oplMenuBarCard(tint: heroAccent, isHero: true, cornerRadius: 14)
        } else {
            HStack(spacing: 10) {
                OPLMenuBarSymbolIcon(systemImage: "waveform.path.ecg", tint: heroAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("本机脉搏采集未运行").font(.subheadline.weight(.semibold))
                    Text("启动 OPL Fleet Agent 实时统计 Token/s 与配额。").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button("启动采集") { onSendAction(.init(targetSlot: .agent, action: "launch_agent_app")) }.buttonStyle(.borderedProminent).controlSize(.small)
            }.padding(13).oplMenuBarCard(tint: heroAccent, isHero: true, cornerRadius: 14)
        }
    }

    private func dualTrackFuelCollapsible(_ providers: [ProviderFuelItem]) -> some View {
        let visible = ProviderFuelItem.displayOrder(providers, preferences: ui.preferences)
        let all = ProviderFuelItem.orderedForSettings(providers, preferences: ui.preferences)
        let activeCount = visible.filter { ($0.tokensPerSecond ?? 0) > 0.05 }.count
        let summary = activeCount > 0 ? "\(activeCount) 项输出中" : (gateway?.formattedBalance ?? visible.first(where: { $0.primaryWindow != nil || $0.secondaryWindow != nil }).flatMap { p in (p.primaryWindow ?? p.secondaryWindow).map { "\(p.displayName) \(Int(round($0.remainingPercent)))%" } } ?? "\(visible.count) 项工具")
        return OPLMenuBarCollapsibleSection(title: "配额与双轨燃料", systemImage: "gauge.with.dots.needle.67percent", summary: summary, iconTint: .blue, cardStyle: true, attentionOnlyDot: true, isExpanded: $ui.isFuelExpanded, headerTrailing: {
            if !all.isEmpty { fuelPreferencesMenu(allProviders: all) }
        }) {
            VStack(alignment: .leading, spacing: 8) {
                if let gw = gateway, gw.signedIn, let bal = gw.formattedBalance { gatewayBalanceBanner(gw, formattedBalance: bal) }
                if !visible.isEmpty { VStack(alignment: .leading, spacing: 5) { ForEach(visible) { providerCard($0) } } }
                else if !providers.isEmpty { Text("已隐藏全部工具，点击右上角设置恢复").font(.caption2).foregroundStyle(.secondary).padding(.vertical, 4) }
            }
        }
    }

    private func fuelPreferencesMenu(allProviders: [ProviderFuelItem]) -> some View {
        Menu {
            ForEach(FleetBridgeFuelSortMode.allCases) { mode in
                Button { updateFuelPreferences { $0.fuelSortMode = mode } } label: { HStack { Text(mode.menuTitle); if ui.preferences.fuelSortMode == mode { Image(systemName: "checkmark") } } }
            }
            Button { updateFuelPreferences { $0.fuelAutoCollapseInactive.toggle() }; ui.manualCardExpanded.removeAll() } label: {
                HStack { Text("不活跃自动折叠"); if ui.preferences.fuelAutoCollapseInactive { Image(systemName: "checkmark") } }
            }
            Divider()
            ForEach(Array(allProviders.enumerated()), id: \.element.providerId) { idx, p in
                let cur = ui.preferences.fuelProviderDisplayModes[p.providerId] ?? .auto
                Menu(p.displayName) {
                    ForEach(FleetBridgeFuelCardMode.allCases) { mode in
                        Button {
                            updateFuelPreferences { if mode == .auto { $0.fuelProviderDisplayModes.removeValue(forKey: p.providerId) } else { $0.fuelProviderDisplayModes[p.providerId] = mode } }
                            ui.manualCardExpanded.removeValue(forKey: p.providerId)
                        } label: { HStack { Text(mode.menuTitle); if cur == mode { Image(systemName: "checkmark") } } }
                    }
                    Divider()
                    Button("上移") { moveFuelProvider(at: idx, offset: -1, in: allProviders) }.disabled(idx == 0)
                    Button("下移") { moveFuelProvider(at: idx, offset: 1, in: allProviders) }.disabled(idx >= allProviders.count - 1)
                }
            }
            if ui.preferences.fuelSortMode != .activeFirst || !ui.preferences.fuelAutoCollapseInactive || !ui.preferences.fuelProviderOrder.isEmpty || !ui.preferences.fuelProviderDisplayModes.isEmpty {
                Divider()
                Button("恢复默认排序与显示") {
                    updateFuelPreferences { $0.fuelSortMode = .custom; $0.fuelAutoCollapseInactive = false; $0.fuelProviderOrder = []; $0.fuelProviderDisplayModes = [:] }
                    ui.manualCardExpanded.removeAll()
                }
            }
        } label: { Image(systemName: "slider.horizontal.3").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).frame(width: 20, height: 20).contentShape(Rectangle()) }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("排序与折叠设置")
    }

    private func moveFuelProvider(at index: Int, offset: Int, in providers: [ProviderFuelItem]) {
        let target = index + offset; guard target >= 0, target < providers.count else { return }
        var ids = providers.map(\.providerId); ids.swapAt(index, target)
        updateFuelPreferences { $0.fuelProviderOrder = ids; $0.fuelSortMode = .custom }
    }

    private func gatewayBalanceBanner(_ gw: FleetGatewaySlotPayload, formattedBalance: String) -> some View {
        let isDark = colorScheme == .dark, shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles.rectangle.stack.fill").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(isDark ? .cyan : .blue)
                    Text("OPL Cloud 共享额度池").font(.caption.weight(.semibold))
                }
                HStack(spacing: 5) {
                    if let c = gw.todayCost { Text("今日 \(FleetBridgeDisplayFormat.money(c, currency: gw.balanceCurrency))").monospacedDigit() }
                    if let t = gw.todayTokens { Text("· \(FleetBridgeDisplayFormat.tokens(t))").monospacedDigit() }
                }.font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 1) {
                Text(formattedBalance).font(.system(size: 15.5, weight: .bold, design: .rounded).monospacedDigit()).foregroundStyle(isDark ? .cyan : .blue)
                Text("可用余额").font(.system(size: 9.5, weight: .medium)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(LinearGradient(colors: [Color.blue.opacity(isDark ? 0.18 : 0.085), Color.cyan.opacity(isDark ? 0.08 : 0.045)], startPoint: .leading, endPoint: .trailing), in: shape)
        .overlay { shape.strokeBorder((isDark ? Color.cyan : .blue).opacity(isDark ? 0.28 : 0.18), lineWidth: 0.7) }
    }

    private func providerVisuals(for id: String) -> (String, Color) {
        switch id.lowercased() {
        case "codex": ("terminal.fill", .blue)
        case "antigravity", "agy": ("wand.and.stars", .indigo)
        case "antigravity_cli", "antigravity-cli", "agy-cli": ("terminal", .indigo)
        case "gemini_app", "gemini-app", "gemini": ("sparkles", .teal)
        case "claude", "claude-code": ("sparkle", .orange)
        default: ("cpu", .cyan)
        }
    }

    private func computeBarSegmentWidths(values: [Double], usableWidth: CGFloat) -> [CGFloat] {
        guard !values.isEmpty, usableWidth > 0 else { return Array(repeating: 0, count: values.count) }
        let sum = max(0.0001, values.reduce(0) { $0 + max(0, $1) }), minSeg = min(4.0, usableWidth / CGFloat(values.count))
        var widths = values.map { usableWidth * CGFloat(max(0, $0) / sum) }, locked: CGFloat = 0, flex: [Int] = []
        for i in widths.indices { if widths[i] < minSeg { widths[i] = minSeg; locked += minSeg } else { flex.append(i) } }
        let rem = max(0, usableWidth - locked), flexSum = flex.reduce(CGFloat(0)) { $0 + widths[$1] }
        if flexSum > 0 { for i in flex { widths[i] = rem * (widths[i] / flexSum) } }
        return widths
    }

    private func providerCard(_ provider: ProviderFuelItem) -> some View {
        let isDark = colorScheme == .dark
        let matchedGroup = provider.gatewayGroupSlug.flatMap { slug in gateway?.groupQuotas.first { $0.groupSlug.lowercased() == slug.lowercased() } }
        let allWindows = [provider.primaryWindow, provider.secondaryWindow].compactMap { $0 }
        let gwBilled = provider.billingMode == .oplGatewayAPIKey
        let visibleWindows = gwBilled ? allWindows.filter { $0.remainingPercent < 99.5 } : allWindows
        let minBackup = allWindows.map(\.remainingPercent).min()
        let liveRate = max(0, provider.tokensPerSecond ?? 0), isGen = liveRate > 0.05
        let (symbol, tint) = providerVisuals(for: provider.providerId)
        let baseDetail: String = switch provider.billingMode {
        case .oplGatewayAPIKey: "OPL Cloud"
        case .customAPIKey: "API"
        case .unconfigured: "未配置"
        case .officialSubscription:
            {
                let raw = provider.accountOrEndpointLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if let prefix = raw.components(separatedBy: " · ").first, !prefix.isEmpty, raw.hasSuffix(" · \(provider.displayName)") { return prefix }
                return raw.isEmpty ? "官方订阅" : raw
            }()
        }
        let detail = (gwBilled && visibleWindows.isEmpty && minBackup != nil) ? (minBackup! >= 99.5 ? "OPL Cloud · 订阅满额" : "OPL Cloud · 备用 \(Int(round(minBackup!)))%") : baseDetail
        let calmTag = (!isGen && provider.activeSessions > 0) ? "\(provider.activeSessions) 会话" : nil
        let hasBar = gwBilled && matchedGroup?.unlimited == false && matchedGroup?.remainingQuotaUSD != nil
        let hasBody = !visibleWindows.isEmpty || hasBar
        let mode = ui.preferences.fuelProviderDisplayModes[provider.providerId] ?? .auto
        let expanded = ui.manualCardExpanded[provider.providerId] ?? (mode == .expanded || (mode == .auto && (!ui.preferences.fuelAutoCollapseInactive || provider.isActive || provider.hasLowQuotaAlert)))
        let shape = RoundedRectangle(cornerRadius: 8.5, style: .continuous), badgeTint: Color = isDark ? .cyan : .blue

        return Button {
            withAnimation(.snappy(duration: 0.16)) { ui.manualCardExpanded[provider.providerId] = !expanded }
        } label: {
            Group {
                if expanded {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            iconBadgeBox(symbol, tint: tint, isDark: isDark, fillOpacity: isGen ? (isDark ? 0.24 : 0.16) : (isDark ? 0.14 : 0.10))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(provider.displayName).font(.caption.weight(.semibold)).lineLimit(1)
                                Text(detail).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if isGen {
                                HStack(spacing: 3) { Circle().fill(badgeTint).frame(width: 5, height: 5); Text("\(detailedRateText(liveRate)) t/s").font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit()) }
                                    .foregroundStyle(badgeTint).padding(.horizontal, 7.5).padding(.vertical, 3).background(badgeTint.opacity(isDark ? 0.18 : 0.11), in: Capsule())
                            } else if let calmTag {
                                Text(calmTag).font(.system(size: 10.5, weight: .medium).monospacedDigit()).foregroundStyle(.secondary).padding(.horizontal, 6.5).padding(.vertical, 2).background(isDark ? Color.white.opacity(0.065) : .white, in: Capsule())
                            }
                            if hasBody { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary) }
                        }
                        ForEach(visibleWindows.indices, id: \.self) { windowGaugeRow(visibleWindows[$0], isBackup: gwBilled) }
                        if gwBilled, let group = matchedGroup, !group.unlimited, let remaining = group.remainingQuotaUSD {
                            let total = remaining + (group.usedQuotaUSD ?? 0)
                            HStack { Text("分组密钥余量"); Spacer(); Text(FleetBridgeDisplayFormat.money(remaining)).monospacedDigit() }.font(.caption2).foregroundStyle(.secondary)
                            if let used = group.usedQuotaUSD, used >= 0, total > 0 {
                                let pct = min(100, max(0, remaining / total * 100))
                                customProgressBar(percent: pct, tint: pct < 15 ? .red : (pct < 35 ? .orange : .blue))
                            }
                        }
                    }.padding(.horizontal, 9).padding(.vertical, 7)
                } else {
                    let minPct = visibleWindows.map(\.remainingPercent).min()
                    HStack(spacing: 7) {
                        iconBadgeBox(symbol, tint: tint, isDark: isDark, size: 18, iconSize: 9.5, corner: 5, fillOpacity: isGen ? (isDark ? 0.24 : 0.16) : (isDark ? 0.14 : 0.10))
                        Text(provider.displayName).font(.caption.weight(.semibold)).lineLimit(1)
                        Text(detail).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 4)
                        if isGen { Text("\(detailedRateText(liveRate)) t/s").font(.system(size: 10.5, weight: .bold, design: .rounded).monospacedDigit()).foregroundStyle(badgeTint) }
                        else if let minPct { Text("剩 \(Int(round(minPct)))%").font(.system(size: 10.5, weight: .semibold).monospacedDigit()).foregroundStyle(minPct < 15 ? .red : (minPct < 35 ? .orange : .secondary)) }
                        else if let calmTag { Text(calmTag).font(.system(size: 10.5, weight: .medium).monospacedDigit()).foregroundStyle(.secondary) }
                        if hasBody { Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary) }
                    }.padding(.horizontal, 9).padding(.vertical, 5.5)
                }
            }.contentShape(shape)
        }
        .buttonStyle(.plain)
        .background(isGen ? (isDark ? Color.cyan.opacity(0.09) : Color(red: 0.935, green: 0.965, blue: 1.0)) : OPLMenuBarStyle.subRowFillColor(isDark: isDark), in: shape)
        .overlay { if isGen { shape.strokeBorder(badgeTint.opacity(isDark ? 0.32 : 0.22), lineWidth: 0.8) } }
    }

    private func customProgressBar(percent: Double, tint: Color) -> some View {
        let isDark = colorScheme == .dark, clamped = min(100, max(0, percent))
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(isDark ? Color.white.opacity(0.10) : Color(red: 0.89, green: 0.91, blue: 0.95))
                if clamped > 0 { Capsule().fill(tint).frame(width: max(4, geo.size.width * CGFloat(clamped / 100.0))) }
            }
        }.frame(height: 5)
    }

    private func windowGaugeRow(_ gauge: FuelWindowGauge, isBackup: Bool = false) -> some View {
        let isDark = colorScheme == .dark
        let tint: Color = gauge.remainingPercent < 15 ? .red : (gauge.remainingPercent < 35 ? .orange : (isDark ? .cyan : .blue))
        return VStack(alignment: .leading, spacing: 3.5) {
            HStack(spacing: 4) {
                Text(isBackup ? "备用 · \(gauge.label)" : gauge.label).font(.system(size: 10.5)).foregroundStyle(.secondary)
                Spacer()
                Text("剩余 \(Int(round(gauge.remainingPercent)))%").font(.system(size: 10.5, weight: .bold).monospacedDigit()).foregroundStyle(gauge.remainingPercent < 35 ? tint : .primary)
                if let hint = gauge.resetHint, !hint.isEmpty { Text("· \(hint)").font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1) }
            }
            customProgressBar(percent: gauge.remainingPercent, tint: tint)
        }
    }

    private var gatewayCollapsibleSection: some View {
        let signedIn = gateway?.signedIn == true, hasDiff = (gateway?.pendingModelDiffCount ?? 0) > 0
        let summary = gateway.map { g -> String in
            guard g.signedIn else { return "未登录" }
            if g.pendingModelDiffCount > 0 { return "\(g.pendingModelDiffCount) 项待同步" }
            let n = g.agentTargets.filter { $0.installed && $0.gatewayActive }.count
            return n > 0 ? "\(g.groupQuotas.count) 组密钥 · \(n) 项托管" : "\(g.groupQuotas.count) 组密钥"
        } ?? "未登录"
        return OPLMenuBarCollapsibleSection(title: "OPL Cloud 模型网关", systemImage: "key.radiowaves.forward", summary: summary, statusColor: (!signedIn || hasDiff) ? .orange : swissAccentColor(colorScheme), iconTint: .indigo, cardStyle: true, attentionOnlyDot: true, isExpanded: $ui.isGatewayExpanded) {
            if let gateway, gateway.signedIn {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 6) {
                        Image(systemName: "person.crop.circle.badge.checkmark").font(.caption).foregroundStyle(.indigo)
                        if let email = gateway.accountEmail ?? gateway.accountEmailMasked { Text(email).font(.caption.weight(.medium)) }
                        Spacer()
                        Menu {
                            Button("刷新账户余额与分组密钥") { onSendAction(.init(targetSlot: .gateway, action: "refresh_gateway")) }
                            Button("探测并刷新模型白名单") { onSendAction(.init(targetSlot: .gateway, action: "probe_models")) }
                            Button("一键同步已安装 CLI") { onSendAction(.init(targetSlot: .gateway, action: "sync_all_agents")) }
                            Divider()
                            Button("打开完整网关面板…") { onSendAction(.init(targetSlot: .gateway, action: "open_gateway_window")) }
                            Button("退出 OPL Cloud 账号", role: .destructive) { onSendAction(.init(targetSlot: .gateway, action: "sign_out")) }
                        } label: { Label("账号与同步", systemImage: "ellipsis.circle").font(.caption) }.menuStyle(.borderlessButton).fixedSize()
                    }
                    if let err = gateway.lastError, !err.isEmpty { Text(err).font(.caption2).foregroundStyle(.red) }
                    else if gateway.pendingModelDiffCount > 0 {
                        HStack {
                            Text("检测到 \(gateway.pendingModelDiffCount) 项模型白名单更新").font(.caption2.weight(.medium)).foregroundStyle(.orange)
                            Spacer()
                            Button("立即同步") { onSendAction(.init(targetSlot: .gateway, action: "sync_model_changes")) }.buttonStyle(.borderedProminent).tint(.orange).controlSize(.mini)
                        }.padding(7).background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    if !gateway.agentTargets.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(GatewayAgentRoutingItem.displayOrder(gateway.agentTargets)) { target in
                                let badgeTint: Color = (target.installed && target.gatewayActive) ? (["codex": .blue, "agy": .teal, "antigravity": .teal, "claude": .orange, "claude-code": .orange][target.targetId.lowercased()] ?? .indigo) : .secondary
                                subRowShell(isDark: colorScheme == .dark, vPad: 4.5, corner: 7) {
                                    HStack(spacing: 8) {
                                        Text(target.displayName).font(.caption.weight(.medium)).foregroundStyle(target.installed ? .primary : .secondary)
                                        Spacer()
                                        BridgeBadgePill(text: target.routingBadgeTitle, tint: badgeTint, isDark: colorScheme == .dark, horizontalPadding: 7, verticalPadding: 2)
                                        if target.installed {
                                            Toggle(target.displayName, isOn: Binding(get: { target.gatewayActive }, set: {
                                                onSendAction(.init(targetSlot: .gateway, action: "set_agent_routing", arguments: ["target": target.targetId, "enabled": $0 ? "true" : "false"]))
                                            })).labelsHidden().toggleStyle(.switch).controlSize(.mini).disabled(gateway.isBusy)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                OPLCloudAuthForm(
                    description: "与 OPL Link 共用同一 OPL Cloud 账号，一次登录或复用本机账号即可同步分组 API Key 与远控设备绑定。",
                    pending2FA: gateway?.pending2FA == true, isBusy: gateway?.isBusy == true, errorText: gateway?.lastError,
                    canReuseLocalOpl: (gateway?.localOplReusable == true) || peerOplReusable, allowCustomBaseURL: true,
                    secondaryButtonTitle: "网关面板…",
                    onReuse: { onSendAction(.init(targetSlot: (gateway?.localOplReusable == true) ? .gateway : .link, action: "reuse_opl_account")) },
                    onSecondary: { onSendAction(.init(targetSlot: .gateway, action: "open_gateway_window")) },
                    onSubmitCredentials: { e, p, b in var a = ["email": e, "password": p]; if let b { a["base_url"] = b }; onSendAction(.init(targetSlot: .gateway, action: "sign_in", arguments: a)) },
                    onSubmit2FA: { onSendAction(.init(targetSlot: .gateway, action: "verify_2fa", arguments: ["code": $0])) },
                    onCancel2FA: { onSendAction(.init(targetSlot: .gateway, action: "cancel_sign_in")) },
                    showForm: $ui.showGatewayLoginForm, email: $ui.gatewayEmail, password: $ui.gatewayPassword, totp: $ui.gatewayTotpCode, customBaseURL: $ui.gatewayCustomBaseURL
                )
            }
        }
    }

    private func cockpitCollapsibleSection(_ cockpit: AgentCockpitSettingsItem) -> some View {
        OPLMenuBarCollapsibleSection(title: "Fleet Cockpit 座舱", systemImage: "display.2", summary: cockpit.statusLabel, statusColor: (cockpit.hasError || cockpit.needsPairingApproval) ? .orange : nil, iconTint: .teal, cardStyle: true, attentionOnlyDot: true, isExpanded: $ui.isCockpitExpanded) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 12) {
                    Toggle("发送聚合指标", isOn: Binding(get: { cockpit.enabled }, set: { onSendAction(.init(targetSlot: .agent, action: "set_ambient_enabled", arguments: ["enabled": $0 ? "true" : "false"])) })).toggleStyle(.switch).controlSize(.small)
                    Spacer()
                    Toggle("自动发现", isOn: Binding(get: { cockpit.autoDiscover }, set: { onSendAction(.init(targetSlot: .agent, action: "set_ambient_autodiscover", arguments: ["enabled": $0 ? "true" : "false"])) })).toggleStyle(.switch).controlSize(.small).disabled(!cockpit.enabled)
                    Button { onSendAction(.init(targetSlot: .agent, action: "rediscover_ambient")) } label: { Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90") }.buttonStyle(.borderless).disabled(!cockpit.enabled || !cockpit.autoDiscover).help("重新发现局域网 OPL Fleet Cockpit")
                }
                if cockpit.enabled && !cockpit.autoDiscover {
                    HStack(spacing: 6) {
                        TextField("座舱地址（如 192.168.1.20）", text: $ui.manualCockpitURLDraft).textFieldStyle(.roundedBorder).controlSize(.small).font(.caption.monospaced())
                            .onAppear { if ui.manualCockpitURLDraft.isEmpty { ui.manualCockpitURLDraft = cockpit.manualURL } }
                        Button("应用") { onSendAction(.init(targetSlot: .agent, action: "set_ambient_manual_url", arguments: ["url": ui.manualCockpitURLDraft])) }.buttonStyle(.bordered).controlSize(.small)
                    }
                } else if let ep = cockpit.endpointDisplay, !ep.isEmpty {
                    Text(ep).font(.caption2.monospaced()).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                }
                if cockpit.needsPairingApproval {
                    Button { onSendAction(.init(targetSlot: .agent, action: "open_ambient_pairing")) } label: { Label("打开座舱配对批准页", systemImage: "checkmark.shield") }.buttonStyle(.borderedProminent).controlSize(.small)
                }
                if !cockpit.petOptions.isEmpty {
                    HStack {
                        Label("桌面宠物", systemImage: "bird").font(.caption).foregroundStyle(.secondary); Spacer()
                        Picker("桌面宠物", selection: Binding(get: { cockpit.petValue }, set: { onSendAction(.init(targetSlot: .agent, action: "set_ambient_pet", arguments: ["pet": $0])) })) {
                            ForEach(cockpit.petOptions) { Text($0.label).tag($0.value) }
                        }.labelsHidden().pickerStyle(.menu).controlSize(.small)
                    }.disabled(!cockpit.enabled)
                }
                if !cockpit.machineId.isEmpty {
                    HStack(spacing: 8) {
                        Label("节点 ID", systemImage: "tag").font(.caption).foregroundStyle(.secondary); Spacer()
                        Text(cockpit.machineId).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        if cockpit.canResetMachineId { Button("同步") { onSendAction(.init(targetSlot: .agent, action: "reset_ambient_machine_id")) }.buttonStyle(.borderless).controlSize(.mini) }
                    }
                }
            }
        }
    }

    private func detailedRateText(_ v: Double) -> String { v >= 1_000 ? String(format: "%.1fk", v / 1_000.0) : (v >= 100 ? String(format: "%.0f", v) : String(format: "%.1f", v)) }
}

// MARK: - Tab 2: OPL Fleet Link

public struct FleetLinkWorkbenchTabView: View {
    @MainActor private final class ViewState: ObservableObject {
        @Published var isHarnessesExpanded = true
        @Published var isDevicesExpanded = false
        @Published var isAccountExpanded = false
        @Published var isWorkbenchExpanded = false
        @Published var showAccountSignInForm = false
        @Published var emailInput = ""
        @Published var passwordInput = ""
        @Published var totpInput = ""
        @Published var unusedURL = ""
        @Published var copiedPairing = false
        @Published var didInitDefaults = false
        @Published var optimisticRemoteEnabled: Bool?
        @Published var optimisticHarnessEnabled: [String: Bool] = [:]

        func setOptimisticRemoteEnabled(_ enabled: Bool) {
            optimisticRemoteEnabled = enabled
            Task { @MainActor [weak self] in try? await Task.sleep(nanoseconds: 5_000_000_000); if self?.optimisticRemoteEnabled == enabled { self?.optimisticRemoteEnabled = nil } }
        }
        func setOptimisticHarnesses(_ ids: [String], enabled: Bool) {
            ids.forEach { optimisticHarnessEnabled[$0] = enabled }
            Task { @MainActor [weak self] in try? await Task.sleep(nanoseconds: 5_000_000_000); guard let self else { return }; ids.filter { self.optimisticHarnessEnabled[$0] == enabled }.forEach { self.optimisticHarnessEnabled[$0] = nil } }
        }
    }

    public let link: FleetLinkSlotPayload?
    public let onSendAction: (FleetBridgeActionCommand) -> Void
    @StateObject private var ui = ViewState()
    @Environment(\.colorScheme) private var colorScheme
    private var accent: Color { swissAccentColor(colorScheme) }

    public init(link: FleetLinkSlotPayload?, onSendAction: @escaping (FleetBridgeActionCommand) -> Void) { self.link = link; self.onSendAction = onSendAction }

    public var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let link {
                remoteHeroSection(link)
                desktopControlSection(link)
                if let err = link.lastError, !err.isEmpty { OPLMenuBarErrorBanner(message: err, tint: .orange).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous)) }
                harnessesCollapsibleSection(link)
                devicesCollapsibleSection(link)
                accountCollapsibleSection(link)
                oplWorkbenchCollapsibleSection(link)
            } else {
                HStack(spacing: 10) {
                    OPLMenuBarSymbolIcon(systemImage: "iphone.radiowaves.left.and.right", tint: accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("OPL Link 尚未运行").font(.subheadline.weight(.semibold))
                        Text("启动本机远控宿主后，手机、平板或网页版 OPL Link 即可端到端加密连接。").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("启动 OPL Link") { onSendAction(.init(targetSlot: .link, action: "launch_link_app")) }.buttonStyle(.borderedProminent).tint(accent).controlSize(.small)
                }.padding(13).oplMenuBarCard(tint: accent, isHero: true, cornerRadius: 14)
            }
        }
        .padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 10)
        .onAppear {
            if !ui.didInitDefaults, let link { ui.didInitDefaults = true; ui.isDevicesExpanded = link.connectedDevices > 0; ui.isAccountExpanded = !link.accountSignedIn; ui.isWorkbenchExpanded = link.oplAppRunningCount > 0 }
        }
        .onChange(of: link?.remoteEnabled) { _, value in if value == ui.optimisticRemoteEnabled { ui.optimisticRemoteEnabled = nil } }
        .onChange(of: link?.harnesses) { _, harnesses in harnesses?.filter { ui.optimisticHarnessEnabled[$0.id] == $0.isEnabled }.forEach { ui.optimisticHarnessEnabled[$0.id] = nil } }
    }

    private func remoteHeroSection(_ link: FleetLinkSlotPayload) -> some View {
        let isDark = colorScheme == .dark, connected = link.remoteEnabled && link.connectedDevices > 0, ready = link.remoteEnabled && link.relayStatus == "ready"
        let relayText = !link.remoteEnabled ? "跨设备远程访问已暂停" : (link.relayStatus == "ready" ? (connected ? "已建立端到端加密连接 · 实时可控" : "云端安全中转待命 · 局域网与异地加密直连优先") : (link.relayStatus == "connecting" || link.relayStatus == "reconnecting" ? "正在连接远控中继…" : (link.relayStatus == "account_required" ? "请绑定 OPL Cloud 账号或生成二维码连接客户端" : "远控状态：\(link.relayStatus)")))
        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(LinearGradient(colors: link.remoteEnabled ? [accent.opacity(isDark ? 0.30 : 0.16), accent.opacity(isDark ? 0.16 : 0.08)] : [Color.secondary.opacity(0.16), Color.secondary.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 36, height: 36).overlay { Image(systemName: "iphone.radiowaves.left.and.right").font(.system(size: 15, weight: .semibold)).foregroundStyle(link.remoteEnabled ? accent : .secondary) }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(link.computerName ?? "当前设备").font(.system(size: 14, weight: .bold)).lineLimit(1)
                        BridgeBadgePill(text: connected ? "已连 \(link.connectedDevices) 台设备" : (ready ? "远控就绪" : "未就绪"), tint: (connected || ready) ? accent : .secondary, isDark: isDark, fontSize: 10, horizontalPadding: 6.5, verticalPadding: 1.5, neutralWhenSecondary: true)
                    }
                    Text(relayText).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Toggle("开启跨设备远控访问", isOn: Binding(get: { ui.optimisticRemoteEnabled ?? link.remoteEnabled }, set: { en in
                    ui.setOptimisticRemoteEnabled(en); onSendAction(.init(targetSlot: .link, action: "set_remote_enabled", arguments: ["enabled": en ? "true" : "false"]))
                })).labelsHidden().toggleStyle(.switch).tint(accent).disabled(link.isMutating)
            }
            HStack(spacing: 6) {
                BridgeBadgePill(text: "端到端加密通道", tint: ready ? accent : .secondary, isDark: isDark, icon: "lock.shield.fill", horizontalPadding: 7.5, verticalPadding: 3, neutralWhenSecondary: true)
                Button { withAnimation(.snappy(duration: 0.16)) { ui.isAccountExpanded.toggle() } } label: {
                    BridgeBadgePill(text: link.accountSignedIn ? "同账号免扫码已绑定" : "绑定账号免扫码", tint: link.accountSignedIn ? accent : .orange, isDark: isDark, icon: link.accountSignedIn ? "checkmark.seal.fill" : "exclamationmark.triangle.fill", horizontalPadding: 7.5, verticalPadding: 3)
                }.buttonStyle(.plain)
                Spacer(minLength: 0)
            }
            if let pairing = link.activePairing { inlineQRCodeCard(pairing) }
            else {
                HStack(spacing: 8) {
                    let canPair = link.remoteEnabled && link.relayStatus == "ready" && !link.isMutating
                    Button { ui.copiedPairing = false; onSendAction(.init(targetSlot: .link, action: "create_pairing")) } label: {
                        Label("生成扫码配对二维码", systemImage: "qrcode").font(.caption.weight(.semibold)).foregroundStyle(canPair ? .white : .secondary).frame(maxWidth: .infinity).padding(.vertical, 6.5)
                            .background(LinearGradient(colors: canPair ? [accent, accent.opacity(0.86)] : [Color.secondary.opacity(0.20), Color.secondary.opacity(0.14)], startPoint: .leading, endPoint: .trailing), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                    }.buttonStyle(.plain).disabled(!canPair)
                    if link.remoteEnabled && link.relayStatus != "ready" { Button("重连中继") { onSendAction(.init(targetSlot: .link, action: "reconnect_remote")) }.buttonStyle(.bordered).controlSize(.small) }
                }
            }
        }.padding(13).oplMenuBarCard(tint: (connected || ready) ? accent : .secondary, isHero: true, cornerRadius: 14)
    }

    private func desktopControlSection(_ link: FleetLinkSlotPayload) -> some View {
        let isDark = colorScheme == .dark, d = link.desktop
        let installState = d?.crossdeskInstallState ?? (d?.crossdeskInstalled == true ? "installed" : "not_installed")
        let isInstalling = installState == "downloading" || installState == "verifying", isFailed = installState == "failed"
        let needSR = d?.crossdeskInstalled == true && d?.crossdeskRunning == true && d?.screenRecordingGranted == false
        let needAX = d?.crossdeskInstalled == true && d?.crossdeskRunning == true && d?.accessibilityGranted == false
        let tint: Color = (needSR || needAX || isFailed) ? .orange : ((d?.crossdeskInstalled == true && d?.crossdeskConnected == true && !needSR && !needAX) || isInstalling ? accent : .secondary)
        let summary = d.map { desktop -> String in
            if isInstalling { return installState == "verifying" ? "校验组件中" : (desktop.crossdeskInstallProgress.map { "下载中 \($0)%" } ?? "下载组件中") }
            if isFailed { return "下载失败" }
            if !desktop.crossdeskInstalled && !desktop.rustdeskAvailable { return "按需开启" }
            if needSR { return "需授予屏幕录制" }
            if needAX { return "需授予辅助功能" }
            if desktop.crossdeskConnected { return desktop.crossdeskDeviceId.map { "CrossDesk \($0)" } ?? "CrossDesk 已在线" }
            if desktop.crossdeskInstalled { return desktop.crossdeskLegacyPreserved ? "独立版已保留" : (desktop.crossdeskRunning ? "CrossDesk 连接中" : "已就绪 · 待开启") }
            return desktop.rustdeskDeviceId.map { "RustDesk \($0)" } ?? "按需开启"
        } ?? "加载中"

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                iconBadgeBox("macwindow.on.rectangle", tint: tint, isDark: isDark, iconSize: 13)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("远程桌面").font(.caption.weight(.semibold))
                        if let cdId = d?.crossdeskDeviceId, !cdId.isEmpty { BridgeBadgePill(text: cdId, tint: tint, isDark: isDark, fontSize: 10, horizontalPadding: 5.5, verticalPadding: 1, monospaced: true) }
                    }
                    if let d {
                        let hostText = d.crossdeskServerHost ?? "desk.medopl.com"
                        let sub = isInstalling ? (installState == "verifying" ? "正在校验 CrossDesk 组件 SHA-256 与执行签名…" : "正在从官方镜像按需下载 CrossDesk 组件…")
                            : (isFailed ? (d.crossdeskInstallError ?? "远程桌面组件下载失败，请点击重试")
                            : (d.crossdeskConnected ? "CrossDesk 在线 · \(hostText)"
                            : (d.crossdeskLegacyPreserved ? "检测到独立 CrossDesk · 保持不覆盖"
                            : (d.crossdeskInstalled ? (d.crossdeskRunning ? "CrossDesk 正在连接 \(hostText)…" : "CrossDesk 组件已缓存 · 点击即可启动") : "首次开启时从 dl.medopl.com 按需校验下载"))))
                        Text(sub).font(.caption2).foregroundStyle(isInstalling ? accent : (isFailed ? .orange : .secondary)).lineLimit(1)
                    } else { Text("正在读取远程桌面组件状态…").font(.caption2).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 4)
                if let d {
                    if isInstalling { Button("取消") { onSendAction(.init(targetSlot: .link, action: "disable_crossdesk")) }.buttonStyle(.bordered).controlSize(.mini).disabled(link.isMutating) }
                    else if !d.crossdeskLegacyPreserved && (!d.crossdeskInstalled || !d.crossdeskRunning) {
                        Button(isFailed ? "重试下载" : (d.crossdeskInstalled ? "启动远程桌面" : "开启远程桌面")) { onSendAction(.init(targetSlot: .link, action: "enable_crossdesk")) }.buttonStyle(.borderedProminent).tint(isFailed ? .orange : accent).controlSize(.mini).disabled(link.isMutating)
                    } else {
                        BridgeBadgePill(text: summary, tint: tint, isDark: isDark, fontSize: 10, horizontalPadding: 6.5, verticalPadding: 2)
                        if !d.crossdeskLegacyPreserved && d.crossdeskRunning { Button("关闭") { onSendAction(.init(targetSlot: .link, action: "disable_crossdesk")) }.buttonStyle(.bordered).controlSize(.mini).disabled(link.isMutating) }
                    }
                } else { BridgeBadgePill(text: summary, tint: tint, isDark: isDark, fontSize: 10, horizontalPadding: 6.5, verticalPadding: 2) }
            }
            if isInstalling, let pct = d?.crossdeskInstallProgress { ProgressView(value: Double(min(100, max(0, pct))), total: 100).progressViewStyle(.linear).tint(accent) }
            if needSR || needAX {
                HStack(spacing: 6) {
                    Text("远程桌面依赖 OPL Fleet Bridge 的\(needSR ? "「屏幕录制」" : "")\(needSR && needAX ? "与" : "")\(needAX ? "「辅助功能」" : "")权限。").font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if needSR { Button("授权录屏") { onSendAction(.init(targetSlot: .host, action: "prompt_screen_recording")) }.buttonStyle(.bordered).controlSize(.mini) }
                    if needAX { Button("授权辅助") { onSendAction(.init(targetSlot: .host, action: "prompt_accessibility")) }.buttonStyle(.bordered).controlSize(.mini) }
                }.padding(.horizontal, 8).padding(.vertical, 6).background(Color.orange.opacity(isDark ? 0.12 : 0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            if let d {
                HStack(spacing: 6) {
                    Image(systemName: "desktopcomputer").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    Text(d.rustdeskConfigured ? "RustDesk \(d.rustdeskDeviceId ?? "") · 已接入" : (d.rustdeskAvailable ? "RustDesk 已安装 · 待接入" : "可选 RustDesk 未安装")).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button(d.rustdeskConfigured ? "同步" : "一键接入") { onSendAction(.init(targetSlot: .link, action: "configure_rustdesk")) }.buttonStyle(.bordered).controlSize(.mini).disabled(link.isMutating)
                }
            }
        }.padding(11).oplMenuBarCard(tint: (needSR || needAX) ? .orange : nil, cornerRadius: 13)
    }

    private func inlineQRCodeCard(_ pairing: LinkPairingSnapshot) -> some View {
        let isDark = colorScheme == .dark
        return TimelineView(.periodic(from: .now, by: 1.0)) { ctx in
            let rem = pairing.secondsRemaining(now: ctx.date)
            subRowShell(isDark: isDark, hPad: 10, vPad: 10, corner: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("用手机、平板或网页版 OPL Link 扫码直连", systemImage: "qrcode.viewfinder").font(.caption.weight(.semibold))
                        Spacer()
                        BridgeBadgePill(text: rem > 0 ? "有效 \(rem)s" : "已过期", tint: rem > 15 ? accent : .orange, isDark: isDark, horizontalPadding: 7, verticalPadding: 2)
                    }
                    HStack(alignment: .center, spacing: 12) {
                        if let qr = Self.makeQRCodeImage(for: pairing.pairingURL) {
                            Image(nsImage: qr).interpolation(.none).resizable().scaledToFit().frame(width: 96, height: 96).padding(6).background(.white, in: RoundedRectangle(cornerRadius: 9, style: .continuous)).shadow(color: .black.opacity(0.08), radius: 3, x: 0, y: 1)
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            if let fp = pairing.hostFingerprint, !fp.isEmpty {
                                Text("核对本机公钥指纹").font(.caption2).foregroundStyle(.secondary)
                                Text(fp).font(.system(.caption, design: .monospaced).weight(.bold)).padding(.horizontal, 6).padding(.vertical, 2).background(isDark ? Color.white.opacity(0.08) : .white, in: RoundedRectangle(cornerRadius: 5)).textSelection(.enabled)
                            }
                            Text("单次有效，扫码后直接建立加密连接。").font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 6) {
                                Button(ui.copiedPairing ? "✓ 已复制" : "复制链接") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(pairing.pairingURL, forType: .string); ui.copiedPairing = true }.buttonStyle(.borderedProminent).tint(accent).controlSize(.mini)
                                Button("刷新") { ui.copiedPairing = false; onSendAction(.init(targetSlot: .link, action: "create_pairing")) }.buttonStyle(.bordered).controlSize(.mini)
                                Button("收起") { onSendAction(.init(targetSlot: .link, action: "clear_pairing")) }.buttonStyle(.borderless).controlSize(.mini)
                            }
                        }
                    }
                }
            }.overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(accent.opacity(isDark ? 0.24 : 0.16), lineWidth: 0.7) }
        }
    }

    private func harnessesCollapsibleSection(_ link: FleetLinkSlotPayload) -> some View {
        let isDark = colorScheme == .dark
        return OPLMenuBarCollapsibleSection(title: "可用工具", systemImage: "cpu.fill", summary: "\(link.onlineHarnesses) 个可远控", iconTint: accent, cardStyle: true, attentionOnlyDot: true, isExpanded: $ui.isHarnessesExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                if !link.harnesses.isEmpty {
                    VStack(spacing: 5) {
                        ForEach(LinkHarnessItem.displayOrder(link.harnesses)) { item in
                            let enabled = ui.optimisticHarnessEnabled[item.id] ?? item.isEnabled, activeReady = enabled && item.online
                            let lower = item.name.lowercased()
                            let (sym, tint): (String, Color) = lower.contains("codex") ? ("terminal.fill", .blue) : ((lower.contains("antigravity") || lower.contains("agy")) ? ("wand.and.stars", .indigo) : (lower.contains("claude") ? ("sparkle", .orange) : ((lower.contains("deepseek") || lower.contains("协作")) ? ("bolt.horizontal.fill", .teal) : ("cpu", .indigo))))
                            subRowShell(isDark: isDark, vPad: 5.5) {
                                HStack(spacing: 8) {
                                    iconBadgeBox(sym, tint: enabled ? tint : .secondary, isDark: isDark, size: 21, iconSize: 10, corner: 5.5)
                                    Text(item.name).font(.caption.weight(.semibold)).lineLimit(1).layoutPriority(1)
                                    Spacer(minLength: 4)
                                    BridgeBadgePill(text: item.isReadOnly ? "\(item.statusLabel) · 只读" : item.statusLabel, tint: activeReady ? accent : .secondary, isDark: isDark, fontSize: 10, horizontalPadding: 6.5, verticalPadding: 2, neutralWhenSecondary: true)
                                    Toggle(item.name, isOn: Binding(get: { ui.optimisticHarnessEnabled[item.id] ?? item.isEnabled }, set: { en in
                                        ui.setOptimisticHarnesses(item.harnessIds, enabled: en)
                                        onSendAction(.init(targetSlot: .link, action: "set_harnesses_enabled", arguments: ["ids": item.harnessIds.joined(separator: ","), "enabled": en ? "true" : "false"]))
                                    })).labelsHidden().toggleStyle(.switch).tint(accent).controlSize(.mini).disabled(link.isMutating)
                                }
                            }.opacity(enabled ? 1 : 0.56)
                        }
                    }
                } else { Text("已启用 \(link.onlineHarnesses) 个可用工具。").font(.caption2).foregroundStyle(.secondary) }
                VStack(alignment: .leading, spacing: 5) {
                    Text("远程执行审批策略").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Picker("远程执行审批策略", selection: Binding(get: { link.approvalMode == "manual" ? "manual" : "auto" }, set: {
                        onSendAction(.init(targetSlot: .link, action: "set_approval_mode", arguments: ["mode": $0]))
                    })) { Text("自动执行").tag("auto"); Text("OPL Link 确认").tag("manual") }.pickerStyle(.segmented).labelsHidden().disabled(link.isMutating)
                }.padding(.top, 2)
            }
        }
    }

    private func devicesCollapsibleSection(_ link: FleetLinkSlotPayload) -> some View {
        OPLMenuBarCollapsibleSection(title: "已授权远程设备", systemImage: "iphone", summary: link.pairedDevices > 0 ? "在线 \(link.connectedDevices)/\(link.pairedDevices) 台" : "暂无设备", iconTint: accent, cardStyle: true, attentionOnlyDot: true, isExpanded: $ui.isDevicesExpanded) {
            if link.devices.isEmpty { Text("当前暂无已授权设备 · 同账号登录自动发现，免登录可点击上方生成二维码扫码。").font(.caption2).foregroundStyle(.secondary) }
            else {
                VStack(spacing: 6) {
                    ForEach(LinkPairedDeviceItem.displayOrder(link.devices)) { dev in
                        subRowShell(isDark: colorScheme == .dark) {
                            HStack(spacing: 8) {
                                iconBadgeBox("iphone", tint: dev.isConnected ? accent : .secondary, isDark: colorScheme == .dark, iconSize: 11, fillOpacity: 0.14)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(dev.deviceName).font(.caption.weight(.semibold)).lineLimit(1)
                                    HStack(spacing: 4) {
                                        Text(dev.isConnected ? "当前在线" : "离线").foregroundStyle(dev.isConnected ? accent : .secondary)
                                        if let seen = dev.lastSeenLabel, !seen.isEmpty { Text("· \(seen)") }
                                    }.font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("移除") { onSendAction(.init(targetSlot: .link, action: "revoke_device", arguments: ["device_id": dev.deviceId])) }.buttonStyle(.borderless).controlSize(.mini).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private func accountCollapsibleSection(_ link: FleetLinkSlotPayload) -> some View {
        OPLMenuBarCollapsibleSection(title: "OPL Cloud 账号（单点互通）", systemImage: "person.badge.key.fill", summary: link.accountSignedIn ? (link.accountEmail ?? "已绑定") : "未登录", statusColor: link.accountSignedIn ? accent : .orange, iconTint: accent, cardStyle: true, attentionOnlyDot: true, isExpanded: $ui.isAccountExpanded) {
            if link.accountSignedIn && !ui.showAccountSignInForm {
                HStack(spacing: 8) {
                    Text("已与模型网关共享同一 OPL Cloud 登录态；同账号手机、平板或网页版 OPL Link 免扫码自动发现此设备。").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Menu {
                        Button("在浏览器打开 OPL Cloud 账号中心") { onSendAction(.init(targetSlot: .link, action: "open_gateway_portal")) }
                        Button("更换账号（退出当前远控授权）", role: .destructive) { onSendAction(.init(targetSlot: .link, action: "sign_out_account")) }
                    } label: { Label("账号", systemImage: "ellipsis.circle").font(.caption) }.menuStyle(.borderlessButton).fixedSize()
                }
            } else {
                OPLCloudAuthForm(
                    description: "与模型网关共用同一 OPL Cloud 账号，一次登录或复用本机账号即可同时激活 API Key 路由与设备免扫码发现。",
                    pending2FA: link.pending2FA, isBusy: link.isMutating, errorText: nil, canReuseLocalOpl: link.oplCliAvailable, allowCustomBaseURL: false,
                    secondaryButtonTitle: "账号中心",
                    onReuse: { onSendAction(.init(targetSlot: .link, action: "reuse_opl_account")) },
                    onSecondary: { onSendAction(.init(targetSlot: .link, action: "open_gateway_portal")) },
                    onSubmitCredentials: { e, p, _ in onSendAction(.init(targetSlot: .link, action: "sign_in_account", arguments: ["email": e, "password": p])) },
                    onSubmit2FA: { onSendAction(.init(targetSlot: .link, action: "verify_2fa", arguments: ["code": $0])) },
                    onCancel2FA: { onSendAction(.init(targetSlot: .link, action: "cancel_sign_in")) },
                    showForm: $ui.showAccountSignInForm, email: $ui.emailInput, password: $ui.passwordInput, totp: $ui.totpInput, customBaseURL: $ui.unusedURL
                )
            }
        }
    }

    private func oplWorkbenchCollapsibleSection(_ link: FleetLinkSlotPayload) -> some View {
        let summary = link.oplAppConnected ? (link.oplAppRunningCount > 0 ? "运行中 (\(link.oplAppRunningCount))" : "在线") : "未启动"
        return OPLMenuBarCollapsibleSection(title: "One Person Lab 工作台", systemImage: "macwindow.badge.plus", summary: summary, iconTint: .purple, cardStyle: true, attentionOnlyDot: true, isExpanded: $ui.isWorkbenchExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Button(link.oplAppConnected ? (link.oplAppWindowVisible ? "隐藏窗口" : "显示窗口") : "启动 OPL App") {
                        onSendAction(.init(targetSlot: .link, action: link.oplAppConnected ? "toggle_opl_app_window" : "open_opl_app"))
                    }.buttonStyle(.bordered).controlSize(.small)
                    Button("新建任务") { onSendAction(.init(targetSlot: .link, action: "new_opl_task")) }.buttonStyle(.borderedProminent).tint(.purple).controlSize(.small)
                    if link.oplAppConnected { Button("运行状态") { onSendAction(.init(targetSlot: .link, action: "open_opl_runtime")) }.buttonStyle(.bordered).controlSize(.small) }
                }
                if !link.recentThreads.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("最近对话").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(link.recentThreads.prefix(5)) { thread in
                            Button { onSendAction(.init(targetSlot: .link, action: "open_opl_thread", arguments: ["thread_id": thread.id])) } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: thread.isRunning ? "circle.dotted" : "bubble.left").font(.caption2).foregroundStyle(thread.isRunning ? .purple : .secondary)
                                    Text(thread.title).font(.caption).lineLimit(1); Spacer()
                                    Image(systemName: "arrow.up.forward").font(.caption2).foregroundStyle(.secondary)
                                }.padding(.vertical, 2).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private static func makeQRCodeImage(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator(); filter.message = Data(text.utf8); filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let rep = NSCIImageRep(ciImage: outputImage.transformed(by: CGAffineTransform(scaleX: 6, y: 6)))
        let img = NSImage(size: rep.size); img.addRepresentation(rep); return img
    }
}

// MARK: - Tab 3: Multi-Machine Fleet

public struct FleetDispatchTabView: View {
    @MainActor private final class ViewState: ObservableObject {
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

    public init(host: FleetHostSlotPayload?, scrollProxy: ScrollViewProxy? = nil, onSendAction: @escaping (FleetBridgeActionCommand) -> Void) {
        self.host = host; self.scrollProxy = scrollProxy; self.onSendAction = onSendAction
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            FleetPopoverGPUStripView { onSendAction(.init(targetSlot: .host, action: "open_fleet_console", arguments: $0.map { ["tab": $0.rawValue] } ?? [:])) }
                .onAppear { FleetGPUConsoleStore.shared.syncHostPayload(host) }
                .onChange(of: host) { _, nextHost in FleetGPUConsoleStore.shared.syncHostPayload(nextHost) }
            if let host {
                clusterOverviewHero(host)
                if host.geminiInstalled { geminiReadinessStrip(host) }
                onlineNodesCollapsible(host)
                if !host.sortedInactiveNodes.isEmpty { inactiveNodesCollapsible(host.sortedInactiveNodes) }
                dispatchesCollapsible(host).id("fleet-dispatches-anchor")
            } else {
                HStack(spacing: 10) {
                    OPLMenuBarSymbolIcon(systemImage: "server.rack", tint: .teal)
                    Text("正在连接 OPL Fleet Host 宿主守护服务…").font(.caption).foregroundStyle(.secondary); Spacer()
                }.padding(13).oplMenuBarCard(tint: .teal, isHero: true, cornerRadius: 14)
            }
        }.padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 10)
    }

    private func geminiReadinessStrip(_ host: FleetHostSlotPayload) -> some View {
        let isDark = colorScheme == .dark, live = host.geminiZeroPopupChannelLive, full = live && host.fdaGranted, tint: Color = live ? .teal : .orange
        let badge = !host.daemonAlive ? "守护离线" : (full ? "渠道通畅" : (live ? "基础通畅" : "待配置"))
        let status: String = full ? (host.autoApprovedCount > 0 ? "文件队列 IPC · 免审 MCP · 沙盒直投畅通（AX 已放行 \(host.autoApprovedCount) 次）" : "文件队列 IPC 在线 · 3 路免审 MCP · 沙盒实体直投已连通")
            : (live && !host.fdaGranted ? "沙盒直投已连通 · 建议授予完全磁盘访问以同步连接器" : {
                var m: [String] = []
                if !host.daemonAlive { m.append("守护进程") }; if !host.fdaGranted { m.append("磁盘访问") }; if !host.geminiMcpConfigured { m.append("MCP") }
                if !host.geminiSkillInstalled { m.append("技能") }; if !host.geminiSandboxExecReady { m.append("沙盒直投") }
                return "待补齐：" + (m.isEmpty ? "配置同步" : m.joined(separator: " / "))
            }())
        return HStack(spacing: 8) {
            iconBadgeBox(live ? "sparkles" : "exclamationmark.triangle.fill", tint: tint, isDark: isDark, iconSize: 11.5)
            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 5) {
                    Text("Gemini 免弹窗渠道").font(.caption.weight(.semibold))
                    HStack(spacing: 3) { Circle().fill(tint).frame(width: 5, height: 5); Text(badge).font(.system(size: 9.5, weight: .semibold)) }
                        .foregroundStyle(tint).padding(.horizontal, 5.5).padding(.vertical, 1).background(tint.opacity(isDark ? 0.18 : 0.11), in: Capsule())
                }
                Text(status).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if !host.geminiFullyReady {
                Button("一键配置") { onSendAction(.init(targetSlot: .host, action: "provision_mcp")) }.buttonStyle(.borderedProminent).tint(tint).controlSize(.mini)
            } else {
                Button { copyGeminiPrompt(onSendAction: onSendAction) { ui.copiedGeminiPrompt = $0 } } label: {
                    Label(ui.copiedGeminiPrompt ? "已复制" : "复制提示词", systemImage: ui.copiedGeminiPrompt ? "checkmark" : "doc.on.doc").font(.system(size: 10, weight: .semibold))
                }.buttonStyle(.bordered).tint(.teal).controlSize(.mini).help("一键复制建议提示词，粘贴到 Gemini App 提醒其走免弹窗通道自动推进")
                Menu {
                    Button("复制免弹窗自动推进提示词") { copyGeminiPrompt(onSendAction: onSendAction) { ui.copiedGeminiPrompt = $0 } }
                    Divider()
                    Button("重启 Gemini App 使最新配置生效") { onSendAction(.init(targetSlot: .host, action: "restart_gemini_app")) }
                    Button("重新同步 MCP 与免弹窗技能") { onSendAction(.init(targetSlot: .host, action: "provision_mcp")) }
                } label: { Image(systemName: "ellipsis.circle").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary) }.menuStyle(.borderlessButton).fixedSize()
            }
        }.padding(.horizontal, 10).padding(.vertical, 8).oplMenuBarCard(tint: live ? nil : .orange, cornerRadius: 12)
    }

    private func clusterOverviewHero(_ host: FleetHostSlotPayload) -> some View {
        let on = host.onlineNodeCount, total = host.nodes.count, active = host.totalActiveTasks, queued = host.effectiveQueuedJobsCount
        let wake = host.sortedInactiveNodes.filter { $0.liveState == .sleepingWakeable || $0.wakeCapable }.count, isDark = colorScheme == .dark
        return HStack(spacing: 8) {
            kpiTile("checkmark.circle.fill", "在线机器", "\(on)", "/ \(total) 台", on > 0 ? .teal : .orange, false)
            Button { if !host.sortedInactiveNodes.isEmpty { withAnimation(.snappy(duration: 0.16)) { ui.isInactiveNodesExpanded.toggle() } } } label: {
                kpiTile("bolt.horizontal.circle.fill", "休眠待命", "\(wake)", ui.isInactiveNodesExpanded ? "点击收起" : "可唤醒", wake > 0 ? .orange : .secondary, ui.isInactiveNodesExpanded && wake > 0)
            }.buttonStyle(.plain).help("点击展开或收起休眠与离线机器")
            Button { withAnimation(.snappy(duration: 0.16)) { ui.isDispatchesExpanded = true; scrollProxy?.scrollTo("fleet-dispatches-anchor", anchor: .top) } } label: {
                kpiTile(active > 0 ? "play.circle.fill" : (queued > 0 ? "hourglass.circle.fill" : "sparkles"), active == 0 && queued > 0 ? "等待队列" : "活跃任务", active == 0 && queued > 0 ? "\(queued)" : "\(active)", host.activeBreakdownLabel, active > 0 ? (isDark ? .cyan : .blue) : (queued > 0 ? .orange : .secondary), active > 0 || queued > 0)
            }.buttonStyle(.plain).help("包含远端算力任务（Remote Compute）、等待队列（pending_queue）与本机后台编码代理（Agent Runner）")
        }
    }

    private func kpiTile(_ icon: String, _ title: String, _ value: String, _ unit: String, _ tint: Color, _ highlighted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) { Image(systemName: icon).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(tint); Text(title).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary).lineLimit(1) }
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value).font(.system(size: 20, weight: .bold, design: .rounded).monospacedDigit()).foregroundStyle(tint == .secondary ? .secondary : .primary)
                Text(unit).font(.system(size: 9.5, weight: .medium)).foregroundStyle(highlighted ? tint : .secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 9)
        .oplMenuBarCard(tint: tint == .secondary ? nil : tint, isHero: highlighted || tint == .teal, cornerRadius: 12)
        .background(highlighted ? tint.opacity(colorScheme == .dark ? 0.08 : 0.045) : .clear, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func onlineNodesCollapsible(_ host: FleetHostSlotPayload) -> some View {
        let nodes = host.sortedOnlineNodes
        return OPLMenuBarCollapsibleSection(title: "在线算力机器", systemImage: "server.rack", summary: "\(nodes.count) 台就绪", statusColor: nodes.isEmpty ? .orange : swissAccentColor(colorScheme), iconTint: .teal, cardStyle: true, attentionOnlyDot: true, isExpanded: $ui.isOnlineNodesExpanded) {
            if nodes.isEmpty { Text("当前暂无在线机器，可在下方展开唤醒休眠节点。").font(.caption).foregroundStyle(.secondary) }
            else { VStack(spacing: 6) { ForEach(nodes) { nodeRow($0) } } }
        }
    }

    private func inactiveNodesCollapsible(_ nodes: [FleetBridgeNodeItem]) -> some View {
        let wake = nodes.filter { $0.liveState == .sleepingWakeable || $0.wakeCapable }.count, off = max(0, nodes.count - wake)
        let summary = (wake > 0 && off > 0) ? "\(wake) 可唤醒 · \(off) 离线" : (wake > 0 ? "\(wake) 台可唤醒" : "\(off) 台离线")
        return OPLMenuBarCollapsibleSection(title: "休眠与离线机器", systemImage: "moon.zzz.fill", summary: summary, iconTint: .orange, cardStyle: true, attentionOnlyDot: true, isExpanded: $ui.isInactiveNodesExpanded) {
            VStack(spacing: 6) { ForEach(nodes) { nodeRow($0) } }
        }
    }

    private func nodeRow(_ node: FleetBridgeNodeItem) -> some View {
        let isDark = colorScheme == .dark
        let tint: Color = node.isLocal ? (isDark ? .cyan : .blue) : (node.liveState == .leased ? .indigo : (node.liveState == .readyLan || node.liveState == .readyTailscale ? .teal : (node.liveState == .offline ? .secondary : .orange)))
        let isPureOffline = !node.liveState.isOnline && node.liveState != .sleepingWakeable && !node.wakeCapable
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return VStack(alignment: .leading, spacing: 7) {
            nodeRowContent(node, tint: tint)
            if ui.hoveredNodeId == node.nodeId {
                Text(ui.hoveredActionHint[node.nodeId] ?? node.hoverDetailSummary).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).padding(.leading, 38).transition(.opacity)
            }
            if ui.editingNodeID == node.nodeId { nodeIdentityEditor(node) }
        }
        .padding(.horizontal, 8.5).padding(.vertical, 6.5)
        .background(node.isLocal ? (isDark ? tint.opacity(0.10) : Color(red: 0.935, green: 0.965, blue: 1.0)) : OPLMenuBarStyle.subRowFillColor(isDark: isDark), in: shape)
        .overlay { if node.isLocal { shape.strokeBorder(tint.opacity(isDark ? 0.28 : 0.22), lineWidth: 0.75) } }
        .opacity(isPureOffline ? 0.58 : 1.0).contentShape(shape)
        .onHover { h in ui.hoveredNodeId = h ? node.nodeId : (ui.hoveredNodeId == node.nodeId ? nil : ui.hoveredNodeId); if !h { ui.hoveredActionHint.removeValue(forKey: node.nodeId) } }
    }

    private func triggerPower(_ nodeId: String, state: String, action: String) {
        ui.pendingPowerTransition[nodeId] = state
        onSendAction(.init(targetSlot: .host, action: action, arguments: ["node_id": nodeId]))
        Task { @MainActor in try? await Task.sleep(for: .seconds(12)); if ui.pendingPowerTransition[nodeId] == state { ui.pendingPowerTransition.removeValue(forKey: nodeId) } }
    }

    private func nodeRowContent(_ node: FleetBridgeNodeItem, tint: Color) -> some View {
        let isDark = colorScheme == .dark, pending = ui.pendingPowerTransition[node.nodeId]
        let slot = host?.slotStatus(for: node.nodeId)
        let busy = (slot?.isBusy == true) || node.liveState == .leased || !(node.activeLeaseOwner ?? "").isEmpty
        return HStack(spacing: 8.5) {
            iconBadgeBox(node.deviceSymbolName, tint: tint, isDark: isDark, size: 30, iconSize: 13.5, corner: 8, fillOpacity: node.isLocal ? (isDark ? 0.24 : 0.14) : (isDark ? 0.16 : 0.11)).help("\(node.displayName)（\(node.nodeId)）")
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 4.5) {
                    Text(node.displayName).font(.caption.weight(node.isLocal ? .bold : .semibold)).lineLimit(1).minimumScaleFactor(0.92).layoutPriority(1)
                    if node.isLocal { BridgeBadgePill(text: "本机", tint: tint, isDark: isDark, fontSize: 9, horizontalPadding: 4.5, verticalPadding: 1).fixedSize() }
                    if node.isController { miniIcon("crown.fill", .indigo, Color.indigo.opacity(isDark ? 0.20 : 0.11), "舰队主控节点 (Controller)") }
                    if let s = node.siteSymbolName, let l = node.humanSiteLabel { miniIcon(s, .secondary, isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.045), "部署站点：\(l)") }
                }
                BridgePillFlowLayout(horizontalSpacing: 4, verticalSpacing: 4) {
                    if let slot, slot.shouldDisplayBadge, node.liveState.isOnline || slot.isBusy {
                        let st: Color = slot.isFull ? .orange : (slot.usedSlots > 0 ? .indigo : .teal)
                        let tip = "并发槽位：已用 \(slot.usedSlots) / 共 \(max(1, slot.maxSlots))\((node.activeLeaseOwner?.isEmpty == false) ? "（占用任务：\(node.activeLeaseOwner!)）" : "")\(slot.heldExclusiveTags.isEmpty ? "" : " · 已占互斥锁：\(slot.heldExclusiveTags.joined(separator: ", "))")\(slot.configuredExclusiveTags.isEmpty ? "" : " · 配置互斥标签：\(slot.configuredExclusiveTags.joined(separator: ", "))")"
                        pill17(slot.uiCompactBadgeLabel, st, st.opacity(isDark ? 0.18 : 0.10)).help(tip)
                    } else if let owner = node.activeLeaseOwner, !owner.isEmpty {
                        pill17("占用 · \(owner)", .indigo, Color.indigo.opacity(isDark ? 0.18 : 0.10)).help("占用任务：\(owner)")
                    } else if node.liveState == .drift { pill17("基线待同步", .orange, Color.orange.opacity(isDark ? 0.18 : 0.11)) }
                    nodePlatformStackPill(node.platformStack, isDark: isDark)
                    Text(node.compactComputeSpecText ?? "—").font(.system(size: 9.5, weight: .semibold, design: .rounded).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                        .padding(.horizontal, 5.5).frame(height: 17).background(isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.045), in: Capsule()).help(node.computeSpecTooltip).accessibilityLabel(node.computeSpecTooltip)
                    if let badge = node.aiComputeBadge { nodeAIComputePill(badge, isDark: isDark) }
                }.lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)

            if !node.isLocal {
                if node.liveState == .sleepingWakeable || (!node.liveState.isOnline && node.wakeCapable) {
                    let waking = pending == "waking"
                    Button { triggerPower(node.nodeId, state: "waking", action: "wake_node") } label: {
                        HStack(spacing: 3) { Image(systemName: "bolt.fill").font(.system(size: 8.5, weight: .bold)); Text(waking ? "唤醒中" : "唤醒").font(.system(size: 10.5, weight: .bold)) }
                            .foregroundStyle(.white).padding(.horizontal, 8.5).padding(.vertical, 3.5).background(Color.orange.opacity(waking ? 0.72 : 1), in: Capsule())
                    }.buttonStyle(.plain).disabled(waking).fixedSize().help("发送局域网 WoL 魔术包远程唤醒此主机")
                    .onHover { h in if h { ui.hoveredActionHint[node.nodeId] = "点击远程唤醒：通过局域网唤醒包启动这台主机" } else { ui.hoveredActionHint.removeValue(forKey: node.nodeId) } }
                } else if node.liveState.isOnline && !busy && node.sleepCapable {
                    if pending == "sleeping" { BridgeBadgePill(text: "休眠中…", tint: .orange, isDark: isDark, fontSize: 10, horizontalPadding: 6.5).fixedSize() }
                    else {
                        Button { triggerPower(node.nodeId, state: "sleeping", action: "sleep_node") } label: {
                            Image(systemName: "moon.zzz").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).frame(width: 22, height: 22).background(isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.045), in: Circle())
                        }.buttonStyle(.plain).fixedSize().help("远程休眠：让该主机进入低功耗待命（需要时可随时唤醒）")
                        .onHover { h in if h { ui.hoveredActionHint[node.nodeId] = "点击远程休眠：让该主机进入低功耗待命，随时可唤醒" } else { ui.hoveredActionHint.removeValue(forKey: node.nodeId) } }
                    }
                }
            }
            Menu {
                if !node.isLocal && node.liveState.isOnline && !busy && node.sleepCapable { Button { triggerPower(node.nodeId, state: "sleeping", action: "sleep_node") } label: { Label("令该主机进入休眠待命", systemImage: "moon.zzz") }; Divider() }
                else if !node.isLocal && (node.liveState == .sleepingWakeable || (!node.liveState.isOnline && node.wakeCapable)) { Button { triggerPower(node.nodeId, state: "waking", action: "wake_node") } label: { Label("远程唤醒该主机", systemImage: "bolt.fill") }; Divider() }
                Button("编辑名称与节点 ID…") { ui.displayName = node.displayName; ui.nodeID = node.nodeId; ui.editingNodeID = node.nodeId }
                Button("复制节点 ID（\(node.nodeId)）") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(node.nodeId, forType: .string) }
            } label: { Image(systemName: "ellipsis.circle").foregroundStyle(.secondary).padding(3) }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("\(node.displayName)操作")
        }
    }

    private func miniIcon(_ symbol: String, _ fg: Color, _ bg: Color, _ tip: String) -> some View {
        Image(systemName: symbol).font(.system(size: 8.5, weight: .semibold)).foregroundStyle(fg).frame(width: 16, height: 15).background(bg, in: Capsule()).help(tip).accessibilityLabel(tip)
    }

    private func pill17(_ text: String, _ fg: Color, _ bg: Color) -> some View {
        Text(text).font(.system(size: 9, weight: .semibold).monospacedDigit()).foregroundStyle(fg).lineLimit(1).truncationMode(.tail).padding(.horizontal, 5.5).frame(height: 17).background(bg, in: Capsule())
    }

    private func nodePlatformStackPill(_ stack: FleetNodePlatformStack?, isDark: Bool) -> some View {
        let bg = isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.045), isWin = stack == .windowsWSL || stack == .windows
        return HStack(spacing: 3) {
            if let stack {
                if isWin {
                    VStack(spacing: 1.3) {
                        HStack(spacing: 1.3) { RoundedRectangle(cornerRadius: 0.8).frame(width: 3.8, height: 3.8); RoundedRectangle(cornerRadius: 0.8).frame(width: 3.8, height: 3.8) }
                        HStack(spacing: 1.3) { RoundedRectangle(cornerRadius: 0.8).frame(width: 3.8, height: 3.8); RoundedRectangle(cornerRadius: 0.8).frame(width: 3.8, height: 3.8) }
                    }.foregroundStyle(isDark ? .cyan : .blue)
                } else { Image(systemName: stack.symbolName).font(.system(size: 9, weight: .semibold)) }
                Text(stack.label).font(.system(size: 9.5, weight: .semibold)).lineLimit(1)
            } else { Text("未知平台").font(.system(size: 9.5, weight: .medium)).lineLimit(1) }
        }.foregroundStyle(isWin ? (isDark ? .cyan : .blue) : .secondary).padding(.horizontal, 6).frame(height: 17).background(bg, in: Capsule())
    }

    private func nodeAIComputePill(_ badge: FleetNodeAIComputeBadge, isDark: Bool) -> some View {
        let isCuda = badge.ecosystem == .cuda, title = isCuda ? "CUDA" : "MLX"
        let tint: Color = isCuda ? (isDark ? .green : Color(red: 0.09, green: 0.56, blue: 0.29)) : (isDark ? Color(red: 0.76, green: 0.64, blue: 1.0) : .indigo)
        return HStack(spacing: 3) {
            Image(systemName: isCuda ? "bolt.fill" : "sparkles").font(.system(size: 8, weight: .bold))
            Text(title).font(.system(size: 9.5, weight: .bold)).lineLimit(1)
            HStack(alignment: .bottom, spacing: 1.5) { ForEach(0..<3) { i in Capsule().fill(tint.opacity(i < badge.bars ? 1 : 0.22)).frame(width: 2.5, height: [5.0, 7.5, 10.0][i]) } }.frame(height: 10, alignment: .bottom).padding(.leading, 1)
        }.foregroundStyle(tint).padding(.horizontal, 6).frame(height: 17).background(tint.opacity(isDark ? 0.16 : 0.09), in: Capsule()).accessibilityLabel("\(title) 算力等级 \(badge.bars)/3")
    }

    private func nodeIdentityEditor(_ node: FleetBridgeNodeItem) -> some View {
        let name = ui.displayName.trimmingCharacters(in: .whitespacesAndNewlines), validID = FleetBridgeNodeItem.isValidNodeId(ui.nodeID)
        return VStack(alignment: .leading, spacing: 5) {
            TextField("显示名称", text: $ui.displayName).accessibilityLabel("显示名称")
            TextField("节点 ID", text: $ui.nodeID).accessibilityLabel("节点 ID")
            if !validID { Text("节点 ID 须以小写字母或数字开头，最多 63 字符，可含 . _ -，不可用 IPv4 地址。").font(.caption2).foregroundStyle(.secondary) }
            HStack {
                Spacer(); Button("取消") { ui.editingNodeID = nil }
                Button("保存") {
                    onSendAction(.init(targetSlot: .host, action: "update_node_identity", arguments: ["node_id": node.nodeId, "new_node_id": ui.nodeID, "display_name": name]))
                    ui.editingNodeID = nil
                }.buttonStyle(.borderedProminent).disabled(name.isEmpty || !validID)
            }
        }.controlSize(.small)
    }

    private func dispatchesCollapsible(_ host: FleetHostSlotPayload) -> some View {
        let ordered = host.sortedDispatches, running = ordered.filter { $0.status.isRunning }
        let finished = ordered.filter { !$0.status.isRunning && !$0.isRoutineConnectivityProbe }, probes = ordered.filter(\.isRoutineConnectivityProbe)
        let queued = host.queuedJobs, qCount = host.effectiveQueuedJobsCount
        let summary = (!running.isEmpty && qCount > 0) ? "\(running.count) 运行 · \(qCount) 排队" : (!running.isEmpty ? "\(running.count) 个正在运行" : (qCount > 0 ? "\(qCount) 个排队等待" : (finished.isEmpty ? "无近期任务" : "近期 \(finished.count) 条")))
        return OPLMenuBarCollapsibleSection(title: "任务投递动态", systemImage: "paperplane.fill", summary: summary, statusColor: (!running.isEmpty || qCount > 0) ? .orange : nil, iconTint: .blue, cardStyle: true, attentionOnlyDot: true, isExpanded: $ui.isDispatchesExpanded, headerTrailing: {
            if host.daemonAlive {
                Button { onSendAction(.init(targetSlot: .host, action: "open_matrix_wall")) } label: {
                    Label("矩阵视窗", systemImage: "square.grid.2x2").font(.system(size: 10, weight: .semibold)).foregroundStyle(.teal).padding(.horizontal, 7).padding(.vertical, 4).background(Color.teal.opacity(colorScheme == .dark ? 0.16 : 0.10), in: Capsule())
                }.buttonStyle(.plain)
            }
        }) {
            VStack(alignment: .leading, spacing: 7) {
                if running.isEmpty && finished.isEmpty && probes.isEmpty && qCount == 0 { Text("近期暂无算力投递或本地代理任务记录。").font(.caption).foregroundStyle(.secondary) }
                else {
                    if qCount > 0 { pendingQueueSection(host, items: queued, totalCount: qCount) }
                    if !running.isEmpty { VStack(alignment: .leading, spacing: 5) { ForEach(running) { dispatchAnchorCard($0, nodes: host.nodes) } } }
                    if !finished.isEmpty {
                        if !running.isEmpty || qCount > 0 { Text("最近完成记录").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary).padding(.top, 2) }
                        VStack(spacing: 6) { ForEach(finished.prefix(6)) { dispatchAnchorCard($0, nodes: host.nodes) } }
                    } else if running.isEmpty && qCount == 0 {
                        HStack(spacing: 6) { Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(.teal); Text("当前无运行中任务（已完成 \(probes.count) 次后台巡检与连通自检）").font(.caption).foregroundStyle(.secondary) }
                    }
                    if !probes.isEmpty {
                        Button { withAnimation(.snappy(duration: 0.15)) { ui.showProbeDispatches.toggle() } } label: {
                            HStack(spacing: 4) { Image(systemName: ui.showProbeDispatches ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold)); Text("已折叠 \(probes.count) 条底层巡检与连通自检").font(.caption2) }.foregroundStyle(.tertiary)
                        }.buttonStyle(.plain)
                        if ui.showProbeDispatches { VStack(spacing: 6) { ForEach(probes.prefix(4)) { dispatchAnchorCard($0, nodes: host.nodes) } } }
                    }
                }
            }
        }
    }

    private func pendingQueueSection(_ host: FleetHostSlotPayload, items: [FleetQueuedJobItem], totalCount: Int) -> some View {
        let isDark = colorScheme == .dark, shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return VStack(alignment: .leading, spacing: 5.5) {
            HStack(spacing: 6) {
                Image(systemName: "hourglass").font(.system(size: 10, weight: .semibold)).foregroundStyle(.orange)
                Text("等待空闲槽位（\(totalCount)）").font(.system(size: 10.5, weight: .semibold))
                Spacer(minLength: 4)
                if host.daemonAlive {
                    Button { onSendAction(.init(targetSlot: .host, action: "drain_pending_queue")) } label: {
                        BridgeBadgePill(text: "立即补位", tint: .orange, isDark: isDark, icon: "bolt.fill", fontSize: 9.5, horizontalPadding: 6.5)
                    }.buttonStyle(.plain).help("立即扫描空闲并发槽位并触发一次队列补位投递")
                }
            }
            if items.isEmpty { Text("当前有 \(totalCount) 项后台任务在守护进程持久化队列中等待空闲槽位。").font(.system(size: 10.5)).foregroundStyle(.secondary) }
            else {
                ForEach(Array(items.prefix(6).enumerated()), id: \.element.id) { idx, item in
                    subRowShell(isDark: isDark, hPad: 7.5, vPad: 5.5, corner: 7) {
                        VStack(alignment: .leading, spacing: 3.5) {
                            HStack(spacing: 4.5) {
                                Text("#\(item.position ?? (idx + 1))").font(.system(size: 9.5, weight: .bold, design: .rounded).monospacedDigit()).foregroundStyle(.orange).fixedSize(horizontal: true, vertical: false)
                                Text(item.targetDisplayLabel(using: host.nodes)).font(.system(size: 10, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                                Text(item.exclusiveNode ? "独占整机" : "\(item.slots) 槽").font(.system(size: 9, weight: .semibold).monospacedDigit()).foregroundStyle(.secondary).padding(.horizontal, 4.5).padding(.vertical, 1).background(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05), in: Capsule()).fixedSize(horizontal: true, vertical: false)
                                if let tag = item.uiCompactExclusiveTagsLabel { Text(tag).font(.system(size: 9, weight: .semibold)).foregroundStyle(.orange).lineLimit(1).padding(.horizontal, 4.5).padding(.vertical, 1).background(Color.orange.opacity(isDark ? 0.16 : 0.10), in: Capsule()).help("互斥标签：\(item.exclusiveTags.joined(separator: ", "))") }
                                Text(item.humanWaitReasonLabel).font(.system(size: 9, weight: .medium)).foregroundStyle(.orange).lineLimit(1)
                                Spacer(minLength: 4)
                                Button { onSendAction(.init(targetSlot: .host, action: "cancel_queued_job", arguments: ["queue_id": item.queueId])) } label: {
                                    Text("取消").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.secondary).padding(.horizontal, 5.5).padding(.vertical, 1.5).background(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05), in: Capsule())
                                }.buttonStyle(.plain).fixedSize(horizontal: true, vertical: false).help("从等待队列中取消此任务（\(item.queueId)）")
                            }
                            Text(item.summary).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(item.summary)
                        }
                    }
                }
            }
        }.padding(8).background(Color.orange.opacity(isDark ? 0.08 : 0.055), in: shape).overlay { shape.strokeBorder(Color.orange.opacity(isDark ? 0.24 : 0.18), lineWidth: 0.8) }
    }

    private func dispatchAnchorCard(_ item: FleetBridgeDispatchItem, nodes: [FleetBridgeNodeItem]) -> some View {
        let isDark = colorScheme == .dark, isRunning = item.status == .started, isProblem = item.status == .failed || item.status == .timedOut
        let canExpand = item.hasDiagnosticDetails, isExpanded = canExpand && ui.expandedDispatchIds.contains(item.runId)
        let barColor: Color? = isRunning ? (isDark ? .cyan : .blue) : (item.status == .failed ? .red : (item.status == .timedOut ? .orange : nil))
        let cTint: Color = ["codex": .blue, "gemini": .indigo, "agy": .teal, "antigravity": .teal, "antigravity-cli": .teal, "antigravity-desktop": .teal, "claude": .orange, "claude-code": .orange, "repo-steward": .teal][(item.originCarrier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? .secondary
        let targetName = item.targetDisplayName(using: nodes)
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)

        return HStack(spacing: 0) {
            if let barColor { RoundedRectangle(cornerRadius: 2, style: .continuous).fill(barColor).frame(width: 3).padding(.vertical, 5) }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    BridgeBadgePill(text: item.carrierBadgeTitle, tint: cTint, isDark: isDark, icon: item.carrierSymbolName, fontSize: 10, horizontalPadding: 6, verticalPadding: 2).fixedSize(horizontal: true, vertical: false)
                    if let ch = item.humanRouteChannelLabel {
                        Text(ch).font(.system(size: 9.5, weight: .medium)).foregroundStyle(item.isLocalAgentRunnerJob ? .indigo : .secondary).lineLimit(1).padding(.horizontal, 5.5).padding(.vertical, 1.5)
                            .background((item.isLocalAgentRunnerJob ? Color.indigo : .primary).opacity(isDark ? 0.15 : 0.08), in: Capsule()).fixedSize(horizontal: true, vertical: false)
                    }
                    Image(systemName: "arrow.right").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary)
                    let resolvedHop = item.remoteTargetHost.map { hop in nodes.first { $0.nodeId.caseInsensitiveCompare(hop) == .orderedSame || $0.nodeId.lowercased().hasSuffix("-\(hop.lowercased())") }?.displayName ?? hop } ?? targetName
                    Text(resolvedHop).font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.tail).layoutPriority(-1)
                    if item.woken { BridgeBadgePill(text: "⚡唤醒", tint: .orange, isDark: isDark, fontSize: 9.5, horizontalPadding: 5, verticalPadding: 1).fixedSize(horizontal: true, vertical: false) }
                    if item.promotedJobId != nil { BridgeBadgePill(text: "转后台", tint: .teal, isDark: isDark, fontSize: 9.5, horizontalPadding: 5, verticalPadding: 1).fixedSize(horizontal: true, vertical: false) }
                    Spacer(minLength: 4)
                    dispatchStatusView(item, isExpanded: isExpanded, canExpand: canExpand).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
                HStack(spacing: 6) {
                    if let proj = item.cleanProjectContext {
                        HStack(spacing: 3) { Image(systemName: "folder.fill").font(.system(size: 8.5)); Text(proj).font(.system(size: 10, weight: .medium)).lineLimit(1) }
                            .foregroundStyle(.blue).padding(.horizontal, 5).padding(.vertical, 1).background(Color.blue.opacity(isDark ? 0.15 : 0.10), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    Text(item.remoteTransportActionTitle.map { "\($0)（经 \(targetName)）" } ?? item.humanIntentTitle).font(.system(size: 11, weight: isRunning ? .semibold : .medium)).foregroundStyle(isRunning ? .primary : .secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    if !isRunning, let rel = relativeTimestampText(item.startedAt) { Text(rel).font(.system(size: 10)).foregroundStyle(.tertiary) }
                }
                let preview = item.cleanedCommandPreview
                if !preview.isEmpty && !item.isRoutineConnectivityProbe { Text(preview).font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle) }
                if isExpanded {
                    VStack(alignment: .leading, spacing: 3.5) {
                        if let headline = item.diagnosticHeadline { Text(headline).font(.system(size: 10, weight: .medium)).foregroundStyle(item.status == .timedOut ? .orange : .secondary) }
                        if let excerpt = item.cleanedFailureExcerpt {
                            Text(excerpt).font(.system(size: 9.5, design: .monospaced)).foregroundStyle(.primary.opacity(0.86)).lineLimit(3).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 6).padding(.vertical, 4).background(Color.primary.opacity(isDark ? 0.08 : 0.045), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                    }.padding(.top, 2)
                }
            }.padding(.leading, barColor != nil ? 8 : 9).padding(.trailing, 9).padding(.vertical, 7)
        }
        .contentShape(Rectangle())
        .onTapGesture { guard canExpand else { return }; withAnimation(.snappy(duration: 0.15)) { if ui.expandedDispatchIds.contains(item.runId) { ui.expandedDispatchIds.remove(item.runId) } else { ui.expandedDispatchIds.insert(item.runId) } } }
        .background(isRunning ? (isDark ? Color.cyan.opacity(0.10) : Color(red: 0.935, green: 0.968, blue: 1.0)) : (isProblem ? (isDark ? Color.red.opacity(0.09) : Color(red: 1.0, green: 0.955, blue: 0.955)) : OPLMenuBarStyle.subRowFillColor(isDark: isDark)), in: shape)
        .overlay { if isRunning { shape.strokeBorder((isDark ? Color.cyan : .blue).opacity(isDark ? 0.34 : 0.26), lineWidth: 0.85) } else if isProblem { shape.strokeBorder(Color.red.opacity(0.24), lineWidth: 0.75) } }
    }

    @ViewBuilder private func dispatchStatusView(_ item: FleetBridgeDispatchItem, isExpanded: Bool, canExpand: Bool) -> some View {
        let isDark = colorScheme == .dark
        switch item.status {
        case .started:
            TimelineView(.periodic(from: .now, by: 1.0)) { ctx in
                let tint: Color = isDark ? .cyan : .blue
                let elapsed = item.liveElapsedSeconds(now: ctx.date).map { $0 < 60 ? "\($0)s" : ($0 < 3600 ? ($0 % 60 > 0 ? "\($0 / 60)m\($0 % 60)s" : "\($0 / 60)m") : "\($0 / 3600)h\(($0 % 3600) / 60)m") } ?? ""
                HStack(spacing: 3.5) { Circle().fill(tint).frame(width: 5.5, height: 5.5); Text(elapsed.isEmpty ? "运行中" : "运行中 · \(elapsed)").font(.system(size: 10, weight: .bold).monospacedDigit()) }
                    .foregroundStyle(tint).padding(.horizontal, 7).padding(.vertical, 2).background(tint.opacity(isDark ? 0.18 : 0.12), in: Capsule())
            }
        case .completed:
            let dur = item.durationMs.flatMap { $0 > 0 ? ($0 < 1000 ? "\($0)ms" : (Double($0) / 1000 < 60 ? String(format: "%.1fs", Double($0) / 1000) : String(format: "%.1fm", Double($0) / 60000))) : nil } ?? "完成"
            HStack(spacing: 3) { Image(systemName: "checkmark").font(.system(size: 8.5, weight: .bold)); Text(dur).font(.system(size: 10.5, weight: .medium).monospacedDigit()) }.foregroundStyle(.teal)
        case .failed:
            expandableBadge(item.exitCode.map { "失败 (\($0))" } ?? "失败", .red, canExpand, isExpanded)
        case .timedOut:
            expandableBadge(item.compactTimeoutBadgeText, item.inferredTimeoutReason == .channelTimeout ? .pink : .orange, canExpand, isExpanded)
        case .unknown:
            HStack(spacing: 3) { Text("未知").font(.caption2); if canExpand { Image(systemName: isExpanded ? "chevron.up" : "chevron.down").font(.system(size: 7.5, weight: .bold)) } }.foregroundStyle(.secondary)
        }
    }

    private func expandableBadge(_ label: String, _ tint: Color, _ canExpand: Bool, _ isExpanded: Bool) -> some View {
        HStack(spacing: 3) {
            Text(label).font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            if canExpand { Image(systemName: isExpanded ? "chevron.up" : "chevron.down").font(.system(size: 7.5, weight: .bold)) }
        }.foregroundStyle(tint).padding(.horizontal, 6.5).padding(.vertical, 1.5).background(tint.opacity(0.14), in: Capsule())
    }

    private func relativeTimestampText(_ iso: String) -> String? {
        let f1 = ISO8601DateFormatter(); f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = f1.date(from: iso) ?? ISO8601DateFormatter().date(from: iso) else { return nil }
        let d = Date().timeIntervalSince(date)
        return d < 45 ? "刚刚" : (d < 3600 ? "\(max(1, Int(d / 60))) 分钟前" : (d < 86400 ? "\(Int(d / 3600)) 小时前" : date.formatted(date: .abbreviated, time: .shortened)))
    }
}
#endif
