import CodexModelCore
import SwiftUI

struct ModelListView: View {
    @ObservedObject var store: CatalogStore
    let title: String
    let subtitle: String
    let models: [CatalogModel]
    var addAction: (() -> Void)?

    @State private var searchText = ""
    @State private var selection: CatalogModel.ID?
    @State private var modelToDelete: CatalogModel?
    @AppStorage("showModelInspector") private var showInspector = true

    private var filteredModels: [CatalogModel] {
        guard !searchText.isEmpty else { return models }
        return models.filter {
            $0.slug.localizedCaseInsensitiveContains(searchText)
                || $0.displayName.localizedCaseInsensitiveContains(searchText)
                || $0.description.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var selectedModel: CatalogModel? {
        guard let selection else { return filteredModels.first }
        return filteredModels.first { $0.id == selection }
    }

    var body: some View {
        Group {
            if filteredModels.isEmpty {
                ContentUnavailableView(
                    searchText.isEmpty ? "暂无模型" : "未找到匹配的模型",
                    systemImage: "square.stack.3d.up.slash",
                    description: Text(searchText.isEmpty ? "可点击右上角新增自定义模型或运行同步任务。" : "请尝试更换搜索关键词。")
                )
            } else {
                Table(filteredModels, selection: $selection) {
                    TableColumn("模型") { model in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.displayName)
                                .fontWeight(.medium)
                                .lineLimit(1)
                            Text(model.slug)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.vertical, 2)
                    }
                    .width(min: 200, ideal: 260)

                    TableColumn("来源") { model in
                        StatusBadge(
                            title: model.source.title,
                            color: model.source == .official ? .secondary : Color.accentColor
                        )
                    }
                    .width(min: 80, ideal: 100, max: 120)

                    TableColumn("输入") { model in
                        Text(model.modalitiesLabel)
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 80, ideal: 100, max: 130)

                    TableColumn("当前上下文") { model in
                        Text(AppFormatters.tokenCount(model.contextWindow))
                            .monospacedDigit()
                    }
                    .width(min: 75, ideal: 95, max: 115)

                    TableColumn("优先级") { model in
                        Text(model.priority.map(String.init) ?? "—")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 55, ideal: 70, max: 85)
                }
                .contextMenu(forSelectionType: CatalogModel.ID.self) { identifiers in
                    if identifiers.count == 1,
                       let model = filteredModels.first(where: { identifiers.contains($0.id) }),
                       model.source == .custom {
                        Button(role: .destructive) {
                            modelToDelete = model
                        } label: {
                            Label("删除模型…", systemImage: "trash")
                        }
                        .disabled(store.isBusy)
                    }
                }
            }
        }
        .inspector(isPresented: $showInspector) {
            ModelDetailView(store: store, model: selectedModel)
                .inspectorColumnWidth(min: 280, ideal: 320, max: 380)
        }
        .searchable(text: $searchText, placement: .toolbar, prompt: "搜索模型")
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await store.syncNow() }
                } label: {
                    if store.isSyncing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("立即同步", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
                    }
                }
                .help("立即运行 Codex 模型目录同步")
                .disabled(store.isSyncing || !store.isConfigured)

                Button {
                    if let addAction {
                        addAction()
                    } else {
                        store.isPresentingAddModel = true
                    }
                } label: {
                    Label("新增模型", systemImage: "plus")
                }
                .help("新增本机自定义模型")
                .disabled(store.isBusy || !store.isConfigured)

                if let model = selectedModel, model.source == .custom {
                    Button(role: .destructive) {
                        modelToDelete = model
                    } label: {
                        Label("删除模型", systemImage: "trash")
                    }
                    .help("删除当前选中的自定义模型")
                    .disabled(store.isBusy)
                }
            }

            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
            #endif

            ToolbarItem(placement: .primaryAction) {
                Button {
                    showInspector.toggle()
                } label: {
                    Label("检查器", systemImage: "sidebar.trailing")
                }
                .help(showInspector ? "隐藏右侧模型检查器" : "显示右侧模型检查器")
            }
        }
        .alert(
            "删除自定义模型？",
            isPresented: Binding(
                get: { modelToDelete != nil },
                set: { if !$0 { modelToDelete = nil } }
            ),
            presenting: modelToDelete
        ) { model in
            Button("删除并同步", role: .destructive) {
                Task {
                    if await store.deleteModel(model), selection == model.id {
                        selection = nil
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { model in
            Text("将删除“\(model.displayName)”（\(model.slug)），并更新 Codex 模型目录。删除前会自动备份。")
        }
    }
}

private struct ModelDetailView: View {
    @ObservedObject var store: CatalogStore
    let model: CatalogModel?
    @State private var isEditingReasoning = false
    @State private var isEditingContext = false

    var body: some View {
        if let model {
            Form {
                Section("基本信息") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.displayName)
                            .font(.headline)
                        Text(model.slug)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        if !model.description.isEmpty {
                            Text(model.description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.top, 2)
                                .textSelection(.enabled)
                        }
                    }

                    LabeledContent("来源") {
                        StatusBadge(
                            title: model.source.title,
                            color: model.source == .official ? .secondary : Color.accentColor
                        )
                    }
                    LabeledContent("优先级", value: model.priority.map(String.init) ?? "未知")
                    Picker("选择器可见性", selection: Binding(
                        get: { store.configuration?.visibilityOverrides?[model.slug]?.rawValue ?? "source" },
                        set: { value in
                            Task { await store.setVisibility(ModelVisibility(rawValue: value), for: model.slug) }
                        }
                    )) {
                        Text("跟随来源（\(model.visibility ?? "默认")）").tag("source")
                        Text("显示").tag("list")
                        Text("隐藏").tag("hide")
                    }
                    .disabled(store.isBusy)
                }

                Section("上下文与多模态") {
                    LabeledContent("输入能力", value: model.modalitiesLabel)
                    LabeledContent("当前上下文") {
                        Text(AppFormatters.tokenCount(model.contextWindow))
                            .monospacedDigit()
                    }
                    LabeledContent("最大上下文") {
                        Text(AppFormatters.tokenCount(model.maxContextWindow))
                            .monospacedDigit()
                    }
                    LabeledContent("上下文来源", value: contextSourceTitle(for: model))
                    LabeledContent("原始图像 detail", value: model.supportsOriginalImageDetail ? "支持" : "不支持")
                    LabeledContent("API 支持", value: model.supportedInAPI ? "是" : "否")

                    if model.source == .official {
                        Button("编辑上下文覆盖…") { isEditingContext = true }
                            .controlSize(.small)
                            .sheet(isPresented: $isEditingContext) {
                                EditContextOverrideView(store: store, model: model)
                            }
                            .disabled(store.isBusy)
                    }
                }

                Section("推理配置") {
                    LabeledContent(
                        "支持档位",
                        value: model.reasoning.supportedEfforts.isEmpty
                            ? "未提供" : model.reasoning.supportedEfforts.joined(separator: " / ")
                    )
                    LabeledContent(
                        "默认档位",
                        value: model.reasoning.defaultEffort.isEmpty ? "未提供" : model.reasoning.defaultEffort
                    )
                    if model.source == .custom {
                        Button("编辑推理档位…") { isEditingReasoning = true }
                            .controlSize(.small)
                            .disabled(store.isBusy)
                            .sheet(isPresented: $isEditingReasoning) {
                                EditReasoningView(store: store, model: model)
                            }
                    }
                }
            }
            .formStyle(.grouped)
        } else {
            ContentUnavailableView("未选择模型", systemImage: "square.stack.3d.up")
        }
    }

    private func contextSourceTitle(for model: CatalogModel) -> String {
        guard model.source == .official,
              let override = store.configuration?.modelOverrides?[model.slug], !override.isEmpty else {
            return model.contextSourceTitle
        }
        switch (override.contextWindow != nil, override.maxContextWindow != nil) {
        case (true, true): return "本机覆盖（当前与最大）"
        case (true, false): return "本机覆盖当前值"
        default: return "本机覆盖最大值"
        }
    }
}
