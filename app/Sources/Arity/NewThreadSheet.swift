import AppKit
import ArityCore
import SwiftUI

struct NewThreadSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var threadName = ""
    @State private var selectedCanonicalId = ""
    @State private var selectedSpec = ""
    @State private var customModel = ""
    @State private var workspaceFolder = ""
    @State private var creating = false
    @State private var localError: String?

    private var selectedCanonical: UiCanonicalModel? {
        store.canonicalModels.first(where: { $0.canonicalId == selectedCanonicalId })
    }

    private var readyRoutesForSelected: [UiModelRoute] {
        selectedCanonical?.routes.filter(\.ready) ?? []
    }

    private var effectiveModel: String {
        let custom = customModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            return custom
        }
        if !selectedSpec.isEmpty {
            return selectedSpec
        }
        return selectedCanonical?.defaultSpec ?? store.defaultModelSpec
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Thread")
                .font(.title3.weight(.semibold))

            Form {
                Section("Thread") {
                    TextField("Auto (e.g. chat-1)", text: $threadName)
                        .accessibilityLabel("Thread Name")

                    Picker("Model", selection: $selectedCanonicalId) {
                        ForEach(store.canonicalModels, id: \.canonicalId) { model in
                            Text(modelPickerLabel(model))
                                .tag(model.canonicalId)
                        }
                    }
                    .accessibilityLabel("New Thread Model")
                    .onChange(of: selectedCanonicalId) { _, nextId in
                        if let cm = store.canonicalModels.first(where: { $0.canonicalId == nextId }) {
                            selectedSpec = cm.defaultSpec
                        }
                    }

                    // Progressive disclosure of overlap: show route picker ONLY when >= 2 ready enabled plans serve this model.
                    if readyRoutesForSelected.count >= 2 {
                        Picker("Route", selection: $selectedSpec) {
                            ForEach(readyRoutesForSelected, id: \.spec) { route in
                                Text("via \(route.accountLabel) · \(route.planLabel) (\(route.costTier))")
                                    .tag(route.spec)
                            }
                        }
                        .accessibilityLabel("Model Route")
                    } else if let single = readyRoutesForSelected.first {
                        HStack {
                            Text("Route")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("via \(single.accountLabel) · \(single.planLabel)")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    } else if let cm = selectedCanonical, !cm.ready {
                        HStack {
                            Text("Route")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("Configure \(cm.defaultPlanLabel) in Settings")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }

                    TextField("Custom model spec (optional, e.g. provider:model)", text: $customModel)
                        .accessibilityLabel("Custom Model")
                }

                Section {
                    HStack(spacing: 8) {
                        TextField("Optional git repository path", text: $workspaceFolder)
                            .accessibilityLabel("Workspace Folder")
                        Button("Browse…") {
                            chooseFolder()
                        }
                    }
                } header: {
                    Text("Workspace")
                } footer: {
                    Text("If attached, Arity runs turns inside an isolated git worktree and lets you inspect diffs and apply changes cleanly.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            if let localError {
                Text(localError)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 4)
            }

            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if creating {
                    ProgressView()
                        .controlSize(.small)
                }

                Button("Create Thread") {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(creating || effectiveModel.isEmpty)
                .accessibilityLabel("Create Thread")
            }
        }
        .padding(18)
        .frame(width: 540, height: 490)
        .onAppear {
            if selectedCanonicalId.isEmpty {
                let defaultSpec = store.defaultModelSpec
                if let cm = store.canonicalModel(forSpec: defaultSpec) ?? store.canonicalModels.first {
                    selectedCanonicalId = cm.canonicalId
                    selectedSpec = cm.defaultSpec
                } else {
                    selectedSpec = defaultSpec
                }
            }
        }
        .onChange(of: store.canonicalModels) { _, updated in
            guard let cm = updated.first(where: { $0.canonicalId == selectedCanonicalId }) else {
                if let first = updated.first {
                    selectedCanonicalId = first.canonicalId
                    selectedSpec = first.defaultSpec
                }
                return
            }
            let readySpecs = Set(cm.routes.filter(\.ready).map(\.spec))
            if !readySpecs.isEmpty && !readySpecs.contains(selectedSpec) {
                selectedSpec = cm.defaultSpec
            }
        }
    }

    private func modelPickerLabel(_ model: UiCanonicalModel) -> String {
        if model.ready {
            if model.readyRouteCount >= 2 {
                return "\(model.displayName) (\(model.readyRouteCount) plans)"
            }
            return "\(model.displayName) · \(model.defaultPlanLabel)"
        }
        return "\(model.displayName) (setup needed)"
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Attach"
        panel.message = "Select a git repository folder to attach to this thread."
        if panel.runModal() == .OK, let url = panel.url {
            workspaceFolder = url.path
        }
    }

    private func submit() {
        localError = nil
        creating = true
        Task {
            let ok = await store.createThread(
                name: threadName,
                model: effectiveModel,
                sourceDir: workspaceFolder
            )
            creating = false
            if ok {
                dismiss()
            } else {
                localError = store.errorBanner ?? "Failed to create thread."
            }
        }
    }
}
