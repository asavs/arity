import ArityCore
import SwiftUI

struct PlanName: View {
    let title: String
    let kind: PlanKind?

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
            if let kind {
                let subscription = kind == .subscription
                let label = subscription ? "Subscription" : "API key"
                Group {
                    if subscription, let image = BrandMark.calendar {
                        Image(nsImage: image).resizable().frame(width: 14, height: 14)
                    } else {
                        Image(systemName: subscription ? "calendar.badge.clock" : "key")
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .help(label)
                .accessibilityLabel(label)
                .accessibilityHidden(title.localizedCaseInsensitiveContains(label))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct BrandMark: View {
    @Environment(\.colorScheme) private var scheme
    let name: String
    var size: CGFloat = 16
    static let calendar: NSImage? = {
        guard let url = Bundle.main.url(forResource: "Subscription", withExtension: "svg", subdirectory: "Marks"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        return image
    }()

    private static func load(_ name: String, theme: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Marks/\(theme)") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }

    private static let marks = assets(["OpenAI", "OpenCode", "Anthropic", "Google", "Gemini", "xAI", "Nous"])
    static let wordmarks = assets(["OpenAI", "OpenCode", "Nous"], suffix: "-text")

    private static func assets(_ names: [String], suffix: String = "") -> [String: (light: NSImage, dark: NSImage)] {
        var images: [String: (NSImage, NSImage)] = [:]
        for name in names {
            let asset = (name == "Nous" ? "nousresearch" : name.lowercased()) + suffix
            guard let light = load(asset, theme: "light") else { continue }
            images[name] = (light, asset == "nousresearch" ? light : load(asset, theme: "dark") ?? light)
        }
        return images
    }

    var body: some View {
        Group {
            if let mark = Self.marks[name] {
                Image(nsImage: scheme == .dark ? mark.dark : mark.light)
                    .renderingMode(.original).resizable().scaledToFit()
                    .background(name == "Nous" && scheme == .dark ? Color.white : .clear,
                                in: RoundedRectangle(cornerRadius: size * 0.16))
            } else if name == "This Mac" {
                Image(systemName: "desktopcomputer").resizable().scaledToFit()
            } else {
                Text(String(name.prefix(1)).uppercased()).font(.caption.bold())
                    .frame(width: 16, height: 16).background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct PlanStyle {
    let width: CGFloat
    let color: Color

    init(_ title: String) {
        switch title.components(separatedBy: " · ")[0] {
        case "ChatGPT": (width, color) = (225, Color(red: 0.04, green: 0.52, blue: 1))
        case "OpenCode Zen": (width, color) = (126, Color(red: 0.46, green: 0.45, blue: 1))
        case "OpenCode Go": (width, color) = (150, .mint)
        case "OpenAI API key": (width, color) = (87, Color(red: 0.39, green: 0.82, blue: 1))
        case "This Mac": (width, color) = (126, .teal)
        case "Nous": (width, color) = (126, .orange)
        default: (width, color) = (126, .purple)
        }
    }
}

extension UiMeter {
    var fractionRemaining: Double? {
        guard limit > 0 else { return nil }
        return Double(limit - min(used, limit)) / Double(limit)
    }

    var remainingText: String {
        guard let fractionRemaining else { return "Not reported" }
        if unit == "percent" { return fractionRemaining.formatted(.percent.precision(.fractionLength(0))) }
        let format = IntegerFormatStyle<UInt64>.number.notation(.compactName)
        let remaining = limit - min(used, limit)
        return "\(remaining.formatted(format)) of \(limit.formatted(format))"
    }

    var dailyPool: String? {
        guard source == "arity" else { return nil }
        switch id {
        case "daily:small": return "small"
        case "daily:standard": return "standard"
        default: return nil
        }
    }

    var caption: String {
        guard let dailyPool else { return label }
        return "\(dailyPool.capitalized) models · daily free tokens"
    }

    var usageHelp: String {
        var text = source == "arity" ? "Local estimate · \(caption)" : caption
        if let ms = resetsAtMs {
            let reset = Date(timeIntervalSince1970: Double(ms) / 1000)
            text += reset <= Date() ? " · Reset passed" : " · Resets \(reset.formatted(date: .abbreviated, time: .shortened))"
        }
        return text
    }
}

struct MeterSummary: View {
    let meter: UiMeter
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(meter.caption).foregroundStyle(.secondary)
                Spacer()
                Text(meter.limit == 0 ? meter.remainingText : "\(meter.remainingText) left")
                    .monospacedDigit().fixedSize()
            }
            RemainingBar(meter: meter, color: color)
        }
        .font(.caption)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(meter.caption)
        .accessibilityValue(meter.remainingText)
        .accessibilityHint(meter.usageHelp)
        .help(meter.usageHelp)
    }
}

struct RemainingBar: View {
    let meter: UiMeter?
    let color: Color

    var body: some View {
        GeometryReader { proxy in
            if let remaining = meter?.fractionRemaining {
                RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.26))
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3).fill(color).frame(width: proxy.size.width * remaining)
                    }
            } else {
                RoundedRectangle(cornerRadius: 4)
                    .fill(color.opacity(0.28))
                    .overlay {
                        Path { path in
                            for x in stride(from: -12, to: proxy.size.width, by: 8) {
                                path.move(to: CGPoint(x: x, y: proxy.size.height))
                                path.addLine(to: CGPoint(x: x + proxy.size.height, y: 0))
                            }
                        }
                        .stroke(color.opacity(0.43), lineWidth: 1)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
        }
        .frame(height: 12)
        .accessibilityLabel(meter?.caption ?? "Usage")
        .accessibilityValue(meter?.remainingText ?? "Not reported")
    }
}

struct MeterList: View {
    let meters: [UiMeter]
    let style: PlanStyle

    var body: some View {
        TimelineView(.periodic(from: .now, by: 10)) { clock in
            VStack(alignment: .leading, spacing: 10) {
                ForEach(meters, id: \.id) { meter in
                    VStack(alignment: .leading, spacing: 5) {
                        MeterSummary(meter: meter, color: style.color)
                        if let observed = meter.observedMs {
                            Text("Reported \(Date(timeIntervalSince1970: Double(observed) / 1000).formatted())")
                        }
                        if meter.source != "arity", let ms = meter.resetsAtMs {
                            let reset = Date(timeIntervalSince1970: Double(ms) / 1000)
                            Text(reset <= clock.date ? "Reset passed" : "Resets \(reset.formatted(date: .abbreviated, time: .shortened))")
                        }
                    }
                    .font(.caption)
                }
            }
        }
    }
}
