import AppKit
import ArityCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var section = "Models"
    @State private var selection: String?
    @State private var openAISection: OpenAISection?
    @State private var showAddProvider = false
    @State private var editing: UiProviderConfig?

    private var selectedProvider: Account? {
        guard section == "Providers", let selection else { return nil }
        return store.accounts.first { $0.id == selection }
    }

    var body: some View {
        let provider = selectedProvider
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if provider?.id == "OpenAI" {
                    let parent = openAISection == nil ? "Providers" : "OpenAI"
                    Button {
                        if openAISection == nil { selection = nil } else { openAISection = nil }
                    } label: {
                        Label(parent, systemImage: "chevron.left")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back to \(parent)")
                } else if let title = section == "Providers" ? provider?.id : selection {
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
                            if let provider, provider.id == "OpenAI" {
                                if let openAISection {
                                    VStack(alignment: .leading, spacing: 20) {
                                        ForEach(provider.plans(in: openAISection)) { plan in
                                            OpenAIPlanDetail(plan: plan)
                                        }
                                    }
                                } else {
                                    OpenAIHub(account: provider) { openAISection = $0 }
                                }
                            } else if let provider {
                                providerDetail(provider)
                            } else {
                                ProviderList(select: { selection = $0 }, add: { showAddProvider = true })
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
                .id([section, selection, openAISection?.rawValue])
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
        .sheet(isPresented: $showAddProvider) { UpsertProviderSheet(existing: nil).environment(store) }
        .sheet(item: $editing) { UpsertProviderSheet(existing: $0).environment(store) }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(["Models", "Providers"], id: \.self) { title in
                Button {
                    section = title
                    selection = nil
                    openAISection = nil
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

    private func providerDetail(_ account: Account) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 9) {
                BrandMark(name: account.id)
                Text(account.id).font(.title3.weight(.semibold))
                Spacer()
                Circle().fill(account.connected ? Color.green : .secondary).frame(width: 7, height: 7)
                Text(account.connected ? "Connected" : "Not connected").foregroundStyle(.secondary)
                if account.custom, let provider = account.plans.first?.providers.first {
                    Button("Edit…") { editing = provider }
                }
            }
            .frame(minHeight: 30)
            ForEach(account.plans) { plan in
                PlanRow(account: account, plan: plan)
                Divider()
            }
            ForEach(account.keyNames, id: \.self) { keyName in
                KeyField(keyName: keyName, label: account.keyLabel(keyName),
                         disconnectOpenCode: account.id == "OpenCode" && keyName == "opencode")
            }
        }
    }
}

private struct ProviderList: View {
    @Environment(AppStore.self) private var store
    let select: (String) -> Void
    let add: () -> Void

    var body: some View {
        HStack {
            Text("Providers").font(.title3.weight(.semibold))
            Spacer()
            Button("Add provider…", action: add)
        }
        .frame(height: 30)
        .padding(.bottom, 8)
        ForEach(store.accounts) { account in
            Button { select(account.id) } label: {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 9) {
                        BrandMark(name: account.id)
                        Text(account.id).fontWeight(.semibold)
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 34)
                    let plans = account.id == "OpenAI" ? OpenAISection.allCases.flatMap { account.plans(in: $0) } : account.plans
                    ForEach(plans) { plan in
                        access(plan).padding(.leading, 25)
                    }
                }
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Show \(account.id) settings")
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
                    RemainingBar(meter: nil, color: style.color)
                    Text("Usage not reported").foregroundStyle(.secondary).frame(width: 150, alignment: .trailing)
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

private extension AccountPlan {
    var accessTitle: String {
        if local { return "Local inference" }
        if oauth { return "ChatGPT" }
        if title.hasPrefix("OpenAI API key") { return String(openAITitle.dropFirst("OpenAI ".count)) }
        if title.hasPrefix("OpenCode ") { return String(title.dropFirst("OpenCode ".count)) }
        return keyed ? "API key" : "Endpoint"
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

private struct OpenAIHub: View {
    let account: Account
    let select: (OpenAISection) -> Void

    var body: some View {
        OpenAIHeading(title: account.id, kind: nil).padding(.bottom, 16)
        ForEach(OpenAISection.allCases, id: \.self) { section in
            let plans = account.plans(in: section)
            if !plans.isEmpty {
                Divider()
                Button { select(section) } label: {
                    HStack(spacing: 10) {
                        PlanName(title: section.rawValue, kind: plans.first?.kind).fontWeight(.medium)
                        Spacer()
                        Text(plans.contains(where: \.ready) ? "Connected" : section == .api ? "Key needed" : "Not signed in")
                            .font(.callout).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct OpenAIPlanDetail: View {
    @Environment(AppStore.self) private var store
    let plan: AccountPlan

    var body: some View {
        let meters = store.meters(forPlan: plan.id)
        VStack(alignment: .leading, spacing: 18) {
            let title = plan.openAITitle
            if let key = plan.providers.first(where: \.needsKey)?.keyName, !plan.oauth {
                KeyField(keyName: key, label: "API key", disconnectOpenCode: false, apiTitle: title)
            } else {
                OpenAIHeading(title: title, kind: plan.kind)
            }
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
                        Button("Cancel") { store.cancelCodexLogin() }
                    } else if store.codexAccount != nil {
                        Button("Sign Out") { Task { await store.signOutCodex() } }
                    } else {
                        Button("Sign In") { store.signInCodex() }
                    }
                }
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

private struct PlanRow: View {
    @Environment(AppStore.self) private var store
    let account: Account
    let plan: AccountPlan

    var body: some View {
        let meters = store.meters(forPlan: plan.id)
        VStack(alignment: .leading, spacing: 6) {
            if plan.local {
                local
            } else {
                HStack {
                    if account.custom {
                        PlanName(title: plan.providers.first?.url ?? "", kind: plan.kind)
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    } else {
                        PlanName(title: plan.accessTitle, kind: plan.kind).fontWeight(.medium)
                    }
                    Spacer()
                    if !plan.ready {
                        status(plan.keyed ? "No key" : "Not reachable", ready: false)
                    }
                }
            }
            if !meters.isEmpty {
                MeterList(meters: meters, style: PlanStyle(plan.title))
            } else if plan.ready && !plan.local {
                UnreportedUsage(plan: plan)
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
            status(plan.ready ? "Ready · \(store.readyModelCount(account)) models" : "Not reachable", ready: plan.ready)
            RefreshLocalButton()
        }
    }

    private func status(_ text: String, ready: Bool) -> some View {
        Text(text).font(.caption).foregroundStyle(ready ? Color.green : Color.secondary)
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
                    Image(systemName: "key").foregroundStyle(.secondary).frame(width: 14)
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
