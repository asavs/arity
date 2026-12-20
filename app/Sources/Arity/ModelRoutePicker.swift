import ArityCore
import SwiftUI

extension UiPlanRoute: Identifiable {
    public var id: String { preferenceKey }
    var displayTitle: String {
        guard title == account || title.hasPrefix("\(account) · ") else { return title }
        return Account.displayName(for: account) + title.dropFirst(account.count)
    }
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
    @State private var hoveredRow: String?
    @State private var bounds: [String: CGRect] = [:]
    @State private var details: String?

    private var routes: [UiPlanRoute] { store.routes(for: model) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text("Plan priority").fontWeight(.medium).frame(width: 318, alignment: .leading)
                Text("Remaining").font(.callout).foregroundStyle(.secondary)
            }
            .padding(.top, 12).frame(height: 52)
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
        let title = route.displayTitle
        return HStack(alignment: .center, spacing: 8) {
            if group.count > 1 {
                handle(route, in: group, title: title)
            } else {
                Color.clear.frame(width: 24, height: 1)
            }
            BrandMark(name: route.account)
            VStack(alignment: .leading, spacing: 3) {
                PlanName(title: title, kind: store.planKind(for: route))
                    .font(.body.weight(.medium)).foregroundStyle(Color.primary)
                if !enabled {
                    Text("Off")
                } else if !route.ready {
                    Text(store.blocker(route))
                } else if route.meters.count == 1, let meter = route.meters.first {
                    Text(meter.caption)
                } else if route.meters.isEmpty {
                    Text(route.allowance)
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(width: 254, alignment: .leading)
            if route.meters.isEmpty {
                let style = PlanStyle(route.title)
                RemainingBar(meter: nil, color: style.color).frame(maxWidth: style.width)
                Spacer(minLength: 0)
                Text("Not reported").font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 6) {
                    ForEach(route.meters, id: \.id) { meter in
                        HStack {
                            let style = PlanStyle(route.title)
                            RemainingBar(meter: meter, color: style.color).frame(maxWidth: style.width)
                            Spacer(minLength: 0)
                            if route.meters.count > 1 { Text(meter.caption).foregroundStyle(.secondary) }
                            Text(meter.remainingText).monospacedDigit().fixedSize()
                        }
                    }
                }
                .font(.callout)
            }
            Button { details = route.id } label: {
                Image(systemName: "info.circle").foregroundStyle(.secondary).frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title) details and settings")
            .popover(isPresented: Binding(get: { details == route.id }, set: { if !$0 { details = nil } })) {
                routeDetails(route)
            }
        }
        .padding(.vertical, 10)
        .frame(minHeight: 70)
        .background(dragging == route.id ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .opacity(enabled ? 1 : 0.6)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hoveredRow = route.id } else if hoveredRow == route.id { hoveredRow = nil }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bounds[route.id] = $0 }
    }

    private func routeDetails(_ route: UiPlanRoute) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Use \(route.displayTitle) for \(model)", isOn: Binding(get: { route.enabled }, set: { on in
                guard route.enabled != on else { return }
                var ordered = routes.filter { $0.id != route.id }
                let index = on ? ordered.firstIndex { !$0.enabled } ?? ordered.endIndex : ordered.endIndex
                ordered.insert(route, at: index)
                details = nil
                store.saveRoutes(ordered, toggled: route)
            }))
            .toggleStyle(.switch)
            .controlSize(.small)
            Text(route.allowance).font(.callout).foregroundStyle(.secondary)
            if route.endpoints.count > 1 {
                WirePicker(route: route, routes: routes)
            }
            if !route.meters.isEmpty {
                Divider()
                MeterList(meters: route.meters, style: PlanStyle(route.title))
            }
        }
        .frame(width: 310, alignment: .leading)
        .padding(16)
    }

    private func handle(_ route: UiPlanRoute, in group: [UiPlanRoute], title: String) -> some View {
        let items = group.map(\.id)
        return ReorderGrip(title: title, items: items, item: route.id,
                           active: hoveredRow == route.id || dragging == route.id,
                           hint: "Drag or use ↑/↓ to reorder \(title)") { target in
            guard let entry = store.routeCatalog.first(where: { $0.modelId == model }),
                  let ordered = entry.moving(route.id, to: target) else { return }
            store.saveRoutes(ordered)
        }
        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .updating($dragging) { _, state, _ in state = route.id }
            .onChanged { drag in
                var ordered = dragOrder ?? routes
                let current = ordered.filter { $0.enabled == route.enabled }.map(\.id)
                guard let target = reorderTarget(route.id, in: current, bounds: bounds, y: drag.location.y),
                      let from = ordered.firstIndex(where: { $0.id == route.id }),
                      let to = ordered.firstIndex(where: { $0.id == target }) else { return }
                ordered.insert(ordered.remove(at: from), at: to)
                dragOrder = ordered
            }
            .onEnded { _ in
                if let dragOrder, dragOrder.map(\.id) != routes.map(\.id) { store.saveRoutes(dragOrder) }
                dragOrder = nil
            })
    }
}

func reorderTarget(_ item: String, in items: [String], bounds: [String: CGRect], y: CGFloat) -> String? {
    guard let from = items.firstIndex(of: item) else { return nil }
    for (index, id) in items.enumerated() {
        guard let frame = bounds[id], frame.minY...frame.maxY ~= y else { continue }
        if index < from && y <= frame.midY || index > from && y >= frame.midY { return id }
    }
    return nil
}

struct ReorderGrip: View {
    let title: String
    let items: [String]
    let item: String
    let active: Bool
    let hint: String
    let move: (String) -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 2) {
            ForEach(0..<3) { _ in
                HStack(spacing: 2) {
                    ForEach(0..<2) { _ in Circle().frame(width: 3, height: 3) }
                }
            }
        }
        .foregroundStyle(.secondary)
        .opacity(active || focused || contrast == .increased ? 1 : 0.32)
        .frame(width: 24, height: 32)
        .contentShape(Rectangle())
        .focusable()
        .focused($focused)
        .onKeyPress(.upArrow) { step(-1); return .handled }
        .onKeyPress(.downArrow) { step(1); return .handled }
        .accessibilityLabel("Reorder \(title)")
        .accessibilityHint(hint)
        .help(hint)
        .contextMenu {
            Button("Move Up") { step(-1) }.disabled(items.first == item)
            Button("Move Down") { step(1) }.disabled(items.last == item)
        }
        .accessibilityAdjustableAction { step($0 == .increment ? -1 : 1) }
    }

    private func step(_ offset: Int) {
        guard let index = items.firstIndex(of: item), items.indices.contains(index + offset) else { return }
        move(items[index + offset])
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
