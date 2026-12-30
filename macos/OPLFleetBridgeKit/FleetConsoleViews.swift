#if os(macOS)
import AppKit
import SwiftUI

// MARK: - Tailscale Form: Menu Bar `.fleet` Popover Strip

public struct FleetPopoverGPUStripView: View {
    @ObservedObject public var store: FleetGPUConsoleStore
    public let onOpenConsole: (FleetGPUConsoleTab?) -> Void
    @Environment(\.colorScheme) private var colorScheme

    @MainActor
    public init(
        store: FleetGPUConsoleStore? = nil,
        onOpenConsole: @escaping (FleetGPUConsoleTab?) -> Void
    ) {
        self.store = store ?? .shared
        self.onOpenConsole = onOpenConsole
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let cards = Array(store.popoverCoreNodes.prefix(4))

        VStack(alignment: .leading, spacing: 8) {
            openConsoleHeroButton(isDark: isDark)

            if !cards.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "memorychip.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.teal)
                        Text("核心算力与显存速览")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if let snap = store.snapshot {
                            Text(snap.formattedObservedAge())
                                .font(.system(size: 10, weight: .medium).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }

                    ForEach(cards) { node in
                        popoverNodeCompactCard(node, isDark: isDark)
                    }
                }
                .padding(10)
                .background(
                    isDark ? Color.white.opacity(0.045) : Color.white.opacity(0.92),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isDark ? Color.white.opacity(0.08) : Color(red: 0.85, green: 0.88, blue: 0.92),
                            lineWidth: 0.7
                        )
                }
            }
        }
        .onAppear {
            store.setPopoverFleetVisibility(true)
        }
        .onDisappear {
            store.setPopoverFleetVisibility(false)
        }
    }

    private func openConsoleHeroButton(isDark: Bool) -> some View {
        let accent: Color = isDark ? .cyan : .blue
        return Button {
            onOpenConsole(.nodes)
        } label: {
            HStack(spacing: 9) {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(accent.opacity(isDark ? 0.22 : 0.13))
                    .frame(width: 28, height: 28)
                    .overlay {
                        Image(systemName: "macwindow.on.rectangle")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(accent)
                    }

                VStack(alignment: .leading, spacing: 1) {
                    Text("打开舰队控制台")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("节点显存归属 · AI 服务探活 · 模型锁对齐 · 租约流水")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Text("⌘O")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(accent)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2.5)
                    .background(accent.opacity(isDark ? 0.18 : 0.11), in: Capsule())

                Image(systemName: "arrow.up.forward")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                isDark ? Color(red: 0.12, green: 0.14, blue: 0.18) : Color(red: 0.945, green: 0.965, blue: 0.995),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(accent.opacity(isDark ? 0.34 : 0.24), lineWidth: 0.85)
            }
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .keyboardShortcut("o", modifiers: .command)
        .help("打开独立原生 macOS 舰队算力控制台主窗口 (⌘O)")
    }

    private func popoverNodeCompactCard(_ node: FleetGPUNodeSnapshot, isDark: Bool) -> some View {
        let dotColor = FleetConsolePalette.powerColor(node.powerState, isDark: isDark)
        let evictable = !node.evictableWarmServices.isEmpty
        let isWaking = store.inFlightActions.contains("wake:\(node.nodeId)")
        let isEvicting = store.inFlightActions.contains("evict:\(node.nodeId)")

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)

                Text(node.displayName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let temp = node.tempC, node.powerState == .online {
                    Text("\(temp)°C")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(temp >= 78 ? .orange : .secondary)
                }

                Spacer(minLength: 4)

                Text(node.formattedVRAMSummary)
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(node.powerState == .online ? .primary : .secondary)
                    .lineLimit(1)
            }

            FleetMiniVRAMBar(node: node, height: 5.5)

            HStack(spacing: 6) {
                Text(node.primaryHolderSummary)
                    .font(.system(size: 10))
                    .foregroundStyle(node.hasBusyInference ? (isDark ? .cyan : .blue) : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if node.powerState == .sleeping && node.wakeable {
                    Button {
                        Task { await store.wakeNode(nodeId: node.nodeId) }
                    } label: {
                        Text(isWaking ? "唤醒中…" : "唤醒")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(isWaking ? 0.6 : 0.95), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isWaking)
                } else if node.powerState == .online && node.tier == .tier1LanCuda {
                    Button {
                        Task { await store.evictIdleVRAM(nodeId: node.nodeId) }
                    } label: {
                        Text(isEvicting ? "释放中…" : "释放空闲显存")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(evictable ? .teal : .secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                evictable
                                    ? Color.teal.opacity(isDark ? 0.18 : 0.11)
                                    : (isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.04)),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!evictable || isEvicting)
                    .help(
                        evictable
                            ? "礼貌卸载该卡空闲热驻留权重，不打断任何推理任务"
                            : (node.hasBusyInference ? "当前存在推理或活跃租约，受红线保护禁止打断" : "显存已处于干净待命状态")
                    )
                }
            }
        }
        .padding(.horizontal, 8.5)
        .padding(.vertical, 7)
        .background(
            isDark ? Color.white.opacity(0.04) : Color(red: 0.962, green: 0.972, blue: 0.988),
            in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
        )
    }
}

// MARK: - Shared Palette & Atomic Controls

enum FleetConsolePalette {
    static func powerColor(_ state: FleetGPUPowerState, isDark: Bool) -> Color {
        switch state {
        case .online:
            return isDark ? Color(red: 0.20, green: 0.84, blue: 0.62) : Color(red: 0.06, green: 0.60, blue: 0.42)
        case .sleeping:
            return .orange
        case .offline:
            return .secondary
        case .unconfigured:
            return isDark ? .cyan.opacity(0.75) : .blue.opacity(0.75)
        }
    }

    static func serviceStateColor(_ state: FleetGPUServiceState, isDark: Bool) -> Color {
        switch state {
        case .busy:
            return isDark ? .cyan : .blue
        case .warmIdle:
            return .teal
        case .unloaded:
            return .secondary
        }
    }

    static func cardFill(isDark: Bool) -> Color {
        isDark ? Color(red: 0.135, green: 0.145, blue: 0.172) : Color.white
    }

    static func canvasBackground(isDark: Bool) -> Color {
        isDark ? Color(red: 0.095, green: 0.102, blue: 0.122) : Color(red: 0.956, green: 0.964, blue: 0.978)
    }

    static func subtleBorder(isDark: Bool) -> Color {
        isDark ? Color.white.opacity(0.085) : Color.black.opacity(0.08)
    }
}

struct FleetMiniVRAMBar: View {
    let node: FleetGPUNodeSnapshot
    var height: CGFloat = 6
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let segments = node.vramSegments
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.07))
                if node.powerState == .online, !segments.isEmpty {
                    HStack(spacing: 1) {
                        ForEach(segments) { seg in
                            if seg.mib > 0 {
                                Rectangle()
                                    .fill(seg.category.color(isDark: isDark))
                                    .frame(width: max(2, geo.size.width * CGFloat(seg.fraction)))
                            }
                        }
                    }
                    .clipShape(Capsule())
                }
            }
        }
        .frame(height: height)
    }
}

// MARK: - OrbStack Form: Standalone Native macOS 14+ Console Root

public struct FleetConsoleRootView: View {
    @ObservedObject public var store: FleetGPUConsoleStore
    public var onCloseToMenuBar: (() -> Void)?
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @FocusState private var isSearchFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    @MainActor
    public init(
        store: FleetGPUConsoleStore? = nil,
        onCloseToMenuBar: (() -> Void)? = nil
    ) {
        self.store = store ?? .shared
        self.onCloseToMenuBar = onCloseToMenuBar
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebarColumn(isDark: isDark)
                .navigationSplitViewColumnWidth(min: 232, ideal: 240, max: 264)
        } detail: {
            VStack(spacing: 0) {
                topUnifiedBar(isDark: isDark)

                Rectangle()
                    .fill(FleetConsolePalette.subtleBorder(isDark: isDark))
                    .frame(height: 1)

                globalFeedbackBanner(isDark: isDark)

                Group {
                    switch store.selectedTab {
                    case .nodes:
                        FleetConsoleNodesPane(store: store)
                    case .services:
                        FleetConsoleServicesPane(store: store)
                    case .models:
                        FleetConsoleModelsPane(store: store)
                    case .activity:
                        FleetConsoleActivityPane(store: store)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if store.isLogDrawerExpanded {
                    logDrawerPanel(isDark: isDark)
                }
            }
            .background(FleetConsolePalette.canvasBackground(isDark: isDark))
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 1040, minHeight: 660)
        .onChange(of: store.searchFocusToken) {
            isSearchFocused = true
        }
        .sheet(isPresented: $store.pendingPruneConfirmation) {
            pruneConfirmationSheet(isDark: isDark)
        }
        .sheet(item: $store.pendingLeaseReleaseTarget) { lease in
            leaseReleaseConfirmationSheet(lease: lease, isDark: isDark)
        }
    }

    // MARK: - Left Vibrancy Sidebar

    private func sidebarColumn(isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 9) {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.blue, Color.teal],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 32, height: 32)
                        .overlay {
                            Image(systemName: "cpu.fill")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(.white)
                        }

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text("OPL Fleet 控制台")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundStyle(.primary)
                        Text("异构算力与显存编排网格")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }

                let onlineCUDA = store.allNodes.filter { $0.tier == .tier1LanCuda && $0.powerState == .online }.count
                let totalCUDA = store.allNodes.filter { $0.tier == .tier1LanCuda }.count
                let activeLeases = store.allActiveLeases.filter { !$0.isExpiredOrOrphan() }.count

                HStack(spacing: 6) {
                    sidebarStatChip(
                        icon: "bolt.fill",
                        text: "CUDA \(onlineCUDA)/\(totalCUDA)",
                        tint: onlineCUDA > 0 ? .teal : .orange,
                        isDark: isDark
                    )
                    sidebarStatChip(
                        icon: "lock.fill",
                        text: "租约 \(activeLeases)",
                        tint: activeLeases > 0 ? (isDark ? .cyan : .blue) : .secondary,
                        isDark: isDark
                    )
                }
                .padding(.top, 3)
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 14)

            Text("导航视图")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 18)
                .padding(.bottom, 6)

            VStack(spacing: 4) {
                ForEach(FleetGPUConsoleTab.allCases) { tab in
                    sidebarRow(tab, isDark: isDark)
                }
            }
            .padding(.horizontal, 10)

            Spacer(minLength: 16)

            VStack(alignment: .leading, spacing: 8) {
                Rectangle()
                    .fill(FleetConsolePalette.subtleBorder(isDark: isDark))
                    .frame(height: 1)

                if let snap = store.snapshot {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(snap.isStale() ? Color.orange : Color.teal)
                                .frame(width: 6, height: 6)
                            Text(snap.isStale() ? "快照待刷新" : "原子快照同步正常")
                                .font(.system(size: 11, weight: .semibold))
                            Spacer()
                            Text(snap.snapshotSource.uppercased())
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Text("观测时间：\(snap.formattedObservedAge())")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    Text("尚未读取到 gpu_status_snapshot.json")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                }

                HStack(spacing: 8) {
                    Button {
                        withAnimation(.snappy(duration: 0.16)) {
                            store.isLogDrawerExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: store.isLogDrawerExpanded ? "chevron.down" : "terminal")
                                .font(.system(size: 10, weight: .semibold))
                            Text(store.isLogDrawerExpanded ? "收起抽屉" : "日志 (\(store.logs.count))")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                        }
                        .foregroundStyle(store.isLogDrawerExpanded ? .primary : .secondary)
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 4)

                    if let onCloseToMenuBar {
                        Divider().frame(height: 11)
                        Button(action: onCloseToMenuBar) {
                            Text("隐藏 ⌘W")
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut("w", modifiers: .command)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .background(.ultraThinMaterial)
        .background(isDark ? Color(red: 0.11, green: 0.118, blue: 0.142) : Color(red: 0.928, green: 0.938, blue: 0.958))
    }

    private func sidebarStatChip(icon: String, text: String, tint: Color, isDark: Bool) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .bold))
            Text(text)
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7.5)
        .padding(.vertical, 3)
        .background(
            tint == .secondary
                ? (isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.05))
                : tint.opacity(isDark ? 0.18 : 0.11),
            in: Capsule()
        )
    }

    private func sidebarRow(_ tab: FleetGPUConsoleTab, isDark: Bool) -> some View {
        let selected = store.selectedTab == tab
        let accent: Color = isDark ? .cyan : .blue
        let badgeCount: Int = switch tab {
        case .nodes: store.allNodes.count
        case .services: store.capabilityMatrixItems.count
        case .models: store.modelRows.count
        case .activity: store.allActiveLeases.filter { !$0.isExpiredOrOrphan() }.count
        }

        return Button {
            store.switchTab(tab)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: tab.systemImage)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? accent : .secondary)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 1) {
                    Text(tab.title)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.85))
                    Text(tab.englishSubtitle)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                }

                Spacer(minLength: 4)

                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(selected ? accent : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            selected
                                ? accent.opacity(isDark ? 0.20 : 0.12)
                                : (isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.05)),
                            in: Capsule()
                        )
                }

                Text(tab.shortcutDisplay)
                    .font(.system(size: 10, weight: .medium, design: .rounded).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(
                selected
                    ? (isDark ? Color.white.opacity(0.10) : Color.white)
                    : Color.clear,
                in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
            )
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .strokeBorder(
                            isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.07),
                            lineWidth: 0.7
                        )
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(KeyEquivalent(tab.shortcutKey), modifiers: .command)
    }

    // MARK: - Top Unified Command & Search Bar

    private func topUnifiedBar(isDark: Bool) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(store.selectedTab.title)
                        .font(.system(size: 16, weight: .bold))
                    Text(store.selectedTab.englishSubtitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Text(tabSummarySubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 16)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("按节点、能力、模型或任务检索 (⌘F)", text: $store.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($isSearchFocused)
                if !store.searchQuery.isEmpty {
                    Button {
                        store.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(width: 260)
            .background(
                FleetConsolePalette.cardFill(isDark: isDark),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(FleetConsolePalette.subtleBorder(isDark: isDark), lineWidth: 0.75)
            }

            Button {
                store.focusSearchField()
            } label: {
                EmptyView()
            }
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
            .keyboardShortcut("f", modifiers: .command)

            Button {
                Task { await store.forceFreshRefresh() }
            } label: {
                HStack(spacing: 5) {
                    if store.isRefreshingAny {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.72)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    Text(store.isRefreshingAny ? "探活中…" : "强制刷新 ⌘R")
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    FleetConsolePalette.cardFill(isDark: isDark),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(FleetConsolePalette.subtleBorder(isDark: isDark), lineWidth: 0.75)
                }
            }
            .buttonStyle(.plain)
            .disabled(store.isRefreshingAny)
            .keyboardShortcut("r", modifiers: .command)
            .help("穿透本地缓存，并发直连局域网 HTTP 探针获取最新显存与服务状态 (⌘R)")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(isDark ? Color(red: 0.115, green: 0.122, blue: 0.146) : Color(red: 0.972, green: 0.978, blue: 0.988))
    }

    private var tabSummarySubtitle: String {
        switch store.selectedTab {
        case .nodes:
            return "四层异构算力拓扑（Tier 0 Apple Silicon · Tier 1 共享 CUDA 池 · Tier 2 HPC Slurm · Tier 3 Colab Burst）"
        case .services:
            return "按逻辑能力别名解耦业务与节点 IP，空闲支持礼貌卸载，忙中自动锁定保护"
        case .models:
            return "声明式 models.lock.json 版本治理 · 局域网/NAS 优先同步 · 上游版本只读审阅"
        case .activity:
            return "Lease v3 独占显存租约实时倒计时 · opl-fleet-core 热模亲和与协作清场流水"
        }
    }

    @ViewBuilder
    private func globalFeedbackBanner(isDark: Bool) -> some View {
        if let err = store.recoverableError {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(err.reason)
                        .font(.system(size: 12, weight: .semibold))
                    Text(err.suggestion)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("立即重试") {
                    Task { await store.forceFreshRefresh() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)

                Button {
                    store.clearRecoverableError()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 9)
            .background(Color.orange.opacity(isDark ? 0.14 : 0.10))
        } else if let msg = store.statusBannerMessage {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.teal)
                Text(msg)
                    .font(.system(size: 11.5, weight: .medium))
                Spacer()
                Button {
                    store.clearStatusBanner()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(Color.teal.opacity(isDark ? 0.13 : 0.09))
        }
    }

    // MARK: - Collapsible Execution Log Drawer

    private func logDrawerPanel(isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(FleetConsolePalette.subtleBorder(isDark: isDark))
                .frame(height: 1)

            HStack {
                Label("后台异步执行日志", systemImage: "terminal.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                Spacer()
                Button("收起") {
                    store.isLogDrawerExpanded = false
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 7)

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if store.logs.isEmpty {
                        Text("尚无手动运维指令记录；所有 CLI 调用均在后台异步线程执行，零阻塞主线程。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(store.logs) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: entry.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(entry.succeeded ? .teal : .orange)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 8) {
                                        Text(entry.title)
                                            .font(.system(size: 11.5, weight: .semibold))
                                        Text(entry.commandLabel)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Text("\(entry.durationMs) ms")
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(entry.detail)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                FleetConsolePalette.cardFill(isDark: isDark),
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 10)
            }
            .frame(height: 132)
        }
        .background(isDark ? Color(red: 0.08, green: 0.086, blue: 0.104) : Color(red: 0.935, green: 0.945, blue: 0.962))
    }

    // MARK: - Secondary Confirmation Sheets

    private func pruneConfirmationSheet(isDark: Bool) -> some View {
        let files = store.totalPrunableDeprecatedFiles
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "trash.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("确认清理已淘汰的旧版模型权重？")
                        .font(.system(size: 15, weight: .bold))
                    Text("仅清理 models.lock.json 中明确列为 deprecated_files 的旧版权重，当前锁定版本不受影响。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                ForEach(files.isEmpty ? ["无待清理旧版文件（将执行全节点幂等核验）"] : files, id: \.self) { item in
                    HStack(spacing: 6) {
                        Image(systemName: "doc.zipper")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text(item)
                            .font(.system(size: 11.5, design: .monospaced))
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(isDark ? 0.08 : 0.045), in: RoundedRectangle(cornerRadius: 8))

            HStack {
                Spacer()
                Button("取消") {
                    store.pendingPruneConfirmation = false
                }
                .keyboardShortcut(.cancelAction)

                Button("确认清理废弃权重", role: .destructive) {
                    Task { await store.confirmAndPruneDeprecatedWeights() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private func leaseReleaseConfirmationSheet(lease: FleetGPUActiveLease, isDark: Bool) -> some View {
        let isOrphan = lease.isExpiredOrOrphan()
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: isOrphan ? "clock.badge.xmark.fill" : "exclamationmark.shield.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(isOrphan ? .teal : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(isOrphan ? "归还已过期的孤儿租约" : "确认手动归还该 GPU 租约？")
                        .font(.system(size: 15, weight: .bold))
                    Text(
                        isOrphan
                            ? "该租约 TTL 已超时，清理后可立即解除节点槽位占用。"
                            : "若调用方仍在推理中，仅在确认调用进程已异常退出时才应手动归还租约。"
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("节点：\(lease.nodeDisplayName ?? lease.nodeId ?? "—")")
                Text("占用任务：\(lease.ownerTask)")
                Text("绑定能力：\(lease.capability ?? lease.serviceId ?? "gpu-exclusive")")
            }
            .font(.system(size: 12, design: .monospaced))
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(isDark ? 0.08 : 0.045), in: RoundedRectangle(cornerRadius: 8))

            HStack {
                Spacer()
                Button("取消") {
                    store.pendingLeaseReleaseTarget = nil
                }
                .keyboardShortcut(.cancelAction)

                Button(isOrphan ? "立即回收孤儿租约" : "确认归还租约") {
                    Task { await store.confirmAndReleaseLease(lease) }
                }
                .buttonStyle(.borderedProminent)
                .tint(isOrphan ? .teal : .orange)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 450)
    }
}

// MARK: - v2.2 Dynamic Elastic Auto-Yield Banner & Capsules (Tab 1 & Tab 4)

struct FleetDynamicYieldBannerView: View {
    @ObservedObject var store: FleetGPUConsoleStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            if let info = store.dynamicYieldBannerSummary(now: context.date) {
                let isDark = colorScheme == .dark
                let accent: Color = isDark ? Color(red: 0.36, green: 0.78, blue: 1.0) : Color(red: 0.08, green: 0.44, blue: 0.86)

                VStack(alignment: .leading, spacing: 9) {
                    HStack(alignment: .top, spacing: 11) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 14.5, weight: .bold))
                            .foregroundStyle(accent)
                            .frame(width: 30, height: 30)
                            .background(accent.opacity(isDark ? 0.20 : 0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 7) {
                                Text(info.headline)
                                    .font(.system(size: 12.5, weight: .bold).monospacedDigit())
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)

                                Spacer(minLength: 6)

                                Text(info.modeBadge)
                                    .font(.system(size: 10.5, weight: .semibold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(accent)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2.5)
                                    .background(accent.opacity(isDark ? 0.20 : 0.11), in: Capsule())
                                    .fixedSize(horizontal: true, vertical: false)

                                Text("预留通道 \(info.reservedLanes)")
                                    .font(.system(size: 10.5, weight: .semibold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.teal)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2.5)
                                    .background(Color.teal.opacity(isDark ? 0.18 : 0.11), in: Capsule())
                                    .fixedSize(horizontal: true, vertical: false)
                            }

                            Text(info.detail)
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if !info.tickets.isEmpty || !info.yieldNodeTitles.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(info.yieldNodeTitles, id: \.self) { nodeTitle in
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                                        .font(.system(size: 9, weight: .bold))
                                    Text("退让卡: \(nodeTitle)")
                                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                }
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.orange.opacity(isDark ? 0.18 : 0.11), in: Capsule())
                            }

                            ForEach(info.tickets.prefix(3)) { ticket in
                                let remText = ticket.liveRemainingSeconds(now: context.date).map { " · \($0)s" } ?? ""
                                let label = ticket.capability.isEmpty ? ticket.serviceId : ticket.capability
                                HStack(spacing: 4) {
                                    Image(systemName: "hourglass")
                                        .font(.system(size: 9, weight: .bold))
                                    Text("等待票据: \(label) · P\(ticket.priority)\(remText)")
                                        .font(.system(size: 10.5, weight: .medium, design: .monospaced).monospacedDigit())
                                }
                                .foregroundStyle(isDark ? .cyan : .blue)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background((isDark ? Color.cyan : Color.blue).opacity(isDark ? 0.16 : 0.09), in: Capsule())
                            }

                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(13)
                .background(
                    FleetConsolePalette.cardFill(isDark: isDark),
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(accent.opacity(isDark ? 0.38 : 0.28), lineWidth: 0.95)
                }
            }
        }
    }
}

// MARK: - Six-State Status Card Component

struct FleetSixStateBannerView: View {
    let state: FleetConsoleSixState
    let onRetryOrWake: (() -> Void)?
    let actionLabel: String?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let tint: Color = switch state {
        case .online: .teal
        case .sleeping: .orange
        case .offline: .secondary
        case .unconfiguredOrStale: .orange
        case .asyncInProgress: isDark ? .cyan : .blue
        case .recoverableError: .red
        }

        HStack(alignment: .center, spacing: 12) {
            if case .asyncInProgress = state {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 24, height: 24)
            } else {
                Image(systemName: state.symbolName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 30, height: 30)
                    .background(tint.opacity(isDark ? 0.18 : 0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 2.5) {
                Text(state.headline)
                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                Text(state.detailText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if let actionLabel, let onRetryOrWake {
                Button(actionLabel, action: onRetryOrWake)
                    .buttonStyle(.borderedProminent)
                    .tint(tint == .secondary ? .blue : tint)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .background(
            FleetConsolePalette.cardFill(isDark: isDark),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(tint.opacity(isDark ? 0.30 : 0.22), lineWidth: 0.85)
        }
    }
}

// MARK: - Tab 1: Nodes Pane (⌘1)

struct FleetConsoleNodesPane: View {
    @ObservedObject var store: FleetGPUConsoleStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(FleetComputeTier.allCases) { tier in
                        let items = store.nodes(in: tier)
                        if !items.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 5) {
                                    Image(systemName: tier.symbolName)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    Text(tier.sectionTitle)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 4)

                                ForEach(items) { node in
                                    nodeListRow(node, isDark: isDark)
                                }
                            }
                        }
                    }
                }
                .padding(14)
            }
            .frame(width: 356)
            .background(isDark ? Color(red: 0.105, green: 0.112, blue: 0.135) : Color(red: 0.946, green: 0.955, blue: 0.972))

            Rectangle()
                .fill(FleetConsolePalette.subtleBorder(isDark: isDark))
                .frame(width: 1)

            if let node = store.selectedNode {
                ScrollView {
                    nodeDetailInspector(node, isDark: isDark)
                        .padding(20)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "server.rack")
                        .font(.system(size: 32))
                        .foregroundStyle(.tertiary)
                    Text("未匹配到符合搜索条件的算力节点")
                        .font(.system(size: 13, weight: .semibold))
                    Text("清空右上角检索词或按 ⌘R 重新探活全舰队节点。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func nodeListRow(_ node: FleetGPUNodeSnapshot, isDark: Bool) -> some View {
        let selected = store.selectedNode?.nodeId == node.nodeId
        let dotColor = FleetConsolePalette.powerColor(node.powerState, isDark: isDark)
        let accent: Color = isDark ? .cyan : .blue

        return Button {
            store.selectedNodeId = node.nodeId
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 8, height: 8)

                    Text(node.displayName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if node.desktopOccupied, node.powerState == .online {
                        HStack(spacing: 3) {
                            Image(systemName: "gamecontroller.fill")
                                .font(.system(size: 8.5, weight: .semibold))
                            Text("桌面/游戏占用避让中")
                                .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                                .lineLimit(1)
                        }
                        .foregroundStyle(isDark ? Color(red: 0.76, green: 0.70, blue: 1.0) : Color.indigo)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.indigo.opacity(isDark ? 0.22 : 0.11), in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(Color.indigo.opacity(isDark ? 0.36 : 0.22), lineWidth: 0.6)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    if let yDir = store.yieldDirective(forNodeId: node.nodeId) {
                        Text(yDir.targetMaxCards == 0 ? "回合礼让" : "缩容退让")
                            .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(Color.orange.opacity(isDark ? 0.20 : 0.12), in: Capsule())
                    }

                    Text(node.tier.badgeLabel)
                        .font(.system(size: 9.5, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(selected ? accent : .secondary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(
                            (selected ? accent : Color.primary).opacity(isDark ? 0.16 : 0.08),
                            in: Capsule()
                        )
                }

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(node.gpuName ?? node.gpuApi.uppercased())
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Text(node.formattedVRAMSummary)
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                if node.effectiveVRAMTotalMiB > 0 {
                    FleetMiniVRAMBar(node: node, height: 5)
                }

                HStack(alignment: .top, spacing: 5) {
                    Text(node.primaryHolderSummary)
                        .font(.system(size: 10))
                        .foregroundStyle(node.hasBusyInference ? accent : .secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if let temp = node.tempC, node.powerState == .online {
                        Text("\(temp)°C")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(temp >= 78 ? .orange : .secondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            .padding(10)
            .background(
                selected
                    ? FleetConsolePalette.cardFill(isDark: isDark)
                    : (isDark ? Color.white.opacity(0.035) : Color.white.opacity(0.65)),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        selected
                            ? accent.opacity(isDark ? 0.48 : 0.34)
                            : FleetConsolePalette.subtleBorder(isDark: isDark),
                        lineWidth: selected ? 1.1 : 0.65
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func nodeDetailInspector(_ node: FleetGPUNodeSnapshot, isDark: Bool) -> some View {
        let state = store.sixState(for: node)
        let canWake = node.powerState == .sleeping && node.wakeable
        let evictable = !node.evictableWarmServices.isEmpty
        let isWaking = store.inFlightActions.contains("wake:\(node.nodeId)")
        let isEvicting = store.inFlightActions.contains("evict:\(node.nodeId)")

        return VStack(alignment: .leading, spacing: 16) {
            // 1. Node Inspector Header & Toolbar
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(FleetConsolePalette.powerColor(node.powerState, isDark: isDark))
                            .frame(width: 10, height: 10)
                        Text(node.displayName)
                            .font(.system(size: 20, weight: .bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Text(node.powerState.label)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                            .foregroundStyle(FleetConsolePalette.powerColor(node.powerState, isDark: isDark))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(
                                FleetConsolePalette.powerColor(node.powerState, isDark: isDark).opacity(isDark ? 0.18 : 0.11),
                                in: Capsule()
                            )
                            .fixedSize(horizontal: true, vertical: false)

                        if node.desktopOccupied, node.powerState == .online {
                            HStack(spacing: 4.5) {
                                Image(systemName: "gamecontroller.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                Text("桌面/游戏占用避让中")
                                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                    .lineLimit(1)
                            }
                            .foregroundStyle(isDark ? Color(red: 0.78, green: 0.73, blue: 1.0) : Color.indigo)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 2.5)
                            .background(Color.indigo.opacity(isDark ? 0.22 : 0.11), in: Capsule())
                            .overlay {
                                Capsule()
                                    .strokeBorder(Color.indigo.opacity(isDark ? 0.38 : 0.24), lineWidth: 0.75)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    Text("\(node.chipSpecSummary ?? node.gpuName ?? node.gpuApi.uppercased()) · 调度优先级 \(node.priority)")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    if node.wakeable {
                        Button {
                            Task { await store.wakeNode(nodeId: node.nodeId) }
                        } label: {
                            Label(isWaking ? "唤醒中…" : "远程唤醒", systemImage: "bolt.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(!canWake || isWaking)
                        .help(canWake ? "发送局域网 WoL 魔术包唤醒 S4 休眠主机" : "节点当前已在线，无需发送唤醒包")
                    }

                    if node.tier == .tier1LanCuda {
                        Button {
                            Task { await store.evictIdleVRAM(nodeId: node.nodeId) }
                        } label: {
                            Label(isEvicting ? "释放中…" : "释放空闲显存", systemImage: "sparkles")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(.teal)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(!evictable || isEvicting)
                        .help(
                            evictable
                                ? "向该节点所有空闲热驻留服务发送礼貌卸载请求"
                                : (node.hasBusyInference ? "存在忙中推理或活跃租约，严禁强行打断" : "当前无可卸载的热驻留服务")
                        )
                    }

                    if !node.host.isEmpty && node.tier != .tier3CloudColab {
                        Button {
                            store.copySSHTarget(for: node)
                        } label: {
                            Label("复制 SSH", systemImage: "doc.on.doc")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)

                        Button {
                            store.openTerminalForNode(node)
                        } label: {
                            Label("打开终端", systemImage: "terminal")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }

            // 1.5 v2.2 Live Cross-Service Dynamic Auto-Yield Banner & v2.3 Desktop Occupancy Callout
            FleetDynamicYieldBannerView(store: store)

            if node.desktopOccupied, node.powerState == .online {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "gamecontroller.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(isDark ? Color(red: 0.78, green: 0.73, blue: 1.0) : Color.indigo)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("桌面/游戏占用避让中 · 防打扰保护已激活")
                            .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                        Text("检测到未注册图形/游戏显存占用达到防打扰阈值（reason: \(node.desktopOccupiedReason ?? "unregistered_vram_busy")），自动选卡已跳过本节点且锁定空闲卸载按钮。")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.indigo.opacity(isDark ? 0.14 : 0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.indigo.opacity(isDark ? 0.32 : 0.18), lineWidth: 0.75)
                }
            }

            // 2. Six-State Banner
            FleetSixStateBannerView(
                state: state,
                onRetryOrWake: canWake
                    ? { Task { await store.wakeNode(nodeId: node.nodeId) } }
                    : (node.powerState == .offline ? { Task { await store.probeSingleNode(nodeId: node.nodeId) } } : nil),
                actionLabel: canWake ? "立即唤醒" : (node.powerState == .offline ? "重新探活" : nil)
            )

            // 3. Hardware & Live Telemetry 4-Tile Strip
            HStack(spacing: 12) {
                telemetryMetricCard(
                    title: node.tier == .tier0Local ? "统一内存容量" : "GPU 显存容量",
                    value: node.formattedVRAMSummary,
                    subtitle: (node.gpuName ?? node.gpuApi.uppercased())
                        .replacingOccurrences(of: "NVIDIA GeForce ", with: ""),
                    symbol: "memorychip.fill",
                    tint: isDark ? .cyan : .blue,
                    isDark: isDark
                )
                telemetryMetricCard(
                    title: "计算核心负载",
                    value: node.gpuUtilizationPercent.map { "GPU \($0)%" }
                        ?? (node.powerState == .online ? (node.hasBusyInference ? "活跃推理" : "空闲 <5%") : "待命"),
                    subtitle: [
                        node.cpuUtilizationPercent.map { "CPU \($0)%" },
                        node.memoryUtilizationPercent.map { "RAM \($0)%" },
                        node.cpuCores.map { "\($0) 核" },
                    ].compactMap { $0 }.joined(separator: " · "),
                    symbol: "gauge.with.dots.needle.67percent",
                    tint: .teal,
                    isDark: isDark
                )
                telemetryMetricCard(
                    title: "核心温度与散热",
                    value: node.tempC.map { "\($0) °C" } ?? (node.powerState == .sleeping ? "S4 休眠" : "—"),
                    subtitle: (node.tempC ?? 0) >= 78 ? "高负载温控关注" : "散热区间健康",
                    symbol: "thermometer.medium",
                    tint: (node.tempC ?? 0) >= 78 ? .orange : .mint,
                    isDark: isDark
                )
                telemetryMetricCard(
                    title: "分层职责边界",
                    value: node.tier.badgeLabel,
                    subtitle: node.tier == .tier1LanCuda ? "180s 自释 · 45m 空闲 S4" : "薄适配器 · 按需弹性",
                    symbol: node.tier.symbolName,
                    tint: .indigo,
                    isDark: isDark
                )
            }

            // 4. Per-AI-Service Segmented VRAM Attribution Bar
            if node.effectiveVRAMTotalMiB > 0 {
                segmentedVRAMCard(node, isDark: isDark)
            }

            // 5. Resident AI Services & Active Leases on Node
            HStack(alignment: .top, spacing: 14) {
                residentServicesCard(node, isDark: isDark)
                    .frame(maxWidth: .infinity)

                nodeActiveLeasesCard(node, isDark: isDark)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func telemetryMetricCard(
        title: String,
        value: String,
        subtitle: String,
        symbol: String,
        tint: Color,
        isDark: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 16.5, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(subtitle.isEmpty ? "实时遥测就绪" : subtitle)
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            FleetConsolePalette.cardFill(isDark: isDark),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(FleetConsolePalette.subtleBorder(isDark: isDark), lineWidth: 0.75)
        }
    }

    private func segmentedVRAMCard(_ node: FleetGPUNodeSnapshot, isDark: Bool) -> some View {
        let segments = node.vramSegments
        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                Label("按 AI 服务分段的显存归属条", systemImage: "chart.bar.xaxis")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("已用 \(node.vramUsedMiB) MiB / 总计 \(node.effectiveVRAMTotalMiB) MiB")
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(segments) { seg in
                        if seg.mib > 0 {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(seg.category.color(isDark: isDark))
                                .frame(width: max(4, (geo.size.width - CGFloat(max(0, segments.count - 1) * 2)) * CGFloat(seg.fraction)))
                        }
                    }
                }
            }
            .frame(height: 14)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            HStack(spacing: 14) {
                ForEach(segments) { seg in
                    HStack(spacing: 5) {
                        Circle()
                            .fill(seg.category.color(isDark: isDark))
                            .frame(width: 8, height: 8)
                        Text(seg.category.label)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.1f GiB", Double(seg.mib) / 1024.0))
                            .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.primary)
                    }
                }
                Spacer()
            }
        }
        .padding(14)
        .background(
            FleetConsolePalette.cardFill(isDark: isDark),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(FleetConsolePalette.subtleBorder(isDark: isDark), lineWidth: 0.75)
        }
    }

    private func residentServicesCard(_ node: FleetGPUNodeSnapshot, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("驻留 AI 服务与端口", systemImage: "cpu")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(node.services.count) 项注册")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if node.services.isEmpty {
                Text(node.tier.boundaryDescription)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                ForEach(node.services) { svc in
                    let stColor = FleetConsolePalette.serviceStateColor(svc.state, isDark: isDark)
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(svc.displayTitle)
                                    .font(.system(size: 12, weight: .semibold))
                                Text(verbatim: ":\(svc.port)")
                                    .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            Text(svc.activeModel ?? "当前未驻留模型权重")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 6)

                        Text(svc.vramUsedMiB > 0 ? "\(svc.vramUsedMiB) MiB" : "")
                            .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 84, alignment: .trailing)

                        let badgeText: String = {
                            if svc.state == .warmIdle, let rem = svc.idleTTLRemainingSec {
                                return "热驻留 · \(rem)s"
                            }
                            return svc.state.badgeTitle
                        }()
                        Text(badgeText)
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(stColor)
                            .frame(minWidth: 94, alignment: .center)
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 2.5)
                            .background(stColor.opacity(isDark ? 0.18 : 0.11), in: Capsule())
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        isDark ? Color.white.opacity(0.04) : Color(red: 0.962, green: 0.970, blue: 0.985),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                }
            }
        }
        .padding(14)
        .background(
            FleetConsolePalette.cardFill(isDark: isDark),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(FleetConsolePalette.subtleBorder(isDark: isDark), lineWidth: 0.75)
        }
    }

    private func nodeActiveLeasesCard(_ node: FleetGPUNodeSnapshot, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("当前显存独占租约", systemImage: "lock.shield")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(node.activeLeases.count) 条记录")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if node.activeLeases.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("当前无活跃 GPU 独占租约")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("所有业务通过 opl-fleet cap acquire 申请租约后将在此实时展示剩余 TTL 倒计时。")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 8)
            } else {
                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                    VStack(spacing: 7) {
                        ForEach(node.activeLeases) { lease in
                            let rem = lease.liveRemainingSeconds(now: context.date)
                            let expired = rem <= 0
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(lease.ownerTask)
                                        .font(.system(size: 12, weight: .semibold))
                                        .lineLimit(1)
                                    Text("\(lease.capability ?? lease.serviceId ?? "gpu") · 优先级 \(lease.priority)")
                                        .font(.system(size: 10.5).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(expired ? "已过期 (\(abs(rem))s)" : "剩余 \(rem)s")
                                    .font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(expired ? .orange : (isDark ? .cyan : .blue))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        (expired ? Color.orange : (isDark ? Color.cyan : Color.blue)).opacity(isDark ? 0.18 : 0.11),
                                        in: Capsule()
                                    )
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                isDark ? Color.white.opacity(0.04) : Color(red: 0.962, green: 0.970, blue: 0.985),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(
            FleetConsolePalette.cardFill(isDark: isDark),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(FleetConsolePalette.subtleBorder(isDark: isDark), lineWidth: 0.75)
        }
    }
}

// MARK: - Tab 2: AI Services & Logical Capabilities Pane (⌘2)

struct FleetConsoleServicesPane: View {
    @ObservedObject var store: FleetGPUConsoleStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let items = store.capabilityMatrixItems

        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    Text("逻辑能力别名（Capabilities）")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)

                    ForEach(items) { item in
                        capabilityListRow(item, isDark: isDark)
                    }
                }
                .padding(14)
            }
            .frame(width: 310)
            .background(isDark ? Color(red: 0.105, green: 0.112, blue: 0.135) : Color(red: 0.946, green: 0.955, blue: 0.972))

            Rectangle()
                .fill(FleetConsolePalette.subtleBorder(isDark: isDark))
                .frame(width: 1)

            if let cap = store.selectedCapability {
                ScrollView {
                    capabilityDetailMatrix(cap, isDark: isDark)
                        .padding(20)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "cpu")
                        .font(.system(size: 30))
                        .foregroundStyle(.tertiary)
                    Text("未找到匹配的逻辑 AI 能力")
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func capabilityListRow(_ item: FleetCapabilityMatrixItem, isDark: Bool) -> some View {
        let selected = store.selectedCapability?.capabilityId == item.capabilityId
        let stColor = FleetConsolePalette.serviceStateColor(item.aggregateStatus, isDark: isDark)
        let accent: Color = isDark ? .cyan : .blue

        return Button {
            store.selectedCapabilityId = item.capabilityId
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Image(systemName: item.symbolName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(selected ? accent : .secondary)
                        .frame(width: 18)

                    Text(item.capabilityId)
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Text(item.aggregateStatus.badgeTitle)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(stColor)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(stColor.opacity(isDark ? 0.18 : 0.11), in: Capsule())
                }

                HStack(spacing: 6) {
                    Text(item.title)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("≥ \(item.spec.minVramGB) GiB")
                        .font(.system(size: 10.5, weight: .medium, design: .rounded).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(10)
            .background(
                selected
                    ? FleetConsolePalette.cardFill(isDark: isDark)
                    : (isDark ? Color.white.opacity(0.035) : Color.white.opacity(0.65)),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        selected
                            ? accent.opacity(isDark ? 0.48 : 0.34)
                            : FleetConsolePalette.subtleBorder(isDark: isDark),
                        lineWidth: selected ? 1.1 : 0.65
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func capabilityDetailMatrix(_ item: FleetCapabilityMatrixItem, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header Contract Card
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: item.symbolName)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(isDark ? .cyan : .blue)
                        .frame(width: 36, height: 36)
                        .background((isDark ? Color.cyan : Color.blue).opacity(isDark ? 0.18 : 0.11), in: RoundedRectangle(cornerRadius: 9))

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(item.title)
                                .font(.system(size: 18, weight: .bold))
                            Text(item.capabilityId)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(isDark ? 0.08 : 0.05), in: Capsule())
                        }
                        Text("底层服务：\(item.spec.serviceId) · 最低显存要求 \(item.spec.minVramGB) GiB · 默认模型 \(item.spec.defaultModelRef ?? "动态绑定")")
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if !item.spec.allowCloudFallback {
                        HStack(spacing: 4) {
                            Image(systemName: "lock.shield.fill")
                                .font(.system(size: 11, weight: .semibold))
                            Text("私有算力限定 · 零云端回落")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(.teal)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.teal.opacity(isDark ? 0.16 : 0.10), in: Capsule())
                    }
                }

                HStack(spacing: 8) {
                    contractTag("允许层级: " + item.spec.allowedTiers.joined(separator: " → ").uppercased(), isDark: isDark)
                    if let profile = item.spec.paramsProfile {
                        contractTag("参数预设: \(profile)", isDark: isDark)
                    }
                    contractTag("热模亲和加分: warm_hit +300", isDark: isDark)
                }
            }
            .padding(16)
            .background(
                FleetConsolePalette.cardFill(isDark: isDark),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(FleetConsolePalette.subtleBorder(isDark: isDark), lineWidth: 0.75)
            }

            Text("部署节点矩阵与安全操作")
                .font(.system(size: 13.5, weight: .bold))

            ForEach(item.deployments) { cell in
                deploymentMatrixCard(cell, isDark: isDark)
            }
        }
    }

    private func contractTag(_ text: String, isDark: Bool) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium, design: .monospaced).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                isDark ? Color.white.opacity(0.06) : Color(red: 0.945, green: 0.956, blue: 0.975),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
    }

    private func deploymentMatrixCard(_ cell: FleetCapabilityDeploymentCell, isDark: Bool) -> some View {
        let svc = cell.service
        let stColor = FleetConsolePalette.serviceStateColor(svc.state, isDark: isDark)
        let isProbing = store.inFlightActions.contains("probe:\(cell.nodeId)")
        let isEvicting = store.inFlightActions.contains("evict:\(cell.nodeId)")

        let capsuleText: String = {
            if cell.powerState == .sleeping { return "节点 S4 休眠" }
            if cell.powerState == .offline { return "节点离线" }
            if svc.state == .warmIdle, let rem = svc.idleTTLRemainingSec {
                return "热驻留 · 剩余 \(rem)s"
            }
            return svc.state.badgeTitle
        }()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Circle()
                    .fill(FleetConsolePalette.powerColor(cell.powerState, isDark: isDark))
                    .frame(width: 9, height: 9)

                Text(cell.nodeDisplayName)
                    .font(.system(size: 14, weight: .bold))

                Text(capsuleText)
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(cell.powerState == .online ? stColor : .orange)
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 3)
                    .background(
                        (cell.powerState == .online ? stColor : Color.orange).opacity(isDark ? 0.18 : 0.11),
                        in: Capsule()
                    )

                if svc.vramUsedMiB > 0 {
                    Text("\(svc.vramUsedMiB) MiB")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    Task { await store.probeSingleNode(nodeId: cell.nodeId) }
                } label: {
                    Label(isProbing ? "探活中…" : "探活测试", systemImage: "waveform.path.ecg")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isProbing)

                if cell.canPoliteEvict && !isEvicting {
                    Button {
                        Task { await store.evictIdleVRAM(nodeId: cell.nodeId, serviceTitle: "\(cell.nodeDisplayName) · \(svc.displayTitle)") }
                    } label: {
                        Label("礼貌卸载", systemImage: "arrow.down.doc")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.teal)
                    .controlSize(.small)
                    .help(cell.evictTooltip)
                } else {
                    Button {
                        // Guarded no-op while disabled
                    } label: {
                        Label(isEvicting ? "卸载中…" : "礼貌卸载", systemImage: "arrow.down.doc")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(true)
                    .help(cell.evictTooltip)
                }
            }

            HStack(spacing: 14) {
                HStack(spacing: 5) {
                    Text("绑定端点:")
                        .foregroundStyle(.tertiary)
                    Text(svc.endpoint.isEmpty ? "—" : svc.endpoint)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if !svc.endpoint.isEmpty && svc.endpoint != "—" {
                        Button {
                            store.copyEndpoint(svc.endpoint)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("复制端点地址")
                    }
                }

                if let lease = cell.activeLease {
                    Text("租约归属: \(lease.ownerTask) (剩余 \(lease.ttlRemainingSeconds)s)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(isDark ? .cyan : .blue)
                } else {
                    Text("租约归属: 当前无独占租约")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                if !cell.canPoliteEvict {
                    Text(cell.evictTooltip)
                        .font(.system(size: 10.5))
                        .foregroundStyle(svc.state == .busy ? .orange : .secondary)
                        .lineLimit(1)
                }
            }
            .font(.system(size: 11))
        }
        .padding(14)
        .background(
            FleetConsolePalette.cardFill(isDark: isDark),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(FleetConsolePalette.subtleBorder(isDark: isDark), lineWidth: 0.75)
        }
    }
}

// MARK: - Tab 3: Models & Runtime Versions Pane (⌘3)

struct FleetConsoleModelsPane: View {
    @ObservedObject var store: FleetGPUConsoleStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let rows = store.filteredModelRows
        let prunableCount = store.totalPrunableDeprecatedFiles.count
        let hasDrift = store.modelRows.contains(where: \.hasDrift)
        let isSyncing = store.inFlightActions.contains("models:sync-apply")
        let isCheckingUp = store.inFlightActions.contains("models:upstream")

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // 1. Runtime Version Baseline Strip
                HStack(spacing: 10) {
                    baselinePill(title: "ComfyUI 基线", value: store.runtimeBaseline.comfyUIVersion, symbol: "sparkles", isDark: isDark)
                    baselinePill(title: "PyTorch / CUDA", value: store.runtimeBaseline.pytorchVersion, symbol: "bolt.horizontal.fill", isDark: isDark)
                    baselinePill(title: "L1 空闲自释插件", value: store.runtimeBaseline.idleUnloadPluginSummary, symbol: "timer", isDark: isDark)
                    baselinePill(title: "Immich ML 容器基线", value: store.runtimeBaseline.immichBaselineSummary, symbol: "photo.stack", isDark: isDark)
                }

                // 2. Declarative Sync & Read-Only Radar Toolbar Card
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("声明式模型锁矩阵（models.lock.json）")
                            .font(.system(size: 14, weight: .bold))
                        Text("优先从局域网对端节点或 NAS 缓存同步缺失文件并校验精确字节与 SHA-256；上游更新雷达仅输出人工审阅摘要。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 10)

                    Button {
                        Task { await store.syncMissingModels() }
                    } label: {
                        Label(isSyncing ? "同步中…" : "同步缺失节点", systemImage: "arrow.triangle.2.circlepath.doc.on.clipboard")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(hasDrift ? .orange : .blue)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isSyncing)

                    Button {
                        store.pendingPruneConfirmation = true
                    } label: {
                        Label(
                            prunableCount > 0 ? "清理废弃权重 (\(prunableCount))" : "清理废弃权重",
                            systemImage: "trash"
                        )
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(store.inFlightActions.contains("models:prune"))

                    Button {
                        Task { await store.refreshModelsAndRuns(checkUpstream: true) }
                    } label: {
                        Label(isCheckingUp ? "探测上游…" : "检查上游更新", systemImage: "dot.radiowaves.left.and.right")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isCheckingUp)
                }
                .padding(14)
                .background(
                    FleetConsolePalette.cardFill(isDark: isDark),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(FleetConsolePalette.subtleBorder(isDark: isDark), lineWidth: 0.75)
                }

                // 3. Matrix Rows
                if rows.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "shippingbox")
                            .font(.system(size: 28))
                            .foregroundStyle(.tertiary)
                        Text("暂无匹配的锁定模型记录")
                            .font(.system(size: 13, weight: .semibold))
                        Text("点击右上角「强制刷新 ⌘R」加载 models.lock.json 与全节点对齐态。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                } else {
                    VStack(spacing: 10) {
                        ForEach(rows) { row in
                            modelMatrixRowCard(row, isDark: isDark)
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    private func baselinePill(title: String, value: String, symbol: String, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4.5) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.teal)
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            FleetConsolePalette.cardFill(isDark: isDark),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(FleetConsolePalette.subtleBorder(isDark: isDark), lineWidth: 0.7)
        }
    }

    private func modelMatrixRowCard(_ row: FleetModelAlignmentRow, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        ForEach(row.capabilities.isEmpty ? [row.serviceId] : row.capabilities, id: \.self) { cap in
                            Text(cap)
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(isDark ? .cyan : .blue)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background((isDark ? Color.cyan : Color.blue).opacity(isDark ? 0.18 : 0.10), in: Capsule())
                        }

                        Text(row.modelRef)
                            .font(.system(size: 13.5, weight: .bold))

                        Text("v\(row.lockedVersion)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Text("\(row.runtimeSummary) · \(row.fileCount) 个权重文件 · \(row.formattedTotalSize)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if row.upstreamUpdateAvailable {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .bold))
                        Text("上游新版本 \(row.upstreamAvailableVersion ?? "待审阅") · 仅人工拍板")
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    }
                    .foregroundStyle(.purple)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(Color.purple.opacity(isDark ? 0.20 : 0.11), in: Capsule())
                } else {
                    Text("锁定基线稳定")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(isDark ? 0.06 : 0.04), in: Capsule())
                }
            }

            if !row.nodeStates.isEmpty {
                HStack(spacing: 8) {
                    ForEach(row.nodeStates) { ns in
                        let tint = alignmentColor(ns.status, isDark: isDark)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(tint)
                                .frame(width: 6.5, height: 6.5)
                            Text(ns.nodeDisplayName)
                                .font(.system(size: 11, weight: .semibold))
                            Text("· \(ns.status.label)")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(tint)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            tint == .secondary
                                ? (isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.045))
                                : tint.opacity(isDark ? 0.16 : 0.10),
                            in: Capsule()
                        )
                    }
                    Spacer()
                }
            }
        }
        .padding(14)
        .background(
            FleetConsolePalette.cardFill(isDark: isDark),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    row.hasDrift
                        ? Color.orange.opacity(0.38)
                        : FleetConsolePalette.subtleBorder(isDark: isDark),
                    lineWidth: row.hasDrift ? 1.0 : 0.75
                )
        }
    }

    private func alignmentColor(_ state: FleetNodeModelAlignmentState, isDark: Bool) -> Color {
        switch state {
        case .aligned: return .teal
        case .drifted: return .orange
        case .prunableLegacy: return isDark ? .purple : .indigo
        case .sleepingPending, .unreachable: return .secondary
        }
    }
}

// MARK: - Tab 4: Activity & Leases Pane (⌘4)

struct FleetConsoleActivityPane: View {
    @ObservedObject var store: FleetGPUConsoleStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let leases = store.allActiveLeases
        let runs = store.filteredRuns

        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // 0. v2.2 Live Cross-Service Dynamic Auto-Yield Banner
                FleetDynamicYieldBannerView(store: store)

                // 1. Top Live Active GPU Leases Table
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        Label("实时活跃显存租约（Active GPU Leases）", systemImage: "lock.rectangle.stack.fill")
                            .font(.system(size: 14, weight: .bold))
                        Spacer()
                        Text("\(leases.count) 条租约")
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    if leases.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(.teal)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("当前全舰队无独占显存租约")
                                    .font(.system(size: 12.5, weight: .semibold))
                                Text("共享 CUDA 池处于空闲待命或 180s 粘性热驻留状态，新请求可毫秒级零排队获取算力。")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(12)
                        .background(
                            isDark ? Color.white.opacity(0.04) : Color(red: 0.960, green: 0.972, blue: 0.986),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                        )
                    } else {
                        TimelineView(.periodic(from: .now, by: 1.0)) { context in
                            VStack(spacing: 6) {
                                leaseTableHeader
                                ForEach(leases) { lease in
                                    leaseTableRow(lease, now: context.date, isDark: isDark)
                                }
                            }
                        }
                    }
                }
                .padding(16)
                .background(
                    FleetConsolePalette.cardFill(isDark: isDark),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(FleetConsolePalette.subtleBorder(isDark: isDark), lineWidth: 0.75)
                }

                // 2. Bottom Recent Dispatch Stream (`opl-fleet-core runs`)
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Label("最近调度与仲裁流水（opl-fleet-core runs）", systemImage: "list.bullet.rectangle.portrait.fill")
                            .font(.system(size: 14, weight: .bold))

                        Spacer()

                        HStack(spacing: 4) {
                            ForEach(FleetGPUConsoleStore.ActivityQuickFilter.allCases) { filter in
                                let selected = store.activityFilter == filter
                                Button {
                                    store.activityFilter = filter
                                } label: {
                                    Text(filter.title)
                                        .font(.system(size: 11, weight: selected ? .semibold : .medium))
                                        .foregroundStyle(selected ? (isDark ? .cyan : .blue) : .secondary)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(
                                            selected
                                                ? (isDark ? Color.cyan : Color.blue).opacity(isDark ? 0.20 : 0.12)
                                                : Color.clear,
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(3)
                        .background(
                            isDark ? Color.white.opacity(0.06) : Color(red: 0.935, green: 0.946, blue: 0.966),
                            in: Capsule()
                        )
                    }

                    if runs.isEmpty {
                        VStack(spacing: 6) {
                            Text("没有符合当前筛选条件的历史调度流水")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text("支持通过右上角搜索框 (⌘F) 按节点名、逻辑能力、热模命中或状态关键词即时检索。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    } else {
                        VStack(spacing: 7) {
                            ForEach(runs) { rec in
                                dispatchRunRow(rec, isDark: isDark)
                            }
                        }
                    }
                }
                .padding(16)
                .background(
                    FleetConsolePalette.cardFill(isDark: isDark),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(FleetConsolePalette.subtleBorder(isDark: isDark), lineWidth: 0.75)
                }
            }
            .padding(20)
        }
    }

    private var leaseTableHeader: some View {
        HStack(spacing: 10) {
            Text("节点").frame(width: 145, alignment: .leading)
            Text("占用方 / 任务").frame(maxWidth: .infinity, alignment: .leading)
            Text("能力与互斥锁").frame(width: 165, alignment: .leading)
            Text("优先级").frame(width: 56, alignment: .trailing)
            Text("已占时长").frame(width: 72, alignment: .trailing)
            Text("剩余 TTL").frame(width: 88, alignment: .trailing)
            Text("操作").frame(width: 116, alignment: .trailing)
        }
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 10)
    }

    private func leaseTableRow(_ lease: FleetGPUActiveLease, now: Date, isDark: Bool) -> some View {
        let rem = lease.liveRemainingSeconds(now: now)
        let elapsed = lease.liveElapsedSeconds(now: now)
        let isOrphan = rem <= 0

        return HStack(spacing: 10) {
            Text(lease.nodeDisplayName ?? lease.nodeId ?? "—")
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
                .frame(width: 145, alignment: .leading)

            Text(lease.ownerTask)
                .font(.system(size: 11.5, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4.5) {
                Text(lease.capability ?? lease.serviceId ?? "gpu")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                if let nid = lease.nodeId, store.yieldDirective(forNodeId: nid) != nil {
                    Text("退让中")
                        .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(isDark ? 0.20 : 0.12), in: Capsule())
                }
                if !lease.exclusiveTags.isEmpty {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(width: 165, alignment: .leading)

            Text("\(lease.priority)")
                .font(.system(size: 11.5, weight: .medium, design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .trailing)

            Text(elapsed.map { "\($0)s" } ?? "—")
                .font(.system(size: 11.5, design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .trailing)

            Text(isOrphan ? "过期 \(abs(rem))s" : "\(rem)s")
                .font(.system(size: 11.5, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(isOrphan ? .orange : .teal)
                .frame(width: 88, alignment: .trailing)

            HStack {
                Spacer(minLength: 0)
                Button(isOrphan ? "回收孤儿" : "手动归还") {
                    store.pendingLeaseReleaseTarget = lease
                }
                .buttonStyle(.bordered)
                .tint(isOrphan ? .orange : .secondary)
                .controlSize(.mini)
                .fixedSize(horizontal: true, vertical: false)
            }
            .frame(width: 116, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            isOrphan
                ? Color.orange.opacity(isDark ? 0.10 : 0.07)
                : (isDark ? Color.white.opacity(0.04) : Color(red: 0.962, green: 0.970, blue: 0.985)),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }

    private func dispatchRunRow(_ rec: FleetCoreRunRecord, isDark: Bool) -> some View {
        let tag = rec.schedulingTag
        let tagColor: Color = switch tag {
        case .warmHit: .teal
        case .cooperativeEvict: isDark ? .cyan : .blue
        case .wolWake: .orange
        case .directDispatch: .secondary
        }
        let isFailure = rec.timedOut || rec.status == "failed" || ((rec.exitCode ?? 0) != 0)

        return HStack(spacing: 10) {
            HStack(spacing: 4) {
                Image(systemName: tag.symbolName)
                    .font(.system(size: 10, weight: .bold))
                Text(tag.badgeTitle)
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            }
            .foregroundStyle(tagColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                tagColor == .secondary
                    ? (isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.045))
                    : tagColor.opacity(isDark ? 0.18 : 0.11),
                in: Capsule()
            )
            .frame(width: 122, alignment: .leading)

            Text(rec.executedOn)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
                .frame(width: 138, alignment: .leading)

            VStack(alignment: .leading, spacing: 1.5) {
                Text(rec.commandSummary)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    if let carrier = rec.originCarrier, !carrier.isEmpty {
                        Text("来源: \(carrier)")
                    }
                    if let cap = rec.capability, !cap.isEmpty {
                        Text("· 能力: \(cap)")
                    }
                    if let evicted = rec.evictedServices, !evicted.isEmpty {
                        Text("· 已清场: \(evicted.joined(separator: ", "))")
                    }
                }
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(rec.formattedLatency)
                .font(.system(size: 11.5, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 78, alignment: .trailing)

            Text(rec.terminalStateLabel)
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(isFailure ? .red : .teal)
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background((isFailure ? Color.red : Color.teal).opacity(isDark ? 0.18 : 0.10), in: Capsule())
                .frame(width: 82, alignment: .trailing)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(
            isDark ? Color.white.opacity(0.038) : Color(red: 0.964, green: 0.972, blue: 0.986),
            in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
        )
    }
}
#endif
