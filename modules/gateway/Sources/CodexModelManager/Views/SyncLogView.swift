import SwiftUI

struct SyncLogView: View {
    let records: [SyncRecord]
    var isSyncing: Bool = false
    var isConfigured: Bool = true
    var onSyncNow: (() -> Void)? = nil

    @State private var selection: SyncRecord.ID?
    @AppStorage("showSyncLogInspector") private var showInspector = true

    private var selectedRecord: SyncRecord? {
        guard let selection else { return records.first }
        return records.first { $0.id == selection }
    }

    var body: some View {
        Group {
            if records.isEmpty {
                ContentUnavailableView(
                    "尚无目录同步日志",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("执行自动同步或手动同步后，每次合并结果与备份记录将显示在此处。")
                )
            } else {
                List(records, selection: $selection) { record in
                    SyncRecordRow(record: record)
                        .tag(record.id)
                }
            }
        }
        .inspector(isPresented: $showInspector) {
            LogDetailView(record: selectedRecord)
                .inspectorColumnWidth(min: 270, ideal: 310, max: 360)
        }
        .navigationTitle("目录同步日志")
        .navigationSubtitle("Codex 模型目录历次合并状态、版本与备份记录")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if let onSyncNow {
                    Button(action: onSyncNow) {
                        if isSyncing {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("立即同步", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
                        }
                    }
                    .help("立即运行 Codex 模型目录同步")
                    .disabled(isSyncing || !isConfigured)
                }

                Button {
                    showInspector.toggle()
                } label: {
                    Label("检查器", systemImage: "sidebar.trailing")
                }
                .help(showInspector ? "隐藏日志详情检查器" : "显示日志详情检查器")
            }
        }
    }
}

private struct LogDetailView: View {
    let record: SyncRecord?

    var body: some View {
        if let record {
            Form {
                Section("执行摘要") {
                    LabeledContent("同步结果") {
                        StatusBadge(
                            title: record.changed ? "目录已更新" : "无改动",
                            color: record.changed ? Color.accentColor : .green
                        )
                    }
                    LabeledContent("记录时间", value: record.recordedAt.map(AppFormatters.timestamp.string) ?? "未记录")
                    LabeledContent("原始状态", value: record.status)
                    LabeledContent("Codex 版本", value: record.appVersion)
                }

                Section("模型计数与校验") {
                    LabeledContent("官方模型") {
                        Text("\(record.bundledCount)").monospacedDigit()
                    }
                    LabeledContent("自定义模型") {
                        Text("\(record.customCount)").monospacedDigit()
                    }
                    LabeledContent("合并总计") {
                        Text("\(record.totalCount)").monospacedDigit()
                    }
                    LabeledContent("哈希一致", value: record.hashesMatch ? "是" : "否")
                }

                if let backupPath = record.backupPath {
                    Section("自动备份路径") {
                        Text(backupPath)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)
        } else {
            ContentUnavailableView("选择一条同步记录", systemImage: "clock.arrow.circlepath")
        }
    }
}
