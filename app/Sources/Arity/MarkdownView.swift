import AppKit
import SwiftUI

// Block-level Markdown for assistant messages, built on Foundation's own parser.
// `AttributedString(markdown:)` with `.full` syntax tags every run with a
// `presentationIntent` (the stack of blocks it sits in). We rebuild that stack
// into a tree, turn the tree into `MarkdownBlock`s and lay those out as SwiftUI.

// MARK: - Model

indirect enum MarkdownBlock: Sendable {
    case heading(level: Int, text: AttributedString)
    case paragraph(AttributedString)
    case list(ordered: Bool, items: [MarkdownListItem])
    case quote([MarkdownBlock])
    case code(language: String?, code: String)
    case table(MarkdownTable)
    case rule
}

struct MarkdownListItem: Sendable {
    var ordinal: Int
    /// `nil` for a plain item, otherwise whether a `- [ ]` / `- [x]` task is checked.
    var checked: Bool?
    var blocks: [MarkdownBlock]
}

struct MarkdownTable: Sendable {
    enum Alignment: Sendable { case leading, center, trailing }
    var alignments: [Alignment]
    var header: [AttributedString]
    var rows: [[AttributedString]]
}

// MARK: - Parser

enum MarkdownParser {
    /// Parses `source` into blocks. With `streaming`, the text is treated as an
    /// unfinished prefix: a half-typed closing fence is hidden and a fence that is
    /// open at the tail still shows up as an (empty) in-progress code block.
    static func parse(_ source: String, streaming: Bool = false) -> [MarkdownBlock] {
        var text = source
        if streaming { text = dropPartialFenceLine(text) }
        let fenceSource = text
        text = protectMath(text)

        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: true,
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard let attributed = try? AttributedString(markdown: text, options: options) else {
            return [.paragraph(AttributedString(source))]
        }

        let root = Node(kind: nil)
        var nodes: [Int: Node] = [:]
        var loose: Node?
        for run in attributed.runs {
            var slice = AttributedString(attributed[run.range])
            slice.presentationIntent = nil
            if let inline = run.inlinePresentationIntent, inline.contains(.code) {
                slice.swiftUI.backgroundColor = Color.primary.opacity(0.08)
            }

            guard let intent = run.presentationIntent else {
                // Text outside any block (not expected from `.full`); keep it visible.
                if loose == nil {
                    let node = Node(kind: .paragraph)
                    root.children.append(node)
                    loose = node
                }
                loose?.text.append(slice)
                continue
            }
            loose = nil
            var parent = root
            for component in intent.components.reversed() {
                if let existing = nodes[component.identity] {
                    parent = existing
                } else {
                    let node = Node(kind: component.kind)
                    parent.children.append(node)
                    nodes[component.identity] = node
                    parent = node
                }
            }
            parent.text.append(slice)
        }

        var blocks = convert(root.children)
        if streaming, let language = openFenceLanguage(fenceSource) {
            if case .code = blocks.last {} else {
                blocks.append(.code(language: language.isEmpty ? nil : language, code: ""))
            }
        }
        return blocks
    }

    private final class Node {
        let kind: PresentationIntent.Kind?
        var children: [Node] = []
        var text = AttributedString()
        init(kind: PresentationIntent.Kind?) { self.kind = kind }
    }

    private static func convert(_ nodes: [Node]) -> [MarkdownBlock] {
        nodes.flatMap(convert)
    }

    private static func convert(_ node: Node) -> [MarkdownBlock] {
        guard let kind = node.kind else { return convert(node.children) }
        switch kind {
        case .paragraph:
            return [.paragraph(node.text)]
        case let .header(level):
            return [.heading(level: level, text: node.text)]
        case .orderedList, .unorderedList:
            let ordered: Bool = if case .orderedList = kind { true } else { false }
            let items = node.children.map(listItem)
            return [.list(ordered: ordered, items: items)]
        case .listItem:
            return listItem(node).blocks
        case .blockQuote:
            return [.quote(convert(node.children))]
        case let .codeBlock(language):
            var code = String(node.text.characters)
            if code.hasSuffix("\n") { code.removeLast() }
            let hint = language?.trimmingCharacters(in: .whitespaces)
            return [.code(language: hint?.isEmpty == false ? hint : nil, code: code)]
        case .thematicBreak:
            return [.rule]
        case let .table(columns):
            return [.table(table(node, columns: columns))]
        case .tableHeaderRow, .tableRow, .tableCell:
            return convert(node.children) + (node.text.characters.isEmpty ? [] : [.paragraph(node.text)])
        @unknown default:
            let inner = convert(node.children)
            return node.text.characters.isEmpty ? inner : [.paragraph(node.text)] + inner
        }
    }

    private static func listItem(_ node: Node) -> MarkdownListItem {
        var ordinal = 1
        if case let .listItem(value) = node.kind { ordinal = value }
        var blocks = convert(node.children)
        if !node.text.characters.isEmpty { blocks.insert(.paragraph(node.text), at: 0) }

        // GitHub task-list items: Foundation leaves `[ ] ` / `[x] ` as literal text.
        var checked: Bool?
        if case var .paragraph(text) = blocks.first {
            let prefix = String(text.characters.prefix(4))
            if prefix == "[ ] " || prefix == "[x] " || prefix == "[X] " {
                checked = prefix != "[ ] "
                let end = text.characters.index(text.startIndex, offsetBy: 4)
                text.removeSubrange(text.startIndex..<end)
                blocks[0] = .paragraph(text)
            }
        }
        return MarkdownListItem(ordinal: ordinal, checked: checked, blocks: blocks)
    }

    private static func table(_ node: Node, columns: [PresentationIntent.TableColumn]) -> MarkdownTable {
        let alignments: [MarkdownTable.Alignment] = columns.map {
            switch $0.alignment {
            case .center: .center
            case .right: .trailing
            default: .leading
            }
        }
        func cells(_ row: Node) -> [AttributedString] {
            var out = Array(repeating: AttributedString(), count: columns.count)
            for cell in row.children {
                if case let .tableCell(index) = cell.kind, out.indices.contains(index) {
                    out[index] = cell.text
                }
            }
            return out
        }
        var header = Array(repeating: AttributedString(), count: columns.count)
        var rows: [[AttributedString]] = []
        for child in node.children {
            switch child.kind {
            case .tableHeaderRow: header = cells(child)
            case .tableRow: rows.append(cells(child))
            default: break
            }
        }
        return MarkdownTable(alignments: alignments, header: header, rows: rows)
    }

    // MARK: Math spans

    /// Math is not rendered, but `$…$` and `$$…$$` spans keep their source verbatim:
    /// every ASCII punctuation mark inside them is backslash-escaped, so `\vec{S}_t`
    /// does not turn `_` into emphasis or lose a backslash. Code fences and inline
    /// code spans are left alone. A `$` opens only when followed by a non-space and
    /// closes only after a non-space and not before a digit (so "$5 and $10" stays).
    static func protectMath(_ text: String) -> String {
        guard text.contains("$") else { return text }
        var out = ""
        out.reserveCapacity(text.utf8.count + 16)
        var inFence: (marker: Character, length: Int)?
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            if index > 0 { out.append("\n") }
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" || $0 == ">" })
            if let first = trimmed.first, first == "`" || first == "~" {
                let run = trimmed.prefix(while: { $0 == first }).count
                if run >= 3 {
                    if let fence = inFence {
                        if first == fence.marker, run >= fence.length,
                           trimmed.dropFirst(run).allSatisfy({ $0 == " " || $0 == "\t" }) {
                            inFence = nil
                        }
                    } else {
                        inFence = (first, run)
                    }
                    out.append(contentsOf: line)
                    continue
                }
            }
            if inFence != nil || !line.contains("$") {
                out.append(contentsOf: line)
            } else {
                out.append(protectMathInLine(Array(line)))
            }
        }
        return out
    }

    private static func protectMathInLine(_ chars: [Character]) -> String {
        var out = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count {
                out.append(c); out.append(chars[i + 1]); i += 2; continue
            }
            if c == "`" {
                // Copy an inline code span untouched.
                let run = chars[i...].prefix(while: { $0 == "`" }).count
                var j = i + run
                var closed = false
                while j < chars.count {
                    if chars[j] == "`" {
                        let close = chars[j...].prefix(while: { $0 == "`" }).count
                        if close == run { j += close; closed = true; break }
                        j += close
                    } else { j += 1 }
                }
                let end = closed ? j : i + run
                out.append(contentsOf: chars[i..<end]); i = end; continue
            }
            if c == "$" {
                let delimiter = (i + 1 < chars.count && chars[i + 1] == "$") ? 2 : 1
                let start = i + delimiter
                if start < chars.count, !chars[start].isWhitespace,
                   let end = mathClose(chars, from: start, delimiter: delimiter) {
                    out.append(contentsOf: chars[i..<start])
                    for ch in chars[start..<end] {
                        if ch.isASCII, ch.isPunctuation || ch.isSymbol { out.append("\\") }
                        out.append(ch)
                    }
                    out.append(contentsOf: chars[end..<(end + delimiter)])
                    i = end + delimiter
                    continue
                }
            }
            out.append(c)
            i += 1
        }
        return out
    }

    private static func mathClose(_ chars: [Character], from start: Int, delimiter: Int) -> Int? {
        var j = start
        while j < chars.count {
            if chars[j] == "\\" { j += 2; continue }
            if chars[j] == "$" {
                let isDouble = j + 1 < chars.count && chars[j + 1] == "$"
                if delimiter == 2 {
                    if isDouble { return j > start ? j : nil }
                } else if !isDouble, !chars[j - 1].isWhitespace,
                          !(j + 1 < chars.count && chars[j + 1].isNumber) {
                    return j
                }
                if isDouble { j += 2; continue }
            }
            j += 1
        }
        return nil
    }

    // MARK: Streaming tail helpers

    /// Hides a last line that is only the start of a closing fence (`` ` `` or `` `` ``),
    /// which would otherwise flash inside the code block until the third tick arrives.
    private static func dropPartialFenceLine(_ text: String) -> String {
        guard let lastBreak = text.lastIndex(of: "\n") else { return text }
        let tail = text[text.index(after: lastBreak)...].trimmingCharacters(in: .whitespaces)
        guard !tail.isEmpty, tail.count < 3, tail.allSatisfy({ $0 == "`" || $0 == "~" }) else { return text }
        return String(text[...lastBreak])
    }

    /// The info string of a fence still open at the end of `text`, if any.
    private static func openFenceLanguage(_ text: String) -> String? {
        var open: (marker: Character, length: Int, info: String)?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" || $0 == ">" })
            guard let first = trimmed.first, first == "`" || first == "~" else { continue }
            let run = trimmed.prefix(while: { $0 == first }).count
            guard run >= 3 else { continue }
            let rest = trimmed.dropFirst(run).trimmingCharacters(in: .whitespaces)
            if let current = open {
                if first == current.marker, run >= current.length, rest.isEmpty { open = nil }
            } else if !(first == "`" && rest.contains("`")) {
                open = (first, run, String(rest.split(separator: " ").first ?? ""))
            }
        }
        return open?.info
    }
}

// MARK: - Cache

/// Parsed blocks for finished messages, keyed by their full text.
@MainActor
enum MarkdownCache {
    private final class Entry {
        let blocks: [MarkdownBlock]
        init(_ blocks: [MarkdownBlock]) { self.blocks = blocks }
    }

    private static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 400
        return cache
    }()

    static func blocks(for text: String) -> [MarkdownBlock] {
        let key = text as NSString
        if let hit = cache.object(forKey: key) { return hit.blocks }
        let blocks = MarkdownParser.parse(text)
        cache.setObject(Entry(blocks), forKey: key)
        return blocks
    }
}

// MARK: - Views

/// A finished assistant message.
struct MarkdownView: View {
    let text: String

    var body: some View {
        MarkdownBlocksView(blocks: MarkdownCache.blocks(for: text), listDepth: 0)
            .textSelection(.enabled)
    }
}

/// The live tail of a streaming reply: re-parsed off the main thread, at most
/// about every 80 ms, so long replies keep scrolling smoothly.
struct StreamingMarkdownView: View {
    let text: String
    @State private var model = StreamingMarkdownModel()

    var body: some View {
        MarkdownBlocksView(blocks: model.blocks, listDepth: 0)
            .textSelection(.enabled)
            .onAppear { model.update(text) }
            .onChange(of: text) { _, newValue in model.update(newValue) }
    }
}

@MainActor
@Observable
private final class StreamingMarkdownModel {
    private(set) var blocks: [MarkdownBlock] = []
    @ObservationIgnored private var latest = ""
    @ObservationIgnored private var parsed: String?
    @ObservationIgnored private var worker: Task<Void, Never>?

    func update(_ text: String) {
        latest = text
        if blocks.isEmpty, text.utf8.count < 4_000 {
            // First paint: parse inline so the row never flashes empty.
            blocks = MarkdownParser.parse(text, streaming: true)
            parsed = text
            return
        }
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while let self, self.parsed != self.latest {
                let snapshot = self.latest
                let result = await Task.detached(priority: .userInitiated) {
                    MarkdownParser.parse(snapshot, streaming: true)
                }.value
                self.blocks = result
                self.parsed = snapshot
                try? await Task.sleep(for: .milliseconds(80))
            }
            self?.worker = nil
        }
    }
}

private struct MarkdownBlocksView: View {
    let blocks: [MarkdownBlock]
    let listDepth: Int
    var spacing: CGFloat = 10

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block, listDepth: listDepth)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let listDepth: Int

    var body: some View {
        switch block {
        case let .heading(level, text):
            Text(text)
                .font(headingFont(level))
                .foregroundStyle(level >= 5 ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, level <= 2 ? 6 : 2)

        case let .paragraph(text):
            Text(text)
                .font(.system(size: 15))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)

        case let .list(ordered, items):
            MarkdownListView(ordered: ordered, items: items, depth: listDepth)

        case let .quote(blocks):
            MarkdownBlocksView(blocks: blocks, listDepth: listDepth, spacing: 8)
                .foregroundStyle(.secondary)
                .padding(.leading, 14)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(.tertiary)
                        .frame(width: 3)
                }

        case let .code(language, code):
            MarkdownCodeBlock(language: language, code: code)

        case let .table(table):
            MarkdownTableView(table: table)

        case .rule:
            Divider()
                .padding(.vertical, 4)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: .system(size: 22, weight: .bold)
        case 2: .system(size: 19, weight: .semibold)
        case 3: .system(size: 17, weight: .semibold)
        default: .system(size: 15, weight: .semibold)
        }
    }
}

private struct MarkdownListView: View {
    let ordered: Bool
    let items: [MarkdownListItem]
    let depth: Int

    var body: some View {
        let digits = String(items.map(\.ordinal).max() ?? 1).count
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    marker(for: item)
                        .frame(minWidth: ordered ? CGFloat(digits) * 9 + 8 : 14, alignment: .trailing)
                    MarkdownBlocksView(blocks: item.blocks, listDepth: depth + 1, spacing: 6)
                }
            }
        }
    }

    @ViewBuilder
    private func marker(for item: MarkdownListItem) -> some View {
        if let checked = item.checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: 13))
                .foregroundStyle(checked ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        } else if ordered {
            Text("\(item.ordinal).")
                .font(.system(size: 15).monospacedDigit())
                .foregroundStyle(.secondary)
        } else {
            Text(["•", "◦", "▪︎"][depth % 3])
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.secondary)
        }
    }
}

private struct MarkdownCodeBlock: View {
    let language: String?
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language ?? "code")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Copy code")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)

            Divider().opacity(0.6)

            ScrollView(.horizontal) {
                Text(verbatim: code.isEmpty ? " " : code)
                    .font(.system(size: 13, design: .monospaced))
                    .lineSpacing(2)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(10)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator.opacity(0.6)))
    }
}

private struct MarkdownTableView: View {
    let table: MarkdownTable

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(table.header.enumerated()), id: \.offset) { column, text in
                    cell(text, column: column, header: true)
                }
            }
            ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                Divider()
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { column, text in
                        cell(text, column: column, header: false)
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator.opacity(0.8)))
    }

    private func cell(_ text: AttributedString, column: Int, header: Bool) -> some View {
        let alignment: Alignment = switch table.alignments[safe: column] ?? .leading {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
        return Text(text)
            .font(.system(size: 14, weight: header ? .semibold : .regular))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
            .background(header ? Color.primary.opacity(0.06) : Color.clear)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
