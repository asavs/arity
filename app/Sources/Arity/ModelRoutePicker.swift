import ArityCore
import SwiftUI

extension UiPlanRoute: Identifiable {
    public var id: String { preferenceKey }
    var selected: UiModelOption { endpoints.first { $0.spec == spec } ?? endpoints[0] }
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

/// One model's routes in send order, shown when its row is expanded in Settings. Drag handles
/// appear only where there is something to reorder, and wire pickers only where a route has
/// more than one wire.
struct RouteOrderList: View {
    @Environment(AppStore.self) private var store
    let model: String
    @State private var dragOrder: [UiPlanRoute]?
    @GestureState private var dragging: String?
    @FocusState private var focusedHandle: String?
    @State private var bounds: [String: CGRect] = [:]

    private var routes: [UiPlanRoute] { store.routes(for: model) }

    private var next: UiPlanRoute? {
        (dragOrder ?? routes).first { $0.ready && $0.enabled }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if routes.count > 1 {
                HStack(alignment: .firstTextBaseline) {
                    Text("New chats use").foregroundStyle(.secondary)
                    Text(next?.title ?? "Enable a connected route to send")
                        .fontWeight(.medium)
                }
                .font(.callout)
            }
            ForEach(dragOrder ?? routes) { route in
                row(route).id(route.modelId + "/" + route.id)
            }
            if let error = store.routeSaveError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .onChange(of: dragging) { _, source in
            if source == nil { dragOrder = nil }
        }
    }

    private func row(_ route: UiPlanRoute) -> some View {
        let enabled = route.enabled
        let group = routes.filter { $0.enabled == enabled }
        let title = route.title
        return HStack(alignment: .center, spacing: 8) {
            if group.count > 1 {
                handle(route, in: group, title: title)
            } else if routes.count > 1 {
                Color.clear.frame(width: 24, height: 1)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                Text(route.ready ? route.allowance : store.blocker(route))
                    .font(.caption).foregroundStyle(.secondary)
                if route.endpoints.count > 1 {
                    WirePicker(route: route, routes: routes)
                }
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
            .controlSize(.mini)
            .labelsHidden()
        }
        .opacity(enabled ? 1 : 0.6)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bounds[route.id] = $0 }
    }

    private func handle(_ route: UiPlanRoute, in group: [UiPlanRoute], title: String) -> some View {
        let enabled = route.enabled
        return VStack(spacing: 2) {
            ForEach(0..<3) { _ in
                HStack(spacing: 2) {
                    ForEach(0..<3) { _ in Circle().frame(width: 3, height: 3) }
                }
            }
        }
        .foregroundStyle(.secondary)
        .frame(width: 24, height: 32)
        .contentShape(Rectangle())
        .focusable()
        .focused($focusedHandle, equals: route.id)
        .onKeyPress(.upArrow) { step(route, in: group, by: -1); return .handled }
        .onKeyPress(.downArrow) { step(route, in: group, by: 1); return .handled }
        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .updating($dragging) { _, state, _ in state = route.id }
            .onChanged { drag in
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
        .help("Drag or use ↑/↓ to reorder \(title)")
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
    }

    private func step(_ route: UiPlanRoute, in group: [UiPlanRoute], by offset: Int) {
        guard let index = group.firstIndex(of: route), group.indices.contains(index + offset),
              let from = routes.firstIndex(of: route), let to = routes.firstIndex(of: group[index + offset]) else { return }
        var ordered = routes
        ordered.insert(ordered.remove(at: from), at: to)
        store.saveRoutes(ordered)
    }
}

/// Responses or Chat Completions, for a route reachable over more than one wire.
private struct WirePicker: View {
    @Environment(AppStore.self) private var store
    let route: UiPlanRoute
    let routes: [UiPlanRoute]

    private func wire(_ endpoint: UiModelOption) -> String {
        let codec = store.providers.first { $0.name == endpoint.provider }?.wire
        switch codec {
        case "responses": return "Responses"
        case "chat_completions": return "Chat Completions"
        default: return codec ?? endpoint.provider
        }
    }

    var body: some View {
        Picker("Wire", selection: Binding(get: { route.selected.spec }, set: { spec in
            if let endpoint = route.endpoints.first(where: { $0.spec == spec }) {
                store.saveRoutes(routes, preferredWire: endpoint)
            }
        })) {
            ForEach(route.endpoints, id: \.spec) { endpoint in
                Text(wire(endpoint) + (route.endpoints.filter { wire($0) == wire(endpoint) }.count > 1
                    ? " · " + endpoint.provider : "")).tag(endpoint.spec)
            }
        }
        .pickerStyle(.segmented)
        .controlSize(.small)
        .fixedSize()
    }
}

/// Usage windows as bars: locally counted daily tokens and windows the provider reported.
struct MeterList: View {
    let meters: [UiMeter]

    private func compact(_ value: UInt64) -> String {
        Int(clamping: value).formatted(.number.notation(.compactName))
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 10)) { clock in
            VStack(alignment: .leading, spacing: 6) {
                ForEach(meters, id: \.id) { meter in
                    let counted = meter.source == "arity"
                    let reset = meter.resetsAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
                    VStack(alignment: .leading, spacing: 2) {
                        if meter.limit > 0 {
                            ProgressView(value: Double(min(meter.used, meter.limit)), total: Double(meter.limit))
                                .controlSize(.small)
                                .accessibilityLabel(counted ? "Daily token usage in Arity" : meter.label)
                        }
                        if counted {
                            let pool = meter.id.split(separator: ":").last.map { " · \($0)" } ?? ""
                            Text("\(compact(meter.used)) / \(compact(meter.limit)) daily tokens\(pool) · resets 00:00 UTC")
                                .help("Counted locally across models in this pool. OpenAI decides which requests qualify.")
                        } else {
                            let amount = meter.unit == "percent"
                                ? "\((Double(meter.used) * 100 / Double(max(meter.limit, 1))).formatted(.number.precision(.fractionLength(0))))% used"
                                : "\(compact(meter.used)) / \(compact(meter.limit))"
                            HStack {
                                Text("\(meter.label) · \(amount)")
                                Spacer()
                                Text(reset.map { $0 <= clock.date ? "Reset passed" : "Resets \($0.formatted(date: .omitted, time: .shortened))" } ?? "")
                            }
                            .help(meter.observedMs.map { "Last reported \(Date(timeIntervalSince1970: Double($0) / 1000).formatted())" } ?? "")
                        }
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }
        }
    }
}
