import ArityCore
import SwiftUI

extension UiModelRoutes {
    var maker: String {
        let family = modelId.split(separator: "-").first.map(String.init) ?? ""
        switch family {
        case "gpt", "o1", "o3", "o4", "codex": return "OpenAI"
        case "claude": return "Anthropic"
        case "gemini", "gemma": return "Google"
        case "grok": return "xAI"
        case "hermes": return "Nous"
        case "kimi": return "Moonshot AI"
        case "deepseek": return "DeepSeek"
        case "llama": return "Meta"
        case "mistral", "mixtral": return "Mistral"
        default: return family.hasPrefix("qwen") ? "Qwen" : "Other"
        }
    }

    func moving(_ source: String, to target: String) -> [UiPlanRoute]? {
        guard let from = routes.firstIndex(where: { $0.id == source }),
              let to = routes.firstIndex(where: { $0.id == target }),
              from != to, routes[from].enabled == routes[to].enabled else { return nil }
        var order = routes
        order.insert(order.remove(at: from), at: to)
        return order
    }
}

struct ModelCatalog: View {
    @Environment(AppStore.self) private var store
    @State private var query = ""
    @State private var searching = false
    let select: (String) -> Void

    var body: some View {
        let entries = store.routeCatalog.filter { query.isEmpty || $0.modelId.localizedCaseInsensitiveContains(query) }
        let groups = Dictionary(grouping: entries, by: \.maker)
        let makers = entries.map(\.maker).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Models").font(.title3.weight(.semibold))
                Spacer()
                CatalogSearch(query: $query, expanded: $searching)
                    .frame(width: 180, height: 24)
                Button {
                    query = ""
                    searching.toggle()
                } label: {
                    Image(systemName: searching ? "xmark.circle.fill" : "magnifyingglass")
                        .foregroundStyle(.secondary).frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("f")
                .accessibilityLabel(searching ? "Clear search" : "Find model")
            }
            .frame(height: 30)
            HStack(spacing: 0) {
                Text("Model").frame(width: 175, alignment: .leading)
                Text("Plan priority")
            }
            .font(.callout).foregroundStyle(.secondary)
            .frame(height: 32)
            ForEach(makers, id: \.self) { maker in
                HStack(spacing: 9) {
                    BrandMark(name: maker == "Google" ? "Gemini" : maker)
                    Text(maker).fontWeight(.semibold)
                }
                .padding(.top, 8).frame(height: 40)
                ForEach(groups[maker] ?? [], id: \.modelId) { entry in
                    CatalogRow(entry: entry) { select(entry.modelId) }
                }
            }
            if entries.isEmpty {
                Text("No models found").foregroundStyle(.secondary).padding(.vertical)
            }
        }
    }
}

private struct CatalogRow: View {
    @Environment(AppStore.self) private var store
    let entry: UiModelRoutes
    let select: () -> Void
    @State private var hovered: String?
    @State private var bounds: [String: CGRect] = [:]
    @GestureState private var drag: Drag?

    private struct Drag {
        let source: String
        let target: String?
        let offset: CGFloat
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: select) {
                Text(entry.modelId).lineLimit(2).truncationMode(.middle)
                    .frame(width: 140, alignment: .leading)
                    .padding(.leading, 25).padding(.trailing, 10)
                    .frame(minHeight: 38).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(entry.modelId)
            ViewThatFits(in: .horizontal) {
                segments
                ScrollView(.horizontal) { segments }
            }
            .layoutPriority(1)
            Spacer(minLength: 6)
            if let route = entry.routes.first(where: { $0.id == hovered }), drag == nil {
                Text(description(route)).font(.callout).lineLimit(1).foregroundStyle(.primary)
                    .allowsHitTesting(false)
            } else if entry.preferredSpec == nil {
                Text(store.unavailableReason(entry)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Button(action: select) {
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    .frame(width: 30, height: 38, alignment: .trailing).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show \(entry.modelId) plans")
        }
        .frame(minHeight: 38)
        .zIndex(drag == nil ? 0 : 1)
    }

    private func description(_ route: UiPlanRoute) -> String {
        let status: String
        if !route.enabled { status = "Off" }
        else if !route.ready { status = store.blocker(route) }
        else if let meter = route.meters.first, meter.limit > 0 { status = "\(meter.remainingText) left · \(meter.caption)" }
        else { status = route.allowance }
        return "\(route.displayTitle) · \(status)"
    }

    private var segments: some View {
        HStack(spacing: 6) {
            ForEach(entry.routes) { route in
                segment(route).zIndex(drag?.source == route.id ? 1 : 0)
            }
        }
    }

    private func segment(_ route: UiPlanRoute) -> some View {
        let style = PlanStyle(route.title)
        let lifted = drag?.source == route.id
        let focused = hovered == route.id && drag == nil
        let movable = entry.routes.contains { $0.id != route.id && $0.enabled == route.enabled }
        let target = drag?.target == route.id
        return RemainingBar(meter: route.meters.first, color: style.color)
        .frame(width: style.width)
        .opacity(lifted ? 0.12 : !route.enabled ? 0.4 : route.ready ? 1 : 0.7)
        .overlay {
            if lifted {
                RoundedRectangle(cornerRadius: 4).strokeBorder(style.color, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
            } else if focused || target {
                RoundedRectangle(cornerRadius: 5).stroke(style.color, lineWidth: 1.5).padding(-2)
            }
        }
        .frame(height: 36)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hovered = route.id } else if hovered == route.id { hovered = nil }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bounds[route.id] = $0 }
        .overlay {
            if lifted, let drag {
                VStack(spacing: 5) {
                    HStack(spacing: 5) {
                        BrandMark(name: route.account)
                        PlanName(title: route.displayTitle, kind: store.planKind(for: route))
                            .font(.callout.weight(.medium)).lineLimit(1)
                    }
                    RemainingBar(meter: route.meters.first, color: style.color)
                }
                    .frame(width: max(style.width, 142))
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.18)))
                    .shadow(radius: 4, y: 2).offset(x: drag.offset, y: -38)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            if drag?.target == route.id, let drag {
                Capsule().fill(Color.accentColor).frame(width: 3, height: 30)
                    .overlay(alignment: .top) { Circle().fill(Color.accentColor).frame(width: 7, height: 7) }
                    .offset(x: (style.width / 2 + 5) * (drag.offset < 0 ? -1 : 1))
            }
        }
        .gesture(reorder(route), isEnabled: movable)
        .accessibilityLabel(description(route))
        .help(description(route))
    }

    private func target(_ route: UiPlanRoute, at x: CGFloat) -> String? {
        let group = entry.routes.filter { $0.enabled == route.enabled }
        guard let index = group.firstIndex(where: { $0.id == route.id }) else { return nil }
        return group.prefix(index).first { x <= (bounds[$0.id]?.midX ?? -.infinity) }?.id
            ?? group.dropFirst(index + 1).last { x >= (bounds[$0.id]?.midX ?? .infinity) }?.id
    }

    private func reorder(_ route: UiPlanRoute) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .updating($drag) { value, state, _ in
                guard abs(value.translation.height) < 44 else { state = nil; return }
                state = Drag(source: route.id, target: target(route, at: value.location.x), offset: value.translation.width)
            }
            .onEnded { value in
                guard abs(value.translation.height) < 44,
                      let destination = target(route, at: value.location.x),
                      let ordered = entry.moving(route.id, to: destination) else { return }
                store.saveRoutes(ordered)
            }
    }
}

struct ModelDetail: View {
    @Environment(AppStore.self) private var store
    let model: String

    var body: some View {
        let maker = store.routeCatalog.first { $0.modelId == model }?.maker ?? "Other"
        HStack(spacing: 9) {
            BrandMark(name: maker == "Google" ? "Gemini" : maker)
            Text(model).font(.title3.weight(.semibold))
            Text(maker).foregroundStyle(.secondary)
        }
        .frame(height: 30)
        RouteOrderList(model: model)
    }
}
