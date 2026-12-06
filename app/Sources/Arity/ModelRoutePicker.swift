import ArityCore
import SwiftUI

extension UiPlanRoute: Identifiable {
    public var id: String { preferenceKey }
    var selected: UiModelOption { endpoints.first { $0.spec == spec } ?? endpoints[0] }
    var openAIKey: Bool { account == "OpenAI" && !oauth }
}

/// The composer selects a model. Settings owns its ordered routes.
struct ModelRoutePicker: View {
    @Environment(AppStore.self) private var store
    @Binding var selection: String

    var body: some View {
        Menu {
            ForEach(store.pickerModelIDs, id: \.self) { model in
                let route = store.preferredRoute(for: model)
                Button {
                    if let route { selection = route.spec }
                } label: {
                    if selectedModel == model {
                        Label(model, systemImage: "checkmark")
                    } else {
                        Text(model)
                    }
                }
                .disabled(route == nil)
            }
            Divider()
            Button("Refresh Local Models") { Task { await store.refreshLocalModels() } }
        } label: {
            Text(label).lineLimit(1)
        }
        .accessibilityLabel("Model Picker")
        .accessibilityValue(label)
    }

    private var selectedModel: String { store.catalogModel(for: selection) }

    private var label: String {
        if selection.isEmpty { return "Choose model" }
        return shortModelName(selection)
    }
}

struct ModelRoutesSection: View {
    @Environment(AppStore.self) private var store
    @State private var selection = ""
    @State private var dragOrder: [UiPlanRoute]?
    @GestureState private var dragging: String?
    @FocusState private var focusedHandle: String?
    @State private var bounds: [String: CGRect] = [:]

    private var model: String {
        if store.modelIDs.contains(selection) { return selection }
        if let active = store.selectedSummary?.model, !active.isEmpty { return store.catalogModel(for: active) }
        return store.modelIDs.first ?? ""
    }

    private var routes: [UiPlanRoute] { store.routes(for: model) }

    private var next: UiPlanRoute? {
        (dragOrder ?? routes).first { $0.ready && $0.enabled }
    }

    var body: some View {
        Section("Models & Routes") {
            if model.isEmpty {
                Text("No models available").foregroundStyle(.secondary)
            } else {
                Picker("Model", selection: Binding(get: { model }, set: { selection = $0 })) {
                    ForEach(store.modelIDs, id: \.self) { Text($0).tag($0) }
                }
                LabeledContent("New chats use", value: next.map { "\($0.title) · \($0.allowance)" }
                               ?? "Enable a connected route to send")
                ForEach(dragOrder ?? routes) { route in
                    row(route).id(route.modelId + "/" + route.id)
                }
            }
            if let error = store.routeSaveError { Text(error).foregroundStyle(.secondary) }
        }
        .onChange(of: dragging) { _, source in
            if source == nil { dragOrder = nil }
        }
        .task {
            while !Task.isCancelled {
                await store.refreshRateLimits()
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
    }

    /// Why a route cannot send: a ChatGPT sign-in, a missing key, or a local server not answering.
    private func blocker(_ route: UiPlanRoute) -> String {
        if route.oauth { return "Sign in needed" }
        let keyed = route.endpoints.compactMap { wire in store.providers.first { $0.name == wire.provider } }
        if keyed.contains(where: { $0.needsKey && !store.hasKey($0.keyName) }) { return "Key needed" }
        return route.endpoints.contains(where: \.local) ? "Not reachable" : "Key needed"
    }

    private func row(_ route: UiPlanRoute) -> some View {
        let enabled = route.enabled
        let group = routes.filter { $0.enabled == enabled }
        let title = route.title
        return HStack(alignment: .top, spacing: 8) {
            VStack(spacing: 2) {
                ForEach(0..<3) { _ in
                    HStack(spacing: 2) {
                        ForEach(0..<3) { _ in Circle().frame(width: 3, height: 3) }
                    }
                }
            }
            .foregroundStyle(.secondary)
            .opacity(group.count > 1 ? 1 : 0.5)
            .frame(width: 40, height: 44)
            .contentShape(Rectangle())
            .focusable(group.count > 1)
            .focused($focusedHandle, equals: route.id)
            .onKeyPress(.upArrow) { step(route, in: group, by: -1); return .handled }
            .onKeyPress(.downArrow) { step(route, in: group, by: 1); return .handled }
            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .updating($dragging) { _, state, _ in state = route.id }
                .onChanged { drag in
                    guard group.count > 1 else { return }
                    var ordered = dragOrder ?? routes
                    guard let from = ordered.firstIndex(of: route),
                          let to = ordered.indices.first(where: { i in
                              guard ordered[i].enabled == enabled,
                                    let frame = bounds[ordered[i].id],
                                    frame.minY...frame.maxY ~= drag.location.y else { return false }
                              return i < from && drag.location.y <= frame.midY ||
                                     i > from && drag.location.y >= frame.midY
                          }) else { return }
                    ordered.insert(ordered.remove(at: from), at: to)
                    dragOrder = ordered
                }
                .onEnded { _ in
                    if let dragOrder, dragOrder != routes { store.saveRoutes(dragOrder) }
                    dragOrder = nil
                })
            .accessibilityLabel("Reorder \(title)")
            .help("Drag to reorder \(title)")
            .contextMenu {
                ForEach([-1, 1], id: \.self) { offset in
                    Button(offset < 0 ? "Move Up" : "Move Down") {
                        step(route, in: group, by: offset)
                    }
                    .disabled(offset < 0 ? route == group.first : route == group.last)
                }
            }
            .accessibilityAdjustableAction { direction in
                step(route, in: group, by: direction == .increment ? -1 : 1)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(title).fontWeight(.medium)
                Text(route.allowance).font(.callout).foregroundStyle(.secondary)
                if !route.ready {
                    Text(blocker(route)).font(.caption)
                }
                AllowanceUsage(route: route)
                RouteDetails(route: route, routes: routes)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Toggle("Use \(title) for \(route.modelId)", isOn: Binding(get: { enabled }, set: { on in
                guard enabled != on else { return }
                var ordered = routes.filter { $0.id != route.id }
                let index = on ? ordered.firstIndex { !$0.enabled } ?? ordered.endIndex : ordered.endIndex
                ordered.insert(route, at: index)
                store.saveRoutes(ordered, toggled: route)
            }))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
        }
        .padding(.vertical, 4)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bounds[route.id] = $0 }
    }

    private func step(_ route: UiPlanRoute, in group: [UiPlanRoute], by offset: Int) {
        guard let index = group.firstIndex(of: route), group.indices.contains(index + offset),
              let from = routes.firstIndex(of: route), let to = routes.firstIndex(of: group[index + offset]) else { return }
        var ordered = routes
        ordered.insert(ordered.remove(at: from), at: to)
        store.saveRoutes(ordered)
    }
}

private struct RouteDetails: View {
    @Environment(AppStore.self) private var store
    let route: UiPlanRoute
    let routes: [UiPlanRoute]
    @State private var expanded = false
    @State private var allowance = ""

    private func wire(_ endpoint: UiModelOption) -> String {
        let codec = store.providers.first { $0.name == endpoint.provider }?.wire
        switch codec {
        case "responses": return "Responses"
        case "chat_completions": return "Chat Completions"
        default: return codec ?? endpoint.provider
        }
    }

    private var active: UiModelOption { route.selected }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                if route.endpoints.count > 1 {
                    Picker("Wire protocol", selection: Binding(get: { active.spec }, set: { spec in
                        if let endpoint = route.endpoints.first(where: { $0.spec == spec }) {
                            store.saveRoutes(routes, preferredWire: endpoint)
                        }
                    })) {
                        ForEach(route.endpoints, id: \.spec) { endpoint in
                            Text(wire(endpoint) + (route.endpoints.filter { wire($0) == wire(endpoint) }.count > 1
                                ? " · " + endpoint.provider : "")).tag(endpoint.spec)
                        }
                    }
                }
                if route.complimentaryPool != nil {
                    Picker("Daily allowance", selection: Binding(
                        get: { store.allowanceValue(route, scope: "daily-tier") },
                        set: { store.setAllowance(route, scope: "daily-tier", value: $0) }
                    )) {
                        Text("Enrollment unknown").tag("")
                        Text("API billing only").tag("paid")
                        Text("Enrolled · tiers 1–2").tag("lower")
                        Text("Enrolled · tiers 3–5").tag("higher")
                    }
                    Text("Select the enrollment already active for this key’s project. This setting only tracks usage in Arity.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if !route.oauth && !route.openAIKey && route.selected.provider != "mlx" {
                    HStack {
                        TextField("Allowance for this model", text: $allowance)
                            .textFieldStyle(.roundedBorder)
                        Button("Save") {
                            store.setAllowance(route, scope: "model/" + route.modelId,
                                               value: allowance.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                        .disabled(allowance == store.allowanceValue(route, scope: "model/" + route.modelId))
                    }
                    .onAppear { allowance = store.allowanceValue(route, scope: "model/" + route.modelId) }
                }
                LabeledContent("Provider", value: active.provider)
            }
            .padding(.vertical, 4)
        } label: {
            Text("Wire · " + wire(active)).font(.caption).foregroundStyle(.secondary)
        }
        .controlSize(.small)
    }
}

private struct AllowanceUsage: View {
    let route: UiPlanRoute

    var body: some View {
        if route.meters.isEmpty && route.selected.provider != "mlx" {
            Text("Usage and reset unavailable").font(.caption).foregroundStyle(.secondary)
        }
        TimelineView(.periodic(from: .now, by: 10)) { clock in
            ForEach(route.meters, id: \.id) { meter in
                let counted = meter.source == "arity"
                let reset = meter.resetsAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
                if meter.limit > 0 {
                    ProgressView(value: Double(min(meter.used, meter.limit)), total: Double(meter.limit))
                        .accessibilityLabel(counted ? "Daily token usage in Arity" : meter.label)
                }
                if counted {
                    Text("\(meter.used.formatted()) / \(meter.limit.formatted()) tokens in Arity · Resets 00:00 UTC")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .help("Local usage across models in this daily pool. OpenAI determines which requests qualify.")
                } else {
                    let amount = meter.unit == "percent"
                        ? "\((Double(meter.used) * 100 / Double(max(meter.limit, 1))).formatted())% used"
                        : "\(meter.used.formatted()) / \(meter.limit.formatted())"
                    HStack {
                        Text("\(meter.label) · \(amount)")
                        Spacer()
                        Text(reset.map { $0 <= clock.date ? "Reset passed" : "Resets \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Reset unavailable")
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .help(meter.observedMs.map { "Last reported \(Date(timeIntervalSince1970: Double($0) / 1000).formatted())" } ?? "")
                }
            }
        }
    }
}
