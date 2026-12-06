import SwiftUI

struct OverviewView: View {
    @ObservedObject var store: CatalogStore

    var body: some View {
        Form {
            Section("模型统计") {
                LabeledContent("OpenAI 官方模型") {
                    Text("\(store.snapshot.officialModels.count)")
                        .monospacedDigit()
                }
                LabeledContent("本机自定义模型") {
                    Text("\(store.snapshot.customModels.count)")
                        .monospacedDigit()
                }
                LabeledContent("当前合并总数") {
                    Text("\(store.snapshot.models.count)")
                        .monospacedDigit()
                }
                LabeledContent("累计自动同步") {
                    Text(store.snapshot.scheduler.runs.map { "\($0) 次" } ?? "未知")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            Section("自动同步任务") {
                LabeledContent("LaunchAgent 状态") {
                    StatusBadge(
                        title: store.snapshot.scheduler.isHealthy ? "运行正常" : "需要检查",
                        color: store.snapshot.scheduler.isHealthy ? .green : .orange
                    )
                }
                LabeledContent("最后执行", value: lastRunText)
                LabeledContent("最近结果", value: statusTitle(store.snapshot.latestRecord?.status))
                LabeledContent("退出码", value: store.snapshot.scheduler.lastExitCode.map(String.init) ?? "未知")
                LabeledContent("Codex 版本", value: store.snapshot.latestRecord?.appVersion ?? "未知")
                LabeledContent("执行周期", value: intervalText)
                LabeledContent("错误日志") {
                    Text(
                        store.snapshot.scheduler.errorLogBytes == 0
                            ? "0 bytes"
                            : "\(store.snapshot.scheduler.errorLogBytes) bytes"
                    )
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
            }

            Section("最近执行记录") {
                if store.snapshot.records.isEmpty {
                    Text("尚无同步记录")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.snapshot.records.prefix(5)) { record in
                        SyncRecordRow(record: record)
                    }
                }
            }

            Section("本机文件位置") {
                if let paths = store.paths {
                    fileLocationRow(title: "自定义模型源", url: paths.customSource)
                    fileLocationRow(title: "合并模型目录", url: paths.mergedCatalog)
                    fileLocationRow(title: "同步记录日志", url: paths.syncLog)
                    fileLocationRow(title: "应用本机配置", url: store.configurationURL)
                } else {
                    LabeledContent("配置文件路径") {
                        Text(store.configurationURL.path)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("目录概览")
        .navigationSubtitle(store.snapshot.latestRecord?.appVersion ?? "等待首次同步")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await store.refresh() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .help("重新读取本地模型目录与任务状态")
                .disabled(store.isRefreshing)

                Button {
                    Task { await store.syncNow() }
                } label: {
                    if store.isSyncing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("立即同步", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
                    }
                }
                .buttonStyle(.borderedProminent)
                .help("立即运行 Codex 模型目录合并同步")
                .disabled(store.isSyncing || !store.isConfigured)
            }
        }
    }

    @ViewBuilder
    private func fileLocationRow(title: String, url: URL) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Text(url.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                Button {
                    store.reveal(url)
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                }
                .buttonStyle(.borderless)
                .help("在访达中显示")
            }
        }
    }

    private var lastRunText: String {
        guard let date = store.snapshot.lastRunAt else { return "未知" }
        let prefix = store.snapshot.lastRunIsExact ? "" : "约 "
        return prefix + AppFormatters.timestamp.string(from: date)
    }

    private var intervalText: String {
        guard let seconds = store.snapshot.scheduler.intervalSeconds else { return "未知" }
        return seconds == 86_400 ? "每天" : "\(seconds) 秒"
    }

    private func statusTitle(_ status: String?) -> String {
        switch status {
        case "updated": return "有改动"
        case "no_change": return "无改动"
        case "busy": return "任务正忙"
        case .none: return "未知"
        default: return status ?? "未知"
        }
    }
}

struct SyncRecordRow: View {
    let record: SyncRecord

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(record.changed ? Color.accentColor : Color.green)
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 2) {
                Text(record.changed ? "模型目录已更新" : "目录无改动")
                    .fontWeight(.medium)
                Text(record.appVersion)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(record.recordedAt.map(AppFormatters.timestamp.string) ?? "历史记录")
                    .font(.callout.monospacedDigit())
                Text("\(record.bundledCount) 官方 + \(record.customCount) 自定义")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
