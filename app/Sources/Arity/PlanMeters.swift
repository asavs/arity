import ArityCore
import SwiftUI

struct BrandMark: View {
    let name: String

    private static let marks = Dictionary(uniqueKeysWithValues:
        ["OpenAI", "OpenCode", "Anthropic", "Google", "Gemini", "xAI"].compactMap { name -> (String, NSImage)? in
            guard let url = Bundle.main.url(forResource: name, withExtension: "svg", subdirectory: "Marks"),
                  let image = NSImage(contentsOf: url) else { return nil }
            image.isTemplate = true
            return (name, image)
        }
    )

    var body: some View {
        Group {
            if let mark = Self.marks[name] {
                Image(nsImage: mark).resizable().scaledToFit()
            } else if name == "This Mac" {
                Image(systemName: "desktopcomputer")
            } else {
                Text(String(name.prefix(1)).uppercased()).font(.caption.bold())
                    .frame(width: 16, height: 16).background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            }
        }
        .frame(width: 16, height: 16)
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

    var caption: String {
        source == "arity" ? "\(label) · \(id.split(separator: ":").last ?? "")" : label
    }
}

struct RemainingBar: View {
    let meter: UiMeter?
    let color: Color

    var body: some View {
        GeometryReader { proxy in
            if let remaining = meter?.fractionRemaining {
                RoundedRectangle(cornerRadius: 3).fill(color.opacity(0.22))
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3).fill(color).frame(width: proxy.size.width * remaining)
                    }
            } else {
                RoundedRectangle(cornerRadius: 3)
                    .fill(color.opacity(0.16))
                    .overlay {
                        Path { path in
                            for x in stride(from: -12, to: proxy.size.width, by: 6) {
                                path.move(to: CGPoint(x: x, y: proxy.size.height))
                                path.addLine(to: CGPoint(x: x + proxy.size.height, y: 0))
                            }
                        }
                        .stroke(color.opacity(0.65), lineWidth: 1.5)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }
        }
        .frame(height: 10)
        .accessibilityLabel(meter?.caption ?? "Usage")
        .accessibilityValue(meter?.remainingText ?? "Not reported")
    }
}

struct MeterList: View {
    let meters: [UiMeter]
    let style: PlanStyle
    var compact = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 10)) { clock in
            VStack(alignment: .leading, spacing: 10) {
                ForEach(meters, id: \.id) { meter in
                    VStack(alignment: .leading, spacing: 5) {
                        if compact {
                            HStack {
                                RemainingBar(meter: meter, color: style.color).frame(maxWidth: style.width)
                                Spacer(minLength: 0)
                                Text(meter.remainingText).monospacedDigit()
                            }
                            Text(meter.caption).foregroundStyle(.secondary)
                        } else {
                            HStack {
                                Text(meter.caption)
                                Spacer()
                                Text(meter.limit == 0 ? meter.remainingText : "\(meter.remainingText) left").monospacedDigit()
                            }
                            RemainingBar(meter: meter, color: style.color)
                        }
                        if meter.source == "arity" {
                            Text("Counted by Arity · resets 00:00 UTC")
                                .help("OpenAI decides which requests qualify.")
                        } else if let ms = meter.resetsAtMs {
                            let reset = Date(timeIntervalSince1970: Double(ms) / 1000)
                            Text(reset <= clock.date ? "Reset passed" : "Resets \(reset.formatted(date: .abbreviated, time: .shortened))")
                        }
                    }
                    .font(.caption)
                    .help(meter.observedMs.map { "Last reported \(Date(timeIntervalSince1970: Double($0) / 1000).formatted())" } ?? "")
                }
            }
        }
    }
}
