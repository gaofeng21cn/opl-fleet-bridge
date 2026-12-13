#if os(macOS)
import OPLMacMenuBarKit
import SwiftUI

struct MenuBarPanelView: View {
    @ObservedObject var store: MenuBarStore
    @ObservedObject var updater: AppUpdater

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection

            if let error = store.errorMessage, !error.isEmpty {
                Divider()
                OPLMenuBarErrorBanner(
                    message: error,
                    tint: .orange,
                    onDismiss: { store.errorMessage = nil }
                )
            }

            if let oplApp = store.status?.oplApp, oplApp.connected {
                Divider()
                oplAppSection(oplApp)
            }

            Divider()
            accountSection

            Divider()
            harnessesSection

            Divider()
            desktopSection

            Divider()
            pairingAndDevicesSection

            Divider()
            footerSection
        }
        .frame(width: OPLMenuBarStyle.defaultWidth, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var headerSection: some View {
        OPLMenuBarHeader(
            title: store.computerName,
            subtitle: MenuBarStatusLogic.statusSummary(status: store.status, isStarting: store.isStartingHost),
            statusColor: headerStatusColor,
            subtitleColor: store.visualMode == .linkAttention ? .orange : .secondary
        ) {
            Image(nsImage: MenuBarIconRenderer.render(mode: store.visualMode))
                .resizable()
                .frame(width: 20, height: 20)
                .padding(6)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        } trailing: {
            Toggle(isOn: Binding(
                get: { store.status?.remoteEnabled ?? false },
                set: { store.toggleRemote($0) }
            )) {
                EmptyView()
            }
            .toggleStyle(.switch)
            .labelsHidden()
            .disabled(store.isMutating || store.isStartingHost)
            .help("开启或暂停手机远程访问")
        }
    }

    private func oplAppSection(_ oplApp: HostOplAppSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "macwindow")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("One Person Lab 正在运行")
                        .font(.subheadline.weight(.semibold))
                    Text(oplApp.runningCount > 0 ? "运行中任务：\(oplApp.runningCount)" : (oplApp.windowVisible ? "主窗口已显示" : "主窗口已隐藏到菜单栏"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    Button("打开运行状态") { store.triggerOplAppAction("openRuntime") }
                    Button("打开 OPL Link 设置") { store.triggerOplAppAction("openLinkSettings") }
                    Button("检查 OPL App 更新") { store.triggerOplAppAction("checkForUpdates") }
                    Divider()
                    Button("重新启动 One Person Lab") { store.triggerOplAppAction("restart") }
                    Button("退出 One Person Lab（保留手机远程）") { store.triggerOplAppAction("quit") }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }

            HStack(spacing: 6) {
                Button {
                    store.triggerOplAppAction(oplApp.windowVisible ? "hideWindow" : "showWindow")
                } label: {
                    Label(oplApp.windowVisible ? "隐藏窗口" : "显示窗口", systemImage: oplApp.windowVisible ? "eye.slash" : "macwindow")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    store.triggerOplAppAction("newTask")
                } label: {
                    Label("新建任务", systemImage: "plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    store.triggerOplAppAction("openRuntime")
                } label: {
                    Label("状态", systemImage: "waveform.path.ecg")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .disabled(store.isMutating)

            if !oplApp.recentThreads.isEmpty {
                DisclosureGroup(
                    isExpanded: $store.showRecentThreads,
                    content: {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(oplApp.recentThreads.prefix(4)) { thread in
                                Button {
                                    store.triggerOplAppAction("openThread", threadId: thread.id)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: thread.isRunning ? "circle.dotted" : "bubble.left")
                                            .font(.caption2)
                                            .foregroundStyle(thread.isRunning ? Color.accentColor : .secondary)
                                        Text(thread.displayTitle)
                                            .font(.caption)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer()
                                        Image(systemName: "arrow.up.forward")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.vertical, 3)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help(thread.displayTitle)
                            }
                        }
                        .padding(.top, 4)
                    },
                    label: {
                        Text("最近任务（\(oplApp.recentThreads.count)）")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                )
            }
        }
        .padding(OPLMenuBarStyle.sectionPadding)
    }

    @ViewBuilder
    private var accountSection: some View {
        let account = store.status?.account
        let relayStatus = store.status?.relay.status ?? "stopped"
        let needsAuth = relayStatus == "account_required" || (account?.signedIn == false && (store.status?.pairedDevices ?? 0) == 0)

        VStack(alignment: .leading, spacing: 10) {
            if account?.signedIn == true && !store.showSignInForm {
                HStack(spacing: 8) {
                    Image(systemName: "person.crop.circle")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account?.email ?? "OPL 账号已授权")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            Circle()
                                .fill(relayStatusColor(relayStatus))
                                .frame(width: OPLMenuBarStyle.statusDotSize, height: OPLMenuBarStyle.statusDotSize)
                            Text(relayStatusText(relayStatus, reasonCode: store.status?.relay.reasonCode))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if relayStatus != "ready" {
                        Button {
                            store.reconnectRemote()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(store.isMutating)
                        .help("立即重连中继服务")
                    }
                    Menu {
                        Button("在浏览器打开 OPL 账号中心") { store.openGatewayPortal() }
                        Button("更换账号（退出当前授权）", role: .destructive) { store.signOutAccount() }
                    } label: {
                        Image(systemName: "ellipsis")
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
            } else {
                HStack {
                    Label("OPL 账号发现（推荐）", systemImage: "person.crop.circle.badge.checkmark")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if store.status == nil && !store.isStartingHost {
                        Button("启动后台") {
                            Task { await store.bootDaemon() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }

                if needsAuth {
                    Text("绑定同一个 OPL Cloud 账号后，手机、平板或网页端登录 OPL Link 即可自动找到这台设备。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !store.showSignInForm {
                    HStack(spacing: 6) {
                        if account?.oplCliAvailable == true {
                            Button("复用本机 OPL 账号") {
                                store.reuseOplAccount()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(store.isMutating)
                        }
                        Button("账号密码登录") {
                            store.showSignInForm = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(store.isMutating || store.status == nil)

                        Button("注册/管理") {
                            store.openGatewayPortal()
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }
                } else {
                    AccountSignInCard(store: store)
                }
            }
        }
        .padding(OPLMenuBarStyle.sectionPadding)
    }

    private var harnessesSection: some View {
        let rows = MenuBarStatusLogic.displayHarnesses(from: store.status?.harnesses ?? [])
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("可远程访问的工具", systemImage: "cpu")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !rows.isEmpty {
                    let total = rows.filter { $0.isEnabled && $0.online }.count
                    Text("\(total) 个在线")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            if !rows.isEmpty {
                VStack(spacing: 8) {
                    ForEach(rows) { item in
                        HStack(spacing: 10) {
                            Circle()
                                .fill(item.online ? MacLinkTheme.accent : (item.isEnabled ? .orange : .secondary))
                                .frame(width: OPLMenuBarStyle.statusDotSize, height: OPLMenuBarStyle.statusDotSize)

                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(item.name)
                                        .font(.subheadline.weight(.medium))
                                    if item.isReadOnly {
                                        Text("只读")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(.quaternary, in: Capsule())
                                    }
                                }
                                Text(item.statusLabel)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Toggle(isOn: Binding(
                                get: { item.isEnabled },
                                set: { store.toggleHarnesses(item.harnessIDs, enabled: $0) }
                            )) {
                                EmptyView()
                            }
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .labelsHidden()
                            .disabled(store.isMutating)
                        }
                    }
                }
            } else {
                Text("正在检测本机 Codex、Claude Code、Antigravity 与 DeepSeek Harness 环境…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("远程执行审批策略")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Picker(
                    "远程执行审批策略",
                    selection: Binding(
                        get: { store.status?.config.effectiveApprovalMode ?? "auto" },
                        set: { store.setApprovalMode($0) }
                    )
                ) {
                    Text("自动执行").tag("auto")
                    Text("OPL Link 确认").tag("manual")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(store.isMutating)
                Text("高危命令与文件修改可设为由手机或网页端逐条审批。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(OPLMenuBarStyle.sectionPadding)
    }

    private var desktopSection: some View {
        let desktop = store.status?.desktop
        let crossdesk = desktop?.crossdesk
        let needsScreenRec = crossdesk?.installed == true && crossdesk?.permissions?.screenRecording == false
        let needsAccessibility = crossdesk?.installed == true && crossdesk?.permissions?.accessibility == false
        let isReady = (desktop?.available == true) && (desktop?.configApplied == true)
        let passwordReady = desktop?.passwordApplied == true
        let subtitle: String = if store.status == nil {
            "连接后台后可自动托管本机 RustDesk"
        } else if isReady && !passwordReady {
            [
                desktop?.deviceId.map { "ID \($0)" },
                desktop?.serverHost,
                "密码待写入",
            ].compactMap { $0 }.joined(separator: " · ")
        } else if isReady {
            [
                desktop?.deviceId.map { "ID \($0)" },
                desktop?.serverHost,
                "已就绪",
            ].compactMap { $0 }.joined(separator: " · ")
        } else if desktop?.available == true {
            "已检测到 RustDesk，点击一键接入自建服务"
        } else {
            "未安装，点击自动安装并接入自建服务"
        }
        let buttonTitle = if isReady && !passwordReady {
            "写入密码"
        } else if isReady {
            "重新同步"
        } else {
            "一键配置"
        }

        let crossdeskInstallState = crossdesk?.installState ?? (crossdesk?.installed == true ? "installed" : "not_installed")
        let isInstallingCrossDesk = crossdeskInstallState == "downloading" || crossdeskInstallState == "verifying"

        return VStack(alignment: .leading, spacing: 8) {
            if store.status != nil {
                HStack(spacing: 8) {
                    Image(systemName: "macwindow.on.rectangle")
                        .foregroundStyle(
                            needsScreenRec || needsAccessibility || crossdeskInstallState == "failed"
                                ? .orange
                                : (crossdesk?.connected == true || isInstallingCrossDesk ? MacLinkTheme.accent : .secondary)
                        )
                    VStack(alignment: .leading, spacing: 2) {
                        Text("CrossDesk 远程桌面")
                            .font(.subheadline.weight(.semibold))
                        if isInstallingCrossDesk {
                            let pct = crossdesk?.installProgress
                            Text(crossdeskInstallState == "verifying"
                                ? "正在校验签名与完整性…"
                                : (pct.map { "正在按需下载组件（\($0)%）…" } ?? "正在按需下载组件…"))
                                .font(.caption2)
                                .foregroundStyle(MacLinkTheme.accent)
                                .lineLimit(1)
                        } else if crossdeskInstallState == "failed" {
                            Text(crossdesk?.installError ?? "组件下载失败，请点击重试")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                        } else if let crossdesk, crossdesk.installed {
                            Text([
                                crossdesk.deviceId.map { "ID \($0)" },
                                crossdesk.serverHost,
                                crossdesk.legacyPreserved == true
                                    ? "独立版已保留"
                                    : (needsScreenRec ? "缺屏幕录制" : (needsAccessibility ? "缺辅助功能" : (crossdesk.connected == true ? "已在线" : (crossdesk.running == true ? "连接中" : "已停用")))),
                            ].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text("首次开启时从 dl.medopl.com 按需校验下载")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    if isInstallingCrossDesk {
                        Button("取消") {
                            store.disableCrossDesk()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(store.isMutating)
                    } else if let crossdesk, crossdesk.installed && (crossdesk.running == true || crossdesk.legacyPreserved == true) {
                        if needsScreenRec {
                            Button("授权录屏") {
                                store.promptScreenRecordingPermission()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.small)
                        } else if needsAccessibility {
                            Button("授权控制") {
                                store.promptAccessibilityPermission()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        } else if crossdesk.legacyPreserved != true {
                            Button("停用") {
                                store.disableCrossDesk()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(store.isMutating)
                        }
                    } else {
                        Button(crossdeskInstallState == "failed" ? "重试下载" : (crossdesk?.installed == true ? "启动" : "开启")) {
                            store.enableCrossDesk()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(store.isMutating)
                    }
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "desktopcomputer")
                    .foregroundStyle(isReady && passwordReady ? MacLinkTheme.accent : (isReady ? .orange : .secondary))
                VStack(alignment: .leading, spacing: 2) {
                    Text("RustDesk 远程桌面")
                        .font(.subheadline.weight(.semibold))
                    Text(subtitle.isEmpty ? "自动托管服务已就绪" : subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(buttonTitle) {
                    store.configureDesktop(installIfMissing: true, elevatePassword: !isReady || !passwordReady)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(store.isMutating || store.status == nil)
            }
        }
        .padding(OPLMenuBarStyle.sectionPadding)
    }

    private var pairingAndDevicesSection: some View {
        let devices = store.status?.devices ?? []
        let onlineCount = devices.filter(\.isConnected).count
        let subtitle: String = if devices.isEmpty {
            "当前无已连接设备 · 同账号登录自动发现，免登录可扫码"
        } else if onlineCount == devices.count {
            "当前在线 \(onlineCount) 台设备 · 同账号自动发现，免登录可扫码"
        } else if onlineCount > 0 {
            "当前在线 \(onlineCount) 台（共 \(devices.count) 台已授权）· 同账号自动发现"
        } else {
            "当前无在线设备（\(devices.count) 台已授权）· 同账号自动发现"
        }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("设备与临时配对", systemImage: "iphone.and.arrow.forward")
                        .font(.subheadline.weight(.semibold))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button {
                    if store.pairing != nil {
                        store.clearPairing()
                    } else {
                        store.createPairing()
                    }
                } label: {
                    Label(store.pairing == nil ? "配对二维码" : "关闭码", systemImage: "qrcode")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(store.isMutating || store.status?.remoteEnabled != true || store.status?.relay.status != "ready")
            }

            if let pairing = store.pairing {
                QRCodeCardView(
                    pairing: pairing,
                    secondsRemaining: store.pairingSecondsRemaining,
                    copied: store.copiedPairingURL,
                    onCopy: { store.copyPairingURL() },
                    onRefresh: { store.createPairing() },
                    onClose: { store.clearPairing() }
                )
            }

            if !devices.isEmpty {
                Divider()
                if devices.count > 5 {
                    ScrollView {
                        deviceRows(devices)
                    }
                    .frame(height: 190)
                } else {
                    deviceRows(devices)
                }
            }
        }
        .padding(OPLMenuBarStyle.sectionPadding)
    }

    private func deviceRows(_ devices: [HostPairedDevice]) -> some View {
        let sorted = devices.sorted { a, b in
            if a.isConnected != b.isConnected { return a.isConnected }
            return a.lastSeenAt > b.lastSeenAt
        }
        return VStack(spacing: 6) {
            ForEach(sorted) { device in
                let isWeb = device.name.localizedCaseInsensitiveContains("web")
                HStack(spacing: 8) {
                    Circle()
                        .fill(device.isConnected ? MacLinkTheme.accent : Color.secondary.opacity(0.5))
                        .frame(width: 6, height: 6)
                    Image(systemName: isWeb ? "globe" : "iphone")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(device.name)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Text(device.isConnected ? "在线" : "上次连接：" + Self.relativeDate(device.lastSeenAt))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(device.isConnected ? "断开" : "移除") {
                        store.revokeDevice(device.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(store.isMutating)
                }
            }
        }
    }

    private var footerSection: some View {
        OPLMenuBarFooter(
            updater: updater,
            appName: "OPL Fleet Link",
            onQuit: { store.quitEverything() }
        ) {
            HStack(spacing: 8) {
                Toggle("登录时启动", isOn: Binding(
                    get: { store.status?.service.installed ?? false },
                    set: { store.toggleLaunchAtLogin($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(store.isMutating)

                if store.isOplAppInstalled && store.status?.oplApp?.connected != true {
                    Button("打开 OPL App") {
                        store.openOplApp()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        } moreMenu: {
            if store.status?.oplApp?.connected == true {
                Button("打开 OPL App 远程设置") {
                    store.triggerOplAppAction("openLinkSettings")
                }
                Toggle("与 OPL App 共用状态栏图标", isOn: Binding(
                    get: { store.singleIconCooperation },
                    set: { store.toggleSingleIconCooperation($0) }
                ))
                Divider()
            } else {
                Toggle("运行 OPL App 时合并为单图标", isOn: Binding(
                    get: { store.singleIconCooperation },
                    set: { store.toggleSingleIconCooperation($0) }
                ))
            }
            Button("隐藏状态栏图标（后台继续运行）") {
                store.hideMenuBarIcon()
            }
            Button("查看诊断日志") {
                store.openHostLogs()
            }
            Button("重启远程后台") {
                store.restartDaemon()
            }
        }
    }

    private var headerStatusColor: Color {
        switch store.visualMode {
        case .linkOnlyReady, .appAndLinkActive:
            return MacLinkTheme.accent
        case .linkConnecting:
            return MacLinkTheme.accent
        case .linkPaused, .appActiveLinkPaused:
            return .secondary
        case .linkAttention:
            return .orange
        }
    }

    private func relayStatusColor(_ status: String) -> Color {
        switch status {
        case "ready": return MacLinkTheme.accent
        case "connecting", "reconnecting": return MacLinkTheme.accent
        case "disabled": return .secondary
        default: return .orange
        }
    }

    private func relayStatusText(_ status: String, reasonCode: String?) -> String {
        if reasonCode == "CONNECTION_REPLACED" { return "连接被新进程替换，可重连" }
        switch status {
        case "ready": return "中继连接就绪（直连优先 · E2EE）"
        case "connecting": return "正在连接中继服务…"
        case "reconnecting": return "正在自动恢复连接…"
        case "disabled": return "手机访问已暂停"
        case "account_required": return "需要授权或登录"
        default: return "连接异常"
        }
    }

    private static func relativeDate(_ iso: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: iso) ?? ISO8601DateFormatter().date(from: iso) else {
            return iso
        }
        let rel = RelativeDateTimeFormatter()
        rel.locale = Locale(identifier: "zh_CN")
        rel.unitsStyle = .short
        return rel.localizedString(for: date, relativeTo: Date())
    }
}
#endif
