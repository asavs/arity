import ArityCore
import SwiftUI

private struct PlanSheetTarget: Identifiable {
    let id = UUID()
    let existing: UiPlanInfo?
    let defaultAccountId: String
}

struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var showAddAccount = false
    @State private var planSheetTarget: PlanSheetTarget?
    @State private var refreshingLocal = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if store.accounts.isEmpty {
                        Text("No accounts configured.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.accounts, id: \.accountId) { account in
                            AccountCardView(
                                account: account,
                                onEditPlan: { plan in
                                    planSheetTarget = PlanSheetTarget(
                                        existing: plan,
                                        defaultAccountId: account.accountId
                                    )
                                },
                                onAddPlan: {
                                    planSheetTarget = PlanSheetTarget(
                                        existing: nil,
                                        defaultAccountId: account.accountId
                                    )
                                }
                            )
                        }
                    }
                } header: {
                    HStack {
                        Text("Accounts & Plans")
                        Spacer()
                        Button {
                            refreshingLocal = true
                            Task {
                                await store.refreshLocalModels()
                                refreshingLocal = false
                            }
                        } label: {
                            if refreshingLocal {
                                ProgressView().controlSize(.mini)
                            } else {
                                Label("Refresh Local", systemImage: "arrow.clockwise")
                            }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)

                        Button {
                            showAddAccount = true
                        } label: {
                            Label("Add Account", systemImage: "plus")
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }

                Section {
                    let orderedPlans = store.allEnabledPlans
                    if orderedPlans.isEmpty {
                        Text("Enable at least one plan to configure route priority.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(orderedPlans.enumerated()), id: \.element.name) { idx, plan in
                            RoutePriorityRow(
                                rank: idx + 1,
                                plan: plan,
                                canMoveUp: idx > 0,
                                canMoveDown: idx + 1 < orderedPlans.count,
                                onMoveUp: {
                                    movePlan(orderedPlans, from: idx, to: idx - 1)
                                },
                                onMoveDown: {
                                    movePlan(orderedPlans, from: idx, to: idx + 1)
                                }
                            )
                        }
                        .onMove { offsets, destination in
                            var names = orderedPlans.map(\.name)
                            names.move(fromOffsets: offsets, toOffset: destination)
                            let merged = mergeReorderedEnabled(names)
                            Task {
                                await store.setPlanPriorities(orderedPlanNames: merged)
                            }
                        }
                    }
                } header: {
                    Text("Global Route Priority")
                } footer: {
                    Text("When multiple enabled plans offer the same canonical model, Arity picks the highest-ranked ready plan first. Drag or use arrows to move expiring promo credits or preferred subscriptions to the top.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Data Directory")
                            .font(.callout.weight(.medium))
                        Text(store.dataDirPath)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    Spacer()
                }

                if let replay = store.replayCheckResult {
                    HStack(spacing: 6) {
                        Image(systemName: replay.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(replay.ok ? .green : .red)
                        Text(
                            replay.ok
                                ? "Replay verified: \(replay.threads) thread(s), \(replay.deliveries) delivery(ies)"
                                : "Replay mismatch detected"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Button("Add Account…") {
                        showAddAccount = true
                    }
                    Button("Verify Replay") {
                        Task { await store.runReplayCheck() }
                    }
                    Spacer()
                    Button("Done") {
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
        .frame(width: 680, height: 640)
        .sheet(isPresented: $showAddAccount) {
            AddAccountSheet()
                .environment(store)
        }
        .sheet(item: $planSheetTarget) { target in
            EditPlanSheet(existingPlan: target.existing, defaultAccountId: target.defaultAccountId)
                .environment(store)
        }
        .task {
            await store.refreshSettingsData()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { break }
                await store.refreshSettingsData()
            }
        }
    }

    /// Reinsert disabled plans in their original relative slots when reordering enabled plans.
    private func mergeReorderedEnabled(_ reorderedEnabled: [String]) -> [String] {
        var nextEnabledIdx = 0
        var result: [String] = []
        for plan in store.allPlansOrdered {
            if plan.enabled {
                if nextEnabledIdx < reorderedEnabled.count {
                    result.append(reorderedEnabled[nextEnabledIdx])
                    nextEnabledIdx += 1
                }
            } else {
                result.append(plan.name)
            }
        }
        while nextEnabledIdx < reorderedEnabled.count {
            result.append(reorderedEnabled[nextEnabledIdx])
            nextEnabledIdx += 1
        }
        return result
    }

    private func movePlan(_ plans: [UiPlanInfo], from: Int, to: Int) {
        guard from != to, plans.indices.contains(from), plans.indices.contains(to) else { return }
        var names = plans.map(\.name)
        let moved = names.remove(at: from)
        names.insert(moved, at: to)
        let merged = mergeReorderedEnabled(names)
        Task {
            await store.setPlanPriorities(orderedPlanNames: merged)
        }
    }
}

private struct AccountCardView: View {
    @Environment(AppStore.self) private var store
    let account: UiAccountCard
    let onEditPlan: (UiPlanInfo) -> Void
    let onAddPlan: () -> Void

    @State private var keyInput = ""

    private var isRefreshing: Bool {
        store.refreshingAccountIds.contains(account.accountId)
    }

    private var isSigningInThisAccount: Bool {
        store.signingInAccountId == account.accountId
    }

    private var statusColor: Color {
        if account.ready {
            return .green
        }
        if account.plans.allSatisfy({ !$0.wireSupported }) {
            return .secondary.opacity(0.6)
        }
        if !account.authConfigured {
            return .orange
        }
        if account.reachable == false {
            return .orange
        }
        return .secondary.opacity(0.45)
    }

    private var statusBadgeText: String {
        if account.ready {
            return "Ready"
        }
        if !account.plans.isEmpty && account.plans.allSatisfy({ !$0.wireSupported }) {
            return account.authConfigured ? "Key saved · 0.0.4 wire" : "0.0.4 wire"
        }
        if account.authKind == "codex_oauth" && !account.authConfigured {
            return "Signed out"
        }
        if account.authKind == "api_key" && !account.authConfigured {
            return "Key needed"
        }
        if account.reachable == false {
            return "Offline"
        }
        if account.plans.allSatisfy({ !$0.enabled }) {
            return "Disabled"
        }
        return "Unprobed"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Account header
            HStack(alignment: .center, spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)

                Text(account.label)
                    .font(.headline)

                Text(account.vendor)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(.quaternary, in: Capsule())

                Text(statusBadgeText)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(account.ready ? Color.green : Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(
                        (account.ready ? Color.green : Color.secondary).opacity(0.12),
                        in: Capsule()
                    )

                Spacer(minLength: 4)

                Text("\(account.reachableModelCount) model\(account.reachableModelCount == 1 ? "" : "s")")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Button {
                    Task { await store.refreshAccountModels(accountId: account.accountId) }
                } label: {
                    if isRefreshing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(isRefreshing)
                .help("Probe /models and refresh reachability for \(account.label)")

                Button {
                    onAddPlan()
                } label: {
                    Image(systemName: "plus.circle")
                }
                .buttonStyle(.borderless)
                .help("Add plan under \(account.label)")

                Button(role: .destructive) {
                    Task { await store.deleteAccount(accountId: account.accountId) }
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Delete account \(account.label)")
            }

            // Inline authentication control
            authControl

            if let err = account.lastError, !err.isEmpty, account.reachable == false {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }

            // Child plans
            if !account.plans.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(account.plans, id: \.name) { plan in
                        PlanRowView(plan: plan, onEdit: { onEditPlan(plan) })
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var authControl: some View {
        switch account.authKind {
        case "api_key":
            HStack(spacing: 8) {
                Image(systemName: "key")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Key slot: \(account.secretSlot)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                if account.authConfigured {
                    Text("Saved")
                        .font(.caption)
                        .foregroundStyle(.green)
                    Button("Remove") {
                        Task { await store.setKey(keyName: account.secretSlot, key: "") }
                    }
                    .controlSize(.small)
                } else {
                    SecureField("API key", text: $keyInput, prompt: Text("Paste \(account.secretSlot) key"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 200)
                        .onSubmit(saveKey)
                    Button("Save", action: saveKey)
                        .controlSize(.small)
                        .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        case "codex_oauth":
            HStack(spacing: 8) {
                Image(systemName: "person.badge.key")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(account.authIdentity ?? "Not signed in (hidden from model pickers)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if isSigningInThisAccount {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { store.cancelCodexLogin() }
                        .controlSize(.small)
                } else if account.authConfigured {
                    Button("Sign Out") {
                        Task { await store.signOutCodex(slot: account.secretSlot) }
                    }
                    .controlSize(.small)
                } else {
                    Button("Sign In with ChatGPT") {
                        store.signInCodex(accountId: account.accountId, slot: account.secretSlot)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(store.signingInAccountId != nil)
                }
            }
        default:
            HStack(spacing: 6) {
                Image(systemName: "desktopcomputer")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("No key required · localhost auto-probed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    private func saveKey() {
        let trimmed = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            await store.setKey(keyName: account.secretSlot, key: trimmed)
            keyInput = ""
        }
    }
}

private struct PlanRowView: View {
    @Environment(AppStore.self) private var store
    let plan: UiPlanInfo
    let onEdit: () -> Void

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { plan.enabled },
            set: { newValue in
                Task { await store.setPlanEnabled(name: plan.name, enabled: newValue) }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Toggle("", isOn: enabledBinding)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(plan.planLabel)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(plan.enabled ? .primary : .secondary)
                        Text(plan.name)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                        Text(plan.costTier)
                            .font(.caption2)
                            .foregroundStyle(tierColor(plan.costTier))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(tierColor(plan.costTier).opacity(0.12), in: Capsule())
                        Text(plan.wireSupported ? plan.wire : "0.0.4 wire")
                            .font(.caption2.monospaced())
                            .foregroundStyle(plan.wireSupported ? Color.secondary : Color.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                    Text(plan.url)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                Button {
                    onEdit()
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
                .help("Edit plan \(plan.name)")

                Button(role: .destructive) {
                    Task { await store.deletePlan(name: plan.name) }
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Delete plan \(plan.name)")
            }

            // Visual auto-refilling quota bars
            if !plan.quotaWindows.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(plan.quotaWindows, id: \.limitName) { window in
                        QuotaBarRow(window: window)
                    }
                }
                .padding(.leading, 32)
            }

            // UTC daily token tally
            if plan.dailyUsage.totalTokens > 0 || plan.ready {
                HStack(spacing: 6) {
                    Image(systemName: "chart.bar")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    if plan.dailyUsage.totalTokens > 0 {
                        Text(
                            "Today (UTC \(plan.dailyUsage.utcDate)): \(formatTokenCount(plan.dailyUsage.totalTokens)) tok (\(formatTokenCount(plan.dailyUsage.inputTokens)) in · \(formatTokenCount(plan.dailyUsage.outputTokens)) out)"
                        )
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    } else {
                        Text("Today (UTC \(plan.dailyUsage.utcDate)): 0 tok")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.leading, 32)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    private func tierColor(_ tier: String) -> Color {
        switch tier {
        case "local": return .teal
        case "free": return .green
        case "promo": return .purple
        case "subscription": return .blue
        default: return .secondary
        }
    }
}

private struct QuotaBarRow: View {
    let window: UiQuotaWindow

    private var tintColor: Color {
        if window.remainingFraction > 0.4 {
            return .green
        } else if window.remainingFraction > 0.15 {
            return .orange
        } else {
            return .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(window.limitName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(window.remaining) / \(window.limitVal)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if window.refilled {
                    Text("Refilled")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.green)
                } else if let secs = window.secondsUntilReset, secs > 0 {
                    Text("resets in \(formatCountdown(secs))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            ProgressView(value: window.remainingFraction, total: 1.0)
                .progressViewStyle(.linear)
                .tint(tintColor)
                .controlSize(.small)
        }
    }
}

private struct RoutePriorityRow: View {
    let rank: Int
    let plan: UiPlanInfo
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("#\(rank)")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 26, alignment: .trailing)

            Circle()
                .fill(plan.ready ? Color.green : Color.secondary.opacity(0.35))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 1) {
                Text("\(plan.accountLabel) · \(plan.planLabel)")
                    .font(.callout)
                Text(plan.name)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
            }

            Spacer()

            Text(plan.costTier)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(.quaternary, in: Capsule())

            HStack(spacing: 2) {
                Button(action: onMoveUp) {
                    Image(systemName: "chevron.up")
                }
                .buttonStyle(.borderless)
                .disabled(!canMoveUp)
                .help("Move up in route priority")

                Button(action: onMoveDown) {
                    Image(systemName: "chevron.down")
                }
                .buttonStyle(.borderless)
                .disabled(!canMoveDown)
                .help("Move down in route priority")
            }
        }
        .padding(.vertical, 2)
    }
}

private struct AddAccountSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    enum Preset: String, CaseIterable, Identifiable {
        case openaiChatGPT = "OpenAI (ChatGPT Sign-In)"
        case openaiApi = "OpenAI (API Key)"
        case custom = "Custom Account"
        var id: String { rawValue }
    }

    @State private var preset: Preset = .openaiChatGPT
    @State private var label = "OpenAI (Work)"
    @State private var secretSlot = ""
    @State private var vendor = "custom"
    @State private var authKind = "api_key"
    @State private var planName = ""
    @State private var planLabel = ""
    @State private var url = "http://127.0.0.1:8080/v1"
    @State private var wire = "chat_completions"
    @State private var costTier = "metered"
    @State private var modelsText = ""
    @State private var saving = false
    @State private var localError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add Account")
                .font(.title3.weight(.semibold))

            Form {
                Picker("Account Type", selection: $preset) {
                    ForEach(Preset.allCases) { p in
                        Text(p.rawValue).tag(p)
                    }
                }
                .onChange(of: preset) { _, next in
                    switch next {
                    case .openaiChatGPT:
                        label = "OpenAI (Work)"
                        vendor = "openai"
                        authKind = "codex_oauth"
                        url = "https://api.openai.com/v1"
                        wire = "responses"
                        costTier = "subscription"
                    case .openaiApi:
                        label = "OpenAI API (Promo)"
                        vendor = "openai"
                        authKind = "api_key"
                        url = "https://api.openai.com/v1"
                        wire = "responses"
                        costTier = "promo"
                    case .custom:
                        label = "Custom Provider"
                        vendor = "custom"
                        authKind = "api_key"
                        url = "http://127.0.0.1:8080/v1"
                        wire = "chat_completions"
                        costTier = "metered"
                    }
                }

                TextField("Account Label (e.g. OpenAI (Work))", text: $label)
                TextField("Secret Slot (optional, auto-generated)", text: $secretSlot)

                if preset == .custom {
                    TextField("Vendor", text: $vendor)
                    Picker("Authentication", selection: $authKind) {
                        Text("API Key").tag("api_key")
                        Text("ChatGPT OAuth").tag("codex_oauth")
                        Text("None (Local)").tag("none")
                    }
                    TextField("Plan ID (optional)", text: $planName)
                    TextField("Plan Label (optional)", text: $planLabel)
                    TextField("Endpoint URL", text: $url)
                    Picker("Wire Codec", selection: $wire) {
                        Text("Chat Completions").tag("chat_completions")
                        Text("Responses").tag("responses")
                        Text("Anthropic Messages (0.0.4)").tag("anthropic_messages")
                        Text("Google Gemini (0.0.4)").tag("google_gemini")
                    }
                    Picker("Cost Tier", selection: $costTier) {
                        Text("Local").tag("local")
                        Text("Free").tag("free")
                        Text("Promo").tag("promo")
                        Text("Subscription").tag("subscription")
                        Text("Metered").tag("metered")
                    }
                    TextField("Models (comma-separated)", text: $modelsText)
                }
            }
            .formStyle(.grouped)

            if let localError {
                Text(localError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Create Account") {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(saving || label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 500, height: preset == .custom ? 500 : 280)
    }

    private func submit() {
        localError = nil
        saving = true
        let trimmedSlot = secretSlot.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPlan = planName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPlanLabel = planLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let models = modelsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let effVendor: String
        let effAuth: String
        let effUrl: String?
        let effWire: String?
        let effTier: String?
        switch preset {
        case .openaiChatGPT:
            effVendor = "openai"
            effAuth = "codex_oauth"
            effUrl = "https://api.openai.com/v1"
            effWire = "responses"
            effTier = "subscription"
        case .openaiApi:
            effVendor = "openai"
            effAuth = "api_key"
            effUrl = "https://api.openai.com/v1"
            effWire = "responses"
            effTier = "promo"
        case .custom:
            effVendor = vendor
            effAuth = authKind
            effUrl = url.trimmingCharacters(in: .whitespacesAndNewlines)
            effWire = wire
            effTier = costTier
        }

        Task {
            let ok = await store.addAccountWithPlan(
                vendor: effVendor,
                label: label,
                authKind: effAuth,
                secretSlot: trimmedSlot.isEmpty ? nil : trimmedSlot,
                planName: trimmedPlan.isEmpty ? nil : trimmedPlan,
                planLabel: trimmedPlanLabel.isEmpty ? nil : trimmedPlanLabel,
                url: effUrl,
                wire: effWire,
                costTier: effTier,
                models: models
            )
            saving = false
            if ok {
                dismiss()
            } else {
                localError = store.errorBanner ?? "Failed to create account."
            }
        }
    }
}

private struct EditPlanSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let existingPlan: UiPlanInfo?
    let defaultAccountId: String

    @State private var name: String
    @State private var accountId: String
    @State private var planLabel: String
    @State private var url: String
    @State private var wire: String
    @State private var needsKey: Bool
    @State private var keyName: String
    @State private var sessionHeader: String
    @State private var modelsText: String
    @State private var enabled: Bool
    @State private var priority: Int32
    @State private var costTier: String
    @State private var saving = false
    @State private var localError: String?

    init(existingPlan: UiPlanInfo?, defaultAccountId: String) {
        self.existingPlan = existingPlan
        self.defaultAccountId = defaultAccountId
        if let p = existingPlan {
            _name = State(initialValue: p.name)
            _accountId = State(initialValue: p.accountId)
            _planLabel = State(initialValue: p.planLabel)
            _url = State(initialValue: p.url)
            _wire = State(initialValue: p.wire)
            _needsKey = State(initialValue: p.needsKey)
            _keyName = State(initialValue: p.keyName)
            _sessionHeader = State(initialValue: p.sessionHeader ?? "")
            _modelsText = State(initialValue: p.models.joined(separator: ", "))
            _enabled = State(initialValue: p.enabled)
            _priority = State(initialValue: p.priority)
            _costTier = State(initialValue: p.costTier)
        } else {
            _name = State(initialValue: "")
            _accountId = State(initialValue: defaultAccountId)
            _planLabel = State(initialValue: "")
            _url = State(initialValue: "https://api.openai.com/v1")
            _wire = State(initialValue: "chat_completions")
            _needsKey = State(initialValue: true)
            _keyName = State(initialValue: "")
            _sessionHeader = State(initialValue: "")
            _modelsText = State(initialValue: "")
            _enabled = State(initialValue: true)
            _priority = State(initialValue: 80)
            _costTier = State(initialValue: "metered")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existingPlan == nil ? "Add Plan" : "Edit Plan (\(name))")
                .font(.title3.weight(.semibold))

            Form {
                if !store.accounts.isEmpty {
                    Picker("Account", selection: $accountId) {
                        ForEach(store.accounts, id: \.accountId) { acc in
                            Text(acc.label).tag(acc.accountId)
                        }
                    }
                    .onChange(of: accountId) { _, nextAccountId in
                        if let acc = store.accounts.first(where: { $0.accountId == nextAccountId }) {
                            keyName = acc.secretSlot
                            needsKey = acc.authKind == "api_key"
                        }
                    }
                }
                TextField("Plan ID (e.g. openai-promo)", text: $name)
                    .disabled(existingPlan != nil)
                TextField("Plan Label (e.g. Promo Credits)", text: $planLabel)
                TextField("Endpoint URL", text: $url)
                Picker("Wire Codec", selection: $wire) {
                    Text("Responses").tag("responses")
                    Text("Chat Completions").tag("chat_completions")
                    Text("Anthropic Messages (0.0.4)").tag("anthropic_messages")
                    Text("Google Gemini (0.0.4)").tag("google_gemini")
                }
                Picker("Cost Tier", selection: $costTier) {
                    Text("Local").tag("local")
                    Text("Free").tag("free")
                    Text("Promo").tag("promo")
                    Text("Subscription").tag("subscription")
                    Text("Metered").tag("metered")
                }
                Toggle("Enabled", isOn: $enabled)
                Toggle("Requires API Key", isOn: $needsKey)
                TextField("Secret Slot / Key Name", text: $keyName)
                TextField("Session Header (optional)", text: $sessionHeader)
                TextField("Models (comma-separated)", text: $modelsText)
            }
            .formStyle(.grouped)

            if let localError {
                Text(localError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save Plan") {
                    localError = nil
                    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if existingPlan == nil,
                       store.allPlansOrdered.contains(where: { $0.name == trimmedName }) {
                        localError = "A plan named '\(trimmedName)' already exists. Choose a distinct Plan ID or edit the existing plan."
                        return
                    }
                    saving = true
                    let models = modelsText
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    let sess = sessionHeader.trimmingCharacters(in: .whitespacesAndNewlines)
                    let selectedAccount = store.accounts.first(where: { $0.accountId == accountId })
                    let finalKeyName: String
                    if selectedAccount?.authKind == "none" && !needsKey {
                        finalKeyName = ""
                    } else if keyName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        finalKeyName = selectedAccount?.secretSlot ?? trimmedName
                    } else {
                        finalKeyName = keyName.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    Task {
                        let ok = await store.upsertPlan(
                            name: trimmedName,
                            accountId: accountId,
                            planLabel: planLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? trimmedName
                                : planLabel,
                            url: url,
                            wire: wire,
                            needsKey: needsKey,
                            keyName: finalKeyName,
                            sessionHeader: sess.isEmpty ? nil : sess,
                            models: models,
                            enabled: enabled,
                            priority: priority,
                            costTier: costTier
                        )
                        saving = false
                        if ok {
                            dismiss()
                        } else {
                            localError = store.errorBanner ?? "Failed to save plan."
                        }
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
        .frame(width: 520, height: 500)
        .onAppear {
            if existingPlan == nil, keyName.isEmpty,
               let acc = store.accounts.first(where: { $0.accountId == accountId }) {
                keyName = acc.secretSlot
                needsKey = acc.authKind == "api_key"
            }
        }
    }
}
