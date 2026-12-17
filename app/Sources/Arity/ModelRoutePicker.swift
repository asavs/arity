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

struct RouteOrderList: View {
    @Environment(AppStore.self) private var store
    let model: String
    @State private var dragOrder: [UiPlanRoute]?
    @GestureState private var dragging: String?
    @FocusState private var focusedHandle: String?
    @State private var bounds: [String: CGRect] = [:]

    private var routes: [UiPlanRoute] { store.routes(for: model) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text("Plan priority").fontWeight(.medium).frame(width: 318, alignment: .leading)
                Text("Remaining").font(.callout).foregroundStyle(.secondary)
            }
            .padding(.top, 16).frame(height: 60)
            ForEach(dragOrder ?? routes) { route in
                Divider()
                row(route).id(route.modelId + "/" + route.id)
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
            } else {
                Color.clear.frame(width: 24, height: 1)
            }
            BrandMark(name: route.account)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                Text(route.ready ? route.allowance : store.blocker(route))
                    .font(.caption).foregroundStyle(.secondary)
                if route.endpoints.count > 1 {
                    WirePicker(route: route, routes: routes)
                }
            }
            .frame(width: 254, alignment: .leading)
            if route.meters.isEmpty {
                let style = PlanStyle(route.title)
                RemainingBar(meter: nil, color: style.color).frame(maxWidth: style.width)
                Spacer(minLength: 0)
                Text("Not reported").font(.callout).foregroundStyle(.secondary)
            } else {
                MeterList(meters: route.meters, style: PlanStyle(route.title), compact: true)
                    .frame(maxWidth: .infinity)
            }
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
        .padding(.vertical, 14)
        .frame(minHeight: 80)
        .background(dragging == route.id ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .opacity(enabled ? 1 : 0.6)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bounds[route.id] = $0 }
    }

    private func handle(_ route: UiPlanRoute, in group: [UiPlanRoute], title: String) -> some View {
        let enabled = route.enabled
        return VStack(spacing: 2) {
            ForEach(0..<3) { _ in
                HStack(spacing: 2) {
                    ForEach(0..<2) { _ in Circle().frame(width: 3, height: 3) }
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
        .pickerStyle(.menu)
        .controlSize(.small)
        .frame(maxWidth: 230, alignment: .leading)
    }
}
