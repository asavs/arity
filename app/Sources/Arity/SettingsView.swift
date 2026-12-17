import AppKit
import ArityCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var section = "Models"
    @State private var selection: String?
    @State private var planID: String?
    @State private var showAddProvider = false
    @State private var editing: UiProviderConfig?

    private var selectedProvider: Account? {
        guard section == "Providers", let selection else { return nil }
        return store.configuredAccounts.first { $0.id == selection && $0.plans.contains { $0.id == planID } }
    }

    var body: some View {
        let provider = selectedProvider
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if provider != nil {
                    Button {
                        selection = nil
                        planID = nil
                    } label: {
                        Label("Providers", systemImage: "chevron.left")
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut("[", modifiers: .command)
                    .accessibilityLabel("Back to Providers")
                } else if section == "Models", let title = selection {
                    Button(section) { self.selection = nil }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    Text(title).fontWeight(.medium).lineLimit(1)
                } else {
                    Text(section).fontWeight(.medium)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .frame(height: 52)
            Divider()
            HStack(spacing: 0) {
                sidebar
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if section == "Providers" {
                            if let provider, let plan = provider.plans.first(where: { $0.id == planID }) {
                                providerDetail(provider, plan: plan)
                            } else {
                                ProviderList(select: showPlan, add: { showAddProvider = true })
                            }
                        } else if let selection, store.modelIDs.contains(selection) {
                            ModelDetail(model: selection)
                        } else {
                            ModelCatalog { selection = $0 }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 40)
                    .padding(.vertical, 26)
                }
                .id([section, selection, planID])
            }
            if let message = store.routeSaveError ?? store.errorBanner {
                Text(message).font(.callout).foregroundStyle(.red).padding(8)
            }
        }
        .frame(minWidth: 820, idealWidth: 1040, minHeight: 440, idealHeight: 758)
        .onExitCommand { dismiss() }
        .background(scheme == .dark ? Color(red: 0.114, green: 0.114, blue: 0.122) : Color(nsColor: .windowBackgroundColor))
        .task {
            while !Task.isCancelled {
                await store.refreshRateLimits()
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
        .sheet(isPresented: $showAddProvider) {
            AddPlanSheet(open: showPlan).environment(store).presentationSizing(.fitted)
        }
        .sheet(item: $editing) { UpsertProviderSheet(existing: $0).environment(store) }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(["Models", "Providers"], id: \.self) { title in
                Button {
                    section = title
                    selection = nil
                    planID = nil
                } label: {
                    Text(title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(.primary.opacity(section == title ? 0.11 : 0), in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(section == title ? .isSelected : [])
            }
            Spacer()
            if let replay = store.replayCheckResult {
                Text(replay.ok ? "Replay verified · \(replay.threads) threads" : "Replay mismatch").font(.caption)
                    .foregroundStyle(replay.ok ? Color.secondary : .red)
            }
            Menu("Diagnostics") {
                Button("Verify Replay", systemImage: "checkmark.shield") {
                    Task { await store.runReplayCheck() }
                }
                .accessibilityIdentifier("verify-replay-button")
                Button("Reveal Data Directory", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: store.dataDirPath)])
                }
            }
            .menuStyle(.borderlessButton)
            .padding(.horizontal, 10)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 14)
        .frame(width: 190)
        .background(scheme == .dark ? Color(red: 0.137, green: 0.137, blue: 0.145) : Color(nsColor: .controlBackgroundColor))
    }

    private func showPlan(_ account: String, _ plan: String) {
        selection = account
        planID = plan
    }

    private func providerDetail(_ account: Account, plan: AccountPlan) -> some View {
        let meters = store.meters(forPlan: plan.id)
        let pools = account.id == "OpenAI" && !plan.oauth ? Set(meters.compactMap(\.dailyPool)) : []
        let models = store.coveredModels(for: plan, excludingPools: pools)
        return VStack(alignment: .leading, spacing: 18) {
            if account.id == "OpenAI" {
                OpenAIPlanDetail(plan: plan, meters: meters)
            } else {
                HStack(spacing: 9) {
                    BrandMark(name: account.id)
                    PlanName(title: plan.title == account.id ? account.displayName : plan.title, kind: plan.kind)
                        .font(.title3.weight(.semibold))
                }
                .frame(minHeight: 30)
                if plan.ready && !meters.isEmpty {
                    MeterList(meters: meters, style: PlanStyle(plan.title))
                } else if plan.ready && !plan.local {
                    UnreportedUsage(plan: plan)
                }
                PlanCredentials(plan: plan)
            }
            ForEach(plan.providers.filter { !$0.builtin }) { provider in
                HStack {
                    Text(provider.name).foregroundStyle(.secondary)
                    Spacer()
                    Button("Edit…") { editing = provider }
                }
            }
            if pools.isEmpty || !models.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    Text(pools.isEmpty ? "Covered models" : "Other models").fontWeight(.medium)
                    if models.isEmpty {
                        Text("No models listed").foregroundStyle(.secondary)
                    }
                    ForEach(models, id: \.modelId) { model in
                        HStack(spacing: 9) {
                            BrandMark(name: model.maker)
                            Text(model.modelId).textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }
}

private struct ProviderList: View {
    @Environment(AppStore.self) private var store
    let select: (String, String) -> Void
    let add: () -> Void
    @FocusState private var focused: String?
    @State private var hovered: String?

    var body: some View {
        let accounts = store.configuredAccounts
        HStack {
            Text("Providers").font(.title3.weight(.semibold))
            Spacer()
            Button("Add plan…", action: add)
        }
        .frame(height: 30)
        .padding(.bottom, 8)
        if accounts.isEmpty {
            Text("No plans configured").foregroundStyle(.secondary).padding(.top, 14)
        }
        ForEach(accounts) { account in
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    BrandMark(name: account.id)
                    Text(account.displayName).fontWeight(.semibold)
                }
                .frame(minHeight: 34)
                ForEach(account.plans) { plan in
                    Button { select(account.id, plan.id) } label: {
                        HStack(spacing: 14) {
                            access(plan)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.leading, 25)
                        .padding(.trailing, 6)
                        .background(.primary.opacity(hovered == plan.id || focused == plan.id ? 0.06 : 0),
                                    in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focused($focused, equals: plan.id)
                    .onHover { inside in hovered = inside ? plan.id : nil }
                    .accessibilityHint("Show \(account.displayName) plan details")
                }
            }
            .padding(.vertical, 7)
            Divider()
        }
    }

    private func access(_ plan: AccountPlan) -> some View {
        let meters = store.meters(forPlan: plan.id)
        return HStack(spacing: 0) {
            PlanName(title: plan.accessTitle, kind: plan.kind).frame(width: 150, alignment: .leading)
            if plan.ready && plan.local && meters.isEmpty {
                Spacer()
                Text("Running").foregroundStyle(.secondary)
            } else if plan.ready {
                let style = PlanStyle(plan.title)
                if meters.isEmpty {
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(plan.keyName == "opencode" ? "Shared key saved" : "Usage not reported")
                            .font(.caption).foregroundStyle(.secondary)
                        RemainingBar(meter: nil, color: style.color)
                    }
                    .padding(.vertical, 6)
                } else {
                    VStack(spacing: 10) {
                        ForEach(meters, id: \.id) { meter in
                            MeterSummary(meter: meter, color: style.color)
                        }
                    }
                    .padding(.vertical, 6)
                }
            } else {
                Spacer()
                Text(plan.oauth ? "Not signed in" : plan.local ? "Not reachable" : "Key needed")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .frame(minHeight: 32)
    }
}


private struct UnreportedUsage: View {
    let plan: AccountPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RemainingBar(meter: nil, color: PlanStyle(plan.title).color)
            Text("Usage not reported").font(.callout).foregroundStyle(.secondary)
        }
    }
}


private struct OpenAIPlanDetail: View {
    let plan: AccountPlan
    let meters: [UiMeter]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            let title = plan.openAITitle
            if let key = plan.keyName, !plan.oauth {
                KeyField(keyName: key, label: "API key", disconnectOpenCode: key == "opencode", apiTitle: title)
            } else {
                OpenAIHeading(title: title, kind: plan.kind)
            }
            if plan.oauth {
                PlanCredentials(plan: plan)
            } else {
                DailyAllowances(plan: plan, meters: meters)
                    .padding(.leading, 25)
            }
            let limits = meters.filter { $0.dailyPool == nil }
            if plan.ready && !limits.isEmpty {
                MeterList(meters: limits, style: PlanStyle(plan.title))
                    .padding(.leading, plan.oauth ? 0 : 25)
            } else if plan.ready && plan.oauth {
                UnreportedUsage(plan: plan)
            }
        }
    }
}

private struct OpenAIHeading: View {
    let title: String
    let kind: PlanKind?

    var body: some View {
        HStack(spacing: 9) {
            BrandMark(name: "OpenAI")
            PlanName(title: title, kind: kind).font(.title3.weight(.semibold))
        }
        .frame(minHeight: 30)
    }
}

private struct PlanCredentials: View {
    @Environment(AppStore.self) private var store
    let plan: AccountPlan

    var body: some View {
        if plan.oauth {
            HStack {
                if let account = store.codexAccount {
                    Label(account, systemImage: "person.crop.circle")
                        .lineLimit(1).truncationMode(.middle)
                        .accessibilityLabel("Signed in as \(account)")
                } else {
                    Text("Not signed in").foregroundStyle(.secondary)
                }
                Spacer()
                if store.signingInCodex {
                    ProgressView().controlSize(.small)
                    Button("Cancel sign-in") { store.cancelCodexLogin() }
                } else if store.codexAccount != nil {
                    Button("Sign Out") { Task { await store.signOutCodex() } }
                } else {
                    Button("Sign In") { store.signInCodex() }
                }
            }
        } else {
            if plan.local { local }
            if let key = plan.keyName {
                KeyField(keyName: key, label: "API key", disconnectOpenCode: key == "opencode")
            }
        }
    }

    private var local: some View {
        let url = plan.providers.first.flatMap { URL(string: $0.url) }
        let host = url.map { "\($0.host() ?? "")\($0.port.map { ":\($0)" } ?? "")" } ?? ""
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                PlanName(title: "Local inference", kind: plan.kind).font(.callout)
                Text(host).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Spacer()
            Text(plan.ready ? "Running" : "Not reachable").foregroundStyle(.secondary)
            RefreshLocalButton()
        }
    }
}

private struct AddPlanSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let open: (String, String) -> Void
    @State private var providerID: String?
    @State private var planID: String?
    @State private var custom = false

    var body: some View {
        if custom {
            UpsertProviderSheet(existing: nil)
        } else {
            let providers = store.accounts.filter { account in
                account.plans.contains { $0.providers.contains(where: \.builtin) }
            }
            let account = providers.first { $0.id == providerID }
            let plan = account?.plans.first { $0.id == planID }
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    if providerID != nil {
                        Button {
                            if planID != nil { planID = nil } else { providerID = nil }
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Back")
                        .keyboardShortcut("[", modifiers: .command)
                    }
                    Text("Add plan").font(.title3.weight(.semibold))
                    Spacer()
                    Button("Cancel") {
                        if plan?.oauth == true && store.signingInCodex { store.cancelCodexLogin() }
                        dismiss()
                    }.keyboardShortcut(.cancelAction)
                }
                if let account {
                    HStack(spacing: 9) {
                        BrandMark(name: account.id)
                        Text(account.displayName).fontWeight(.semibold)
                    }
                    if let plan {
                        if !plan.local && plan.accessTitle != "API key" {
                            PlanName(title: plan.accessTitle, kind: plan.kind)
                        }
                        if plan.keyName == "opencode" {
                            Text("Zen and Go use the same API key. Access depends on your OpenCode account.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        PlanCredentials(plan: plan)
                            .onChange(of: plan.ready) { _, ready in
                                if ready { finish(account.id, plan.id) }
                            }
                    } else {
                        let choices = account.displayPlans.filter { $0.providers.contains(where: \.builtin) }
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(choices) { choice in
                                SetupTile(title: choice.setupTitle(among: choices), manage: choice.ready) {
                                    if choice.kind == .subscription, let image = BrandMark.calendar {
                                        Image(nsImage: image).resizable().scaledToFit()
                                    } else {
                                        Image(systemName: choice.kind == .subscription ? "calendar.badge.clock" :
                                                choice.local ? "desktopcomputer" : "key")
                                            .resizable().scaledToFit()
                                    }
                                } action: {
                                    if choice.ready { finish(account.id, choice.id) }
                                    else { planID = choice.id }
                                }
                            }
                        }
                    }
                } else {
                    Text("Choose a provider").foregroundStyle(.secondary)
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(providers) { provider in
                            SetupTile(title: provider.displayName, wordmark: BrandMark.wordmarks[provider.id]) {
                                BrandMark(name: provider.id, size: 22)
                            } action: {
                                providerID = provider.id
                            }
                        }
                    }
                    Button("Custom endpoint…", systemImage: "server.rack") { custom = true }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
                if let error = store.errorBanner {
                    Text(error).foregroundStyle(.red).font(.callout)
                }
            }
            .padding(22)
            .frame(width: 480)
        }
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 2)

    private func finish(_ account: String, _ plan: String) {
        open(account, plan)
        dismiss()
    }
}

private struct SetupTile<Icon: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    var wordmark: (light: NSImage, dark: NSImage)?
    var manage = false
    @ViewBuilder let icon: () -> Icon
    let action: () -> Void
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                icon().frame(width: 22, height: 22).accessibilityHidden(true)
                if let wordmark {
                    Image(nsImage: scheme == .dark ? wordmark.dark : wordmark.light)
                        .renderingMode(.original).resizable().scaledToFit()
                        .frame(height: title == "Nous" ? 13 : 14)
                        .accessibilityHidden(true)
                } else {
                    Text(title).fontWeight(.medium)
                }
                if manage { Text("Manage").font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, minHeight: 78)
            .background(.primary.opacity(hovered || focused ? 0.1 : 0.05), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovered = $0 }
        .accessibilityLabel(manage ? "Manage \(title)" : title)
    }
}

private struct DailyAllowances: View {
    @Environment(AppStore.self) private var store
    let plan: AccountPlan
    let meters: [UiMeter]
    @State private var editingTier = false

    var body: some View {
        let tier = store.allowanceValue(planId: plan.id, scope: "daily-tier")
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Daily free tokens").fontWeight(.medium)
                Spacer()
                if tier.isEmpty || tier == "paid" {
                    Text(tier.isEmpty ? "Not configured" : "Paid only").foregroundStyle(.secondary)
                }
                Button { editingTier = true } label: {
                    Image(systemName: "slider.horizontal.3").frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Allowance settings")
                .help("Allowance settings")
                .popover(isPresented: $editingTier) {
                    Picker("Daily token allowance", selection: Binding(
                        get: { store.allowanceValue(planId: plan.id, scope: "daily-tier") },
                        set: { store.setAllowance(planId: plan.id, scope: "daily-tier", value: $0) }
                    )) {
                        Text("Unknown").tag("")
                        Text("Paid only").tag("paid")
                        Text("Tiers 1–2").tag("lower")
                        Text("Tiers 3–5").tag("higher")
                    }
                    .pickerStyle(.radioGroup)
                    .padding(16)
                }
            }
            ForEach(meters, id: \.id) { meter in
                if let pool = meter.dailyPool {
                    PoolDisclosure(planId: plan.id, pool: pool, meter: meter, color: PlanStyle(plan.title).color)
                }
            }
        }
    }
}

private struct PoolDisclosure: View {
    @Environment(AppStore.self) private var store
    let planId: String
    let pool: String
    let meter: UiMeter
    let color: Color
    @State private var expanded = false
    @State private var bounds: [String: CGRect] = [:]
    @State private var hovered: String?
    @GestureState private var dragging: String?
    @State private var preview: [String]?

    var body: some View {
        let models = preview ?? store.models(inPool: pool, planId: planId)
        DisclosureGroup(isExpanded: $expanded) {
            ForEach(models, id: \.self) { model in
                HStack(spacing: 8) {
                    if models.count > 1 {
                        ReorderGrip(title: model, items: models, item: model,
                                    active: hovered == model || dragging == model,
                                    hint: "Drag or use ↑/↓ to reorder this list only. Does not change usage or routing.") { target in
                            store.savePoolOrder(moving(model, to: target), pool: pool, planId: planId)
                        }
                        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                            .updating($dragging) { _, state, _ in state = model }
                            .onChanged { drag in
                                guard let target = reorderTarget(model, in: models, bounds: bounds, y: drag.location.y) else { return }
                                preview = moving(model, to: target)
                            }
                            .onEnded { _ in
                                if let preview { store.savePoolOrder(preview, pool: pool, planId: planId) }
                                preview = nil
                            })
                    } else {
                        Color.clear.frame(width: 24, height: 1)
                    }
                    BrandMark(name: "OpenAI")
                    Text(model)
                    Spacer()
                }
                .frame(minHeight: 36)
                .contentShape(Rectangle())
                .background(dragging == model ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
                .onHover { inside in
                    if inside { hovered = model } else if hovered == model { hovered = nil }
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bounds[model] = $0 }
            }
        } label: {
            HStack(spacing: 0) {
                Text("\(pool.capitalized) models")
                    .frame(width: 143, alignment: .leading)
                RemainingBar(meter: meter, color: color)
                Text("\(meter.remainingText) left").monospacedDigit().frame(width: 150, alignment: .trailing)
            }
            .font(.callout)
            .frame(minHeight: 34)
            .contentShape(Rectangle())
            .help(meter.usageHelp)
            .accessibilityHint(meter.usageHelp)
        }
        .onChange(of: dragging) { _, item in
            if item == nil { preview = nil }
        }
    }

    private func moving(_ model: String, to target: String) -> [String] {
        var models = preview ?? store.models(inPool: pool, planId: planId)
        guard let from = models.firstIndex(of: model), let to = models.firstIndex(of: target) else { return models }
        models.insert(models.remove(at: from), at: to)
        return models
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
    let disconnectOpenCode: Bool
    var apiTitle: String? = nil
    @State private var input = ""
    @State private var isSet = false
    @State private var replacing = false
    @State private var saving = false
    @State private var confirmingDisconnect = false

    var body: some View {
        Group {
            if let apiTitle {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        OpenAIHeading(title: apiTitle, kind: .apiKey).fixedSize()
                        Spacer(minLength: 0)
                        controls.frame(maxWidth: 340, alignment: .trailing)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        OpenAIHeading(title: apiTitle, kind: .apiKey)
                        controls.padding(.leading, 25)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    if isSet && !replacing || disconnectOpenCode {
                        Text(label).font(.callout)
                    }
                    if isSet && !replacing { Spacer() }
                    controls
                }
            }
        }
        .disabled(saving)
        .onAppear { isSet = store.hasKey(keyName) }
        if disconnectOpenCode && isSet && !replacing {
            Divider()
            Button("Disconnect OpenCode…", role: .destructive) { confirmingDisconnect = true }
                .buttonStyle(.plain)
                .foregroundStyle(.red)
                .disabled(saving)
                .alert("Disconnect OpenCode?", isPresented: $confirmingDisconnect) {
                    Button("Cancel", role: .cancel) {}
                    Button("Disconnect", role: .destructive, action: remove)
                } message: {
                    Text("Removes the saved OpenCode key from Arity on this Mac. Zen, Go and any other endpoints using this key will need it again. This won’t revoke the key or cancel a subscription.")
                }
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            if isSet && !replacing {
                Text("Saved").font(.caption).foregroundStyle(.secondary)
                Button("Replace…") { replacing = true }.controlSize(.small)
                if !disconnectOpenCode {
                    Button("Remove", action: remove).controlSize(.small)
                }
            } else {
                SecureField(label, text: $input, prompt: Text(disconnectOpenCode || apiTitle != nil ? "Paste key" : "Paste \(label)"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: apiTitle == nil ? nil : 165)
                    .onSubmit(save)
                if replacing {
                    Button("Cancel") {
                        input = ""
                        replacing = false
                    }
                    .controlSize(.small)
                }
                Button("Save", action: save)
                    .controlSize(.small)
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func remove() {
        saving = true
        Task {
            await store.setKey(keyName: keyName, key: "")
            isSet = store.hasKey(keyName)
            saving = false
        }
    }

    private func save() {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !saving else { return }
        saving = true
        Task {
            let saved = await store.setKey(keyName: keyName, key: value)
            saving = false
            guard saved else { return }
            replacing = false
            input = ""
            isSet = store.hasKey(keyName)
        }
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

            if let error = store.errorBanner {
                Text(error).foregroundStyle(.red).font(.callout)
            }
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
