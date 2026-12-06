import CodexModelCore
import SwiftUI

struct GatewayDiagnosticLogsView: View {
    let entries: [GatewayDiagnosticLogEntry]
    var onRefresh: (() -> Void)? = nil
    @State private var searchText = ""

    private var filteredEntries: [GatewayDiagnosticLogEntry] {
        guard !searchText.isEmpty else { return entries }
        return entries.filter {
            $0.category.localizedCaseInsensitiveContains(searchText)
                || $0.message.localizedCaseInsensitiveContains(searchText)
                || $0.level.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        Group {
            if filteredEntries.isEmpty {
                ContentUnavailableView(
                    searchText.isEmpty ? "尚无网关与分发记录" : "未找到匹配的日志",
                    systemImage: "doc.text.below.ecg",
                    description: Text(
                        searchText.isEmpty
                            ? "执行登录、模型探测、Agent 配置分发或回滚后，自动脱敏的操作记录将显示在此处。"
                            : "请尝试更换筛选关键词。"
                    )
                )
            } else {
                Table(filteredEntries) {
                    TableColumn("级别") { entry in
                        StatusBadge(
                            title: levelTitle(for: entry.level),
                            color: color(for: entry.level)
                        )
                    }
                    .width(min: 68, ideal: 78, max: 90)

                    TableColumn("模块") { entry in
                        Text(entry.category)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 95, ideal: 120, max: 150)

                    TableColumn("详情（自动脱敏）") { entry in
                        Text(entry.message)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                    .width(min: 280, ideal: 460)

                    TableColumn("时间") { entry in
                        Text(AppFormatters.timestamp.string(from: entry.timestamp))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 135, ideal: 155, max: 175)
                }
            }
        }
        .searchable(text: $searchText, placement: .toolbar, prompt: "筛选网关日志")
        .navigationTitle("网关与分发日志")
        .navigationSubtitle("全部日志已自动对 sk-* 密钥与会话令牌执行脱敏保护")
        .toolbar {
            if let onRefresh {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: onRefresh) {
                        Label("刷新日志", systemImage: "arrow.clockwise")
                    }
                    .help("重新加载本机网关与分发诊断日志")
                }
            }
        }
    }

    private func levelTitle(for level: String) -> String {
        switch level {
        case "error": return "错误"
        case "warning": return "警告"
        default: return "正常"
        }
    }

    private func color(for level: String) -> Color {
        switch level {
        case "error": return .red
        case "warning": return .orange
        default: return .green
        }
    }
}
