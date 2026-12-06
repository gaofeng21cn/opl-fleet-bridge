import CodexModelCore
import SwiftUI

struct EditContextOverrideView: View {
    @ObservedObject var store: CatalogStore
    let model: CatalogModel
    @Environment(\.dismiss) private var dismiss
    @State private var overridesCurrent: Bool
    @State private var overridesMaximum: Bool
    @State private var currentText: String
    @State private var maximumText: String
    @State private var saveError: String?

    init(store: CatalogStore, model: CatalogModel) {
        self.store = store
        self.model = model
        let override = store.configuration?.modelOverrides?[model.slug]
        _overridesCurrent = State(initialValue: override?.contextWindow != nil)
        _overridesMaximum = State(initialValue: override?.maxContextWindow != nil)
        _currentText = State(initialValue: (override?.contextWindow ?? model.contextWindow).map(String.init) ?? "")
        _maximumText = State(initialValue: (override?.maxContextWindow ?? model.maxContextWindow).map(String.init) ?? "")
    }

    private var override: ModelFieldOverrides {
        ModelFieldOverrides(
            contextWindow: overridesCurrent ? Int(currentText) : nil,
            maxContextWindow: overridesMaximum ? Int(maximumText) : nil
        )
    }

    private var isValid: Bool {
        (!overridesCurrent || (Int(currentText) ?? 0) > 0)
            && (!overridesMaximum || (Int(maximumText) ?? 0) > 0)
            && (try? override.validate()) != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("覆盖当前上下文", isOn: $overridesCurrent)
                    contextField("当前上下文", text: $currentText, enabled: overridesCurrent)
                    Toggle("覆盖最大上下文", isOn: $overridesMaximum)
                    contextField("最大上下文", text: $maximumText, enabled: overridesMaximum)

                    HStack {
                        Spacer()
                        Button("全部跟随官方") {
                            overridesCurrent = false
                            overridesMaximum = false
                        }
                        .controlSize(.small)
                    }
                } header: {
                    Text(model.displayName)
                } footer: {
                    Text("单位为 token；384K = 393216。只保留勾选字段的本机值，未勾选字段继续跟随官方目录。")
                }

                if let saveError {
                    Section {
                        Text(saveError)
                            .foregroundStyle(.red)
                            .font(.callout)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(store.isBusy)
            .navigationTitle("编辑上下文覆盖")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", role: .cancel) { dismiss() }
                        .disabled(store.isBusy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task {
                            if await store.setContextOverride(override, for: model.slug) {
                                dismiss()
                            } else {
                                saveError = store.errorMessage ?? "保存失败，请重试。"
                            }
                        }
                    } label: {
                        if store.isApplyingConfiguration {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("保存并同步")
                        }
                    }
                    .disabled(!isValid || store.isBusy)
                }
            }
        }
        .frame(width: 540, height: 380)
        .interactiveDismissDisabled(store.isBusy)
    }

    private func contextField(_ title: String, text: Binding<String>, enabled: Bool) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField(title, text: text)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 170)
                .disabled(!enabled)
                .accessibilityLabel(title)
        }
    }
}
