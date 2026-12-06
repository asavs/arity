import AppKit
import ArityCore
import SwiftUI

/// Settings as a linked lens: accounts on the left, models on the right. Picking an account
/// filters the models; picking a model ranks the accounts that serve it without moving them.
struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var selectedAccount: String?
    @State private var selectedModel: String?
    @State private var query = ""
    @State private var showAddProvider = false
    @State private var editing: UiProviderConfig?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                AccountsColumn(selectedAccount: $selectedAccount, selectedModel: selectedModel) { editing = $0 }
                    .frame(width: 310)
                Divider()
                ModelsColumn(selectedAccount: $selectedAccount, selectedModel: $selectedModel, query: $query)
                    .frame(maxWidth: .infinity)
            }
            Divider()
            footer
        }
        .frame(minWidth: 760, idealWidth: 820, minHeight: 500, idealHeight: 560)
        .task {
            while !Task.isCancelled {
                await store.refreshRateLimits()
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
        .sheet(isPresented: $showAddProvider) {
            UpsertProviderSheet(existing: nil).environment(store)
        }
        .sheet(item: $editing) { provider in
            UpsertProviderSheet(existing: provider).environment(store)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Custom Endpoint…", systemImage: "plus") { showAddProvider = true }
                .accessibilityLabel("Add Custom Endpoint")
            Button("Verify Replay", systemImage: "checkmark.shield") {
                Task { await store.runReplayCheck() }
            }
            .accessibilityIdentifier("verify-replay-button")
            if let replay = store.replayCheckResult {
                Label(replay.ok ? "Replay verified · \(replay.threads) threads" : "Replay mismatch",
                      systemImage: replay.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(replay.ok ? Color.secondary : Color.red)
            }
            Spacer()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: store.dataDirPath)])
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .help("Data directory: \(store.dataDirPath) (click to reveal in Finder)")
            .accessibilityLabel("Reveal Data Directory")
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
        .controlSize(.regular)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

// MARK: - Accounts

private struct AccountsColumn: View {
    @Environment(AppStore.self) private var store
    @Binding var selectedAccount: String?
    let selectedModel: String?
    let onEdit: (UiProviderConfig) -> Void

    var body: some View {
        let accounts = store.accounts
        let connected = accounts.filter(\.connected)
        let available = accounts.filter { !$0.connected }
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if !connected.isEmpty {
                    header("Accounts")
                    ForEach(connected) { card($0) }
                }
                if !available.isEmpty {
                    header(connected.isEmpty ? "Connect an account" : "Available")
                    ForEach(available) { card($0) }
                }
            }
            .padding(12)
        }
        .background(.background.secondary)
    }

    private func header(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            .padding(.top, 4)
    }

    private func card(_ account: Account) -> some View {
        let rank = selectedModel.map { store.rank(of: account.id, for: $0) }
        return AccountCard(
            account: account,
            selected: selectedAccount == account.id,
            rank: rank,
            onSelect: { selectedAccount = selectedAccount == account.id ? nil : account.id },
            onEdit: onEdit
        )
        .opacity(rank == .absent ? 0.45 : 1)
        .animation(.easeOut(duration: 0.15), value: rank)
    }
}

private struct AccountCard: View {
    @Environment(AppStore.self) private var store
    let account: Account
    let selected: Bool
    let rank: AccountRank?
    let onSelect: () -> Void
    let onEdit: (UiProviderConfig) -> Void
    @State private var expanded = false

    /// Connected accounts and keyless local servers show their plans; others wait for Connect.
    private var open: Bool { account.connected || expanded || account.plans.allSatisfy { $0.local && !$0.keyed } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button(action: onSelect) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(account.connected ? Color.green : Color.secondary.opacity(0.35))
                            .frame(width: 8, height: 8)
                        Text(account.id).font(.headline)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(account.id) account")
                .accessibilityHint(selected ? "Shows all models" : "Shows only models this account serves")
                pill
                if !open {
                    Button("Connect") { expanded = true }
                        .controlSize(.small)
                } else if account.custom, let provider = account.plans.first?.providers.first {
                    Button("Edit…") { onEdit(provider) }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
            }

            if open {
                ForEach(account.plans) { plan in
                    PlanRow(account: account, plan: plan)
                }
                ForEach(account.keyNames, id: \.self) { keyName in
                    KeyField(keyName: keyName, label: account.keyNames.count > 1 ? keyName : "API key")
                }
            }
        }
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.15), lineWidth: selected ? 2 : 1)
        )
    }

    @ViewBuilder private var pill: some View {
        switch rank {
        case .rank(let n):
            Text("#\(n)").font(.caption.weight(.bold).monospacedDigit())
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(n == 1 ? Color.accentColor : Color.secondary.opacity(0.25), in: Capsule())
                .foregroundStyle(n == 1 ? Color.white : Color.primary)
        case .off:
            Text("Off").font(.caption.weight(.semibold))
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Color.secondary.opacity(0.15), in: Capsule())
                .foregroundStyle(.secondary)
        case .absent, nil:
            EmptyView()
        }
    }
}

private struct PlanRow: View {
    @Environment(AppStore.self) private var store
    let account: Account
    let plan: AccountPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if plan.oauth {
                chatGPT
            } else if plan.local {
                local
            } else {
                HStack {
                    if account.custom {
                        Text(plan.providers.first?.url ?? "").font(.caption.monospaced()).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    } else {
                        Text(plan.title).font(.callout)
                    }
                    Spacer()
                    status(plan.ready ? "Ready" : (plan.keyed ? "No key" : "Not reachable"), ready: plan.ready)
                }
            }
            let meters = store.meters(forPlan: plan.id)
            if !meters.isEmpty { MeterList(meters: meters) }
            if account.id == "OpenAI" && !plan.oauth {
                Picker("Daily free tokens", selection: Binding(
                    get: { store.allowanceValue(planId: plan.id, scope: "daily-tier") },
                    set: { store.setAllowance(planId: plan.id, scope: "daily-tier", value: $0) }
                )) {
                    Text("Unknown").tag("")
                    Text("Paid only").tag("paid")
                    Text("Lower · tiers 1–2").tag("lower")
                    Text("Higher · tiers 3–5").tag("higher")
                }
                .controlSize(.small)
                .help("The complimentary daily token tier this key's project is enrolled in. Arity only tracks usage against it.")
            }
        }
    }

    private var chatGPT: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("ChatGPT").font(.callout)
                Text(store.codexAccount ?? "Not signed in").font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if store.signingInCodex {
                ProgressView().controlSize(.small)
                Button("Cancel") { store.cancelCodexLogin() }.controlSize(.small)
            } else if store.codexAccount != nil {
                Button("Sign Out") { Task { await store.signOutCodex() } }.controlSize(.small)
            } else {
                Button("Sign In") { store.signInCodex() }.controlSize(.small)
            }
        }
    }

    private var local: some View {
        let url = plan.providers.first.flatMap { URL(string: $0.url) }
        let host = url.map { "\($0.host() ?? "")\($0.port.map { ":\($0)" } ?? "")" } ?? ""
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Local inference").font(.callout)
                Text(host).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Spacer()
            status(plan.ready ? "Ready · \(store.readyModelCount(account)) models" : "Not reachable", ready: plan.ready)
            RefreshLocalButton()
        }
    }

    private func status(_ text: String, ready: Bool) -> some View {
        Text(text).font(.caption).foregroundStyle(ready ? Color.green : Color.secondary)
    }
}

private struct RefreshLocalButton: View {
    @Environment(AppStore.self) private var store
    @State private var refreshing = false

    var body: some View {
        Button {
            refreshing = true
            Task {
                await store.refreshLocalModels()
                refreshing = false
            }
        } label: {
            if refreshing { ProgressView().controlSize(.mini) } else { Image(systemName: "arrow.clockwise") }
        }
        .buttonStyle(.borderless)
        .help("Check whether the local server answers")
        .accessibilityLabel("Refresh Local Models")
    }
}

private struct KeyField: View {
    @Environment(AppStore.self) private var store
    let keyName: String
    let label: String
    @State private var input = ""
    @State private var isSet = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "key").foregroundStyle(.secondary).frame(width: 14)
            if isSet {
                Text(label).font(.callout)
                Spacer()
                Text("Saved").font(.caption).foregroundStyle(.secondary)
                Button("Remove") {
                    Task {
                        await store.setKey(keyName: keyName, key: "")
                        isSet = store.hasKey(keyName)
                    }
                }
                .controlSize(.small)
            } else {
                SecureField(label, text: $input, prompt: Text("Paste \(label)"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                Button("Save", action: save)
                    .controlSize(.small)
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear { isSet = store.hasKey(keyName) }
    }

    private func save() {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        Task {
            await store.setKey(keyName: keyName, key: value)
            input = ""
            isSet = store.hasKey(keyName)
        }
    }
}

// MARK: - Models

private struct ModelsColumn: View {
    @Environment(AppStore.self) private var store
    @Binding var selectedAccount: String?
    @Binding var selectedModel: String?
    @Binding var query: String

    var body: some View {
        let sections = store.modelSections(account: selectedAccount, query: query)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Filter models…", text: $query).textFieldStyle(.plain)
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
                if let account = selectedAccount {
                    Button {
                        selectedAccount = nil
                    } label: {
                        Label("Filtered by \(account)", systemImage: "xmark.circle.fill")
                            .labelStyle(TrailingIconLabelStyle())
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                    .accessibilityLabel("Show all models")
                }
            }
            .padding(12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if sections.ready.isEmpty && sections.unavailable.isEmpty {
                        Text(selectedAccount.map { "\($0) lists no models yet." } ?? "No models match.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 40)
                    }
                    if !sections.ready.isEmpty {
                        header("Ready")
                        ForEach(sections.ready, id: \.modelId) { row($0, ready: true) }
                    }
                    if !sections.unavailable.isEmpty {
                        header("Unavailable")
                        ForEach(sections.unavailable, id: \.modelId) { row($0, ready: false) }
                    }
                }
                .padding(12)
            }
        }
        .onChange(of: selectedAccount) { _, account in
            if let model = selectedModel, let account,
               !store.routes(for: model).contains(where: { $0.account == account }) {
                selectedModel = nil
            }
        }
    }

    private func header(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            .padding(.top, 6)
    }

    private func row(_ entry: UiModelRoutes, ready: Bool) -> some View {
        let selected = selectedModel == entry.modelId
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { selectedModel = selected ? nil : entry.modelId }
            } label: {
                HStack(spacing: 8) {
                    Text(entry.modelId).fontWeight(selected ? .semibold : .regular)
                    Spacer()
                    Text(ready ? store.routeSummary(entry) : store.unavailableReason(entry))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(selected ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(entry.modelId)
            .accessibilityValue(selected ? "Expanded" : "Collapsed")
            if selected {
                RouteOrderList(model: entry.modelId)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(selected ? AnyShapeStyle(.quaternary.opacity(0.5)) : AnyShapeStyle(.clear),
                    in: RoundedRectangle(cornerRadius: 8))
        .opacity(ready || selected ? 1 : 0.6)
    }
}

private struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.title
            configuration.icon
        }
        .font(.caption)
    }
}

// MARK: - Custom endpoints

private struct UpsertProviderSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let existing: UiProviderConfig?

    @State private var name = ""
    @State private var url = "http://127.0.0.1:8080/v1"
    @State private var wire = "chat_completions"
    @State private var needsKey = false
    @State private var keyName = ""
    @State private var sessionHeader = ""
    @State private var modelsText = ""
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? "Add Custom Endpoint" : "Edit \(existing?.name ?? "")")
                .font(.title3.weight(.semibold))

            Form {
                TextField("Name (e.g. local-mlx)", text: $name)
                    .disabled(existing != nil)
                TextField("Base URL (e.g. http://127.0.0.1:8080/v1)", text: $url)
                Picker("Wire Codec", selection: $wire) {
                    Text("Chat Completions").tag("chat_completions")
                    Text("Responses").tag("responses")
                }
                Toggle("Requires API Key", isOn: $needsKey)
                TextField("Key Name (defaults to provider name)", text: $keyName)
                TextField("Session Header (optional)", text: $sessionHeader)
                TextField("Models (comma-separated)", text: $modelsText)
            }
            .formStyle(.grouped)

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save") {
                    saving = true
                    let models = modelsText
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    let sess = sessionHeader.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        let ok = await store.upsertProvider(
                            name: name,
                            url: url,
                            wire: wire,
                            needsKey: needsKey,
                            keyName: keyName.isEmpty ? name : keyName,
                            sessionHeader: sess.isEmpty ? nil : sess,
                            models: models
                        )
                        saving = false
                        if ok { dismiss() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(
                    saving
                        || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
        .padding(18)
        .frame(width: 480, height: 390)
        .onAppear {
            guard let existing else { return }
            name = existing.name
            url = existing.url
            wire = existing.wire
            needsKey = existing.needsKey
            keyName = existing.keyName
            sessionHeader = existing.sessionHeader ?? ""
            modelsText = existing.models.joined(separator: ", ")
        }
    }
}
