import SwiftUI

struct EditReasoningView: View {
    @ObservedObject var store: CatalogStore
    let model: CatalogModel
    @Environment(\.dismiss) private var dismiss
    @State private var settings: ReasoningSettings

    init(store: CatalogStore, model: CatalogModel) {
        self.store = store
        self.model = model
        _settings = State(initialValue: model.reasoning)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ReasoningFields(settings: $settings)
                } header: {
                    Text(model.displayName)
                } footer: {
                    Text("保存前自动备份，随后同步到 Codex。")
                }
            }
            .formStyle(.grouped)
            .disabled(store.isBusy)
            .navigationTitle("编辑推理档位")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", role: .cancel) { dismiss() }
                        .disabled(store.isBusy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task {
                            if await store.updateReasoning(settings, for: model.slug) {
                                dismiss()
                            }
                        }
                    } label: {
                        if store.isSavingReasoning {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("保存并同步")
                        }
                    }
                    .disabled(!settings.isValid || store.isBusy)
                }
            }
        }
        .frame(width: 540, height: 340)
        .interactiveDismissDisabled(store.isBusy)
    }
}
