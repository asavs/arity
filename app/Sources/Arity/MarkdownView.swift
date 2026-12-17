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
    /// A `$$…$$` / `\[…\]` equation on its own line, shown centered.
    case displayMath(AttributedString)
    /// A display "equation" that is mostly words (`\text{If } … \implies \text{…}`),
    /// shown as an indented line of body text.
    case displayText(AttributedString)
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
        text = protectMath(text, streaming: streaming)

        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: true,
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard let attributed = try? AttributedString(markdown: text, including: \.arity, options: options) else {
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
            let isDisplay = !node.text.runs.isEmpty
                && node.text.runs.allSatisfy { $0[MathDisplayAttribute.self] == true }
            if isDisplay {
                if isMostlyWords(node.text) {
                    return [.displayText(styleMath(node.text, size: MarkdownStyle.bodySize))]
                }
                return [.displayMath(styleMath(node.text, size: MarkdownStyle.displayMathSize))]
            }
            return [.paragraph(styleMath(node.text, size: MarkdownStyle.bodySize))]
        case let .header(level):
            let size = MarkdownStyle.headingSize(level)
            return [.heading(level: level, text: styleMath(node.text, size: size, weight: MarkdownStyle.headingWeight(level)))]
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

    /// Whether at least 60% of a display equation's visible characters are words
    /// (`\text{…}`, names, numbers) rather than symbols.
    private static func isMostlyWords(_ text: AttributedString) -> Bool {
        var words = 0, total = 0
        for run in text.runs {
            let count = text[run.range].characters.filter { !$0.isWhitespace }.count
            total += count
            if run[MathWordAttribute.self] == true { words += count }
        }
        return total > 0 && Double(words) >= Double(total) * 0.6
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
        func cells(_ row: Node, header: Bool) -> [AttributedString] {
            var out = Array(repeating: AttributedString(), count: columns.count)
            for cell in row.children {
                if case let .tableCell(index) = cell.kind, out.indices.contains(index) {
                    out[index] = styleMath(cell.text, size: MarkdownStyle.tableSize, weight: header ? .semibold : .regular)
                }
            }
            return out
        }
        var header = Array(repeating: AttributedString(), count: columns.count)
        var rows: [[AttributedString]] = []
        for child in node.children {
            switch child.kind {
            case .tableHeaderRow: header = cells(child, header: true)
            case .tableRow: rows.append(cells(child, header: false))
            default: break
            }
        }
        return MarkdownTable(alignments: alignments, header: header, rows: rows)
    }

    /// Draws math runs (`math` / `mathDisplay`) in STIX Two Math, scaled to match
    /// SF's x-height at the given point size, and `script` runs smaller and raised
    /// or lowered. Word-like runs (`mathWord`) keep the surrounding font. Math takes
    /// on the emphasis around it: `weight` is the block's own weight (headings, table
    /// headers), and bold or italic Markdown applies on top.
    private static func styleMath(_ text: AttributedString, size: CGFloat, weight: Font.Weight = .regular)
        -> AttributedString {
        var styled = text
        for run in text.runs {
            let script = run[MathScriptAttribute.self]
            let isMath = run[MathSpanAttribute.self] == true || run[MathDisplayAttribute.self] == true
            guard isMath || script != nil else { continue }
            let intent = run.inlinePresentationIntent ?? []
            let runWeight: Font.Weight = intent.contains(.stronglyEmphasized) ? .bold : weight
            let italic = intent.contains(.emphasized)

            if run[MathWordAttribute.self] == true {
                if script != nil {
                    var font = Font.system(size: (size * 0.75).rounded(), weight: runWeight)
                    if italic { font = font.italic() }
                    styled[run.range].swiftUI.font = font
                }
            } else {
                let mathSize = (size * MarkdownStyle.mathScale * (script == nil ? 1 : 0.72)).rounded()
                let mathFont = Font.custom(MarkdownStyle.mathFont, fixedSize: mathSize)
                if runWeight == .regular, !italic {
                    styled[run.range].swiftUI.font = mathFont
                } else {
                    // STIX Two Math has a single weight. Letters and digits switch to
                    // STIX Two Text, which has bold and italic faces; operators and
                    // arrows (which it lacks) stay in the math font.
                    var textFont = Font.custom(MarkdownStyle.mathTextFont, fixedSize: mathSize).weight(runWeight)
                    if italic { textFont = textFont.italic() }
                    var start = run.range.lowerBound
                    var startIsLetter: Bool?
                    var index = start
                    while index < run.range.upperBound {
                        let isLetter = text.characters[index].unicodeScalars.first.map {
                            $0.properties.isAlphabetic || $0.properties.numericType != nil
                        } ?? false
                        if let startIsLetter, startIsLetter != isLetter {
                            styled[start..<index].swiftUI.font = startIsLetter ? textFont : mathFont
                            start = index
                        }
                        startIsLetter = isLetter
                        index = text.characters.index(after: index)
                    }
                    styled[start..<run.range.upperBound].swiftUI.font = startIsLetter == true ? textFont : mathFont
                }
            }
            if let script {
                styled[run.range].swiftUI.baselineOffset = scriptOffset(script, size: size)
            }
        }
        return styled
    }

    /// How far a script is raised or lowered. From macOS 26 text blocks use a fixed
    /// line height, so scripts can sit where they read best; before that, a script
    /// that reaches past the line's own ascent or descent makes its line taller, so
    /// it is kept within them.
    private static func scriptOffset(_ script: MathScriptAttribute.Value, size: CGFloat) -> CGFloat {
        if #available(macOS 26, *) {
            return script == .sup ? size * 0.38 : -size * 0.18
        }
        return script == .sup ? size * 0.27 : -size * 0.06
    }

    // MARK: Math spans

    /// Rewrites math spans (`$…$`, `$$…$$`, `\(…\)`, `\[…\]`) through `MathConverter`
    /// into Unicode plus extended attributes. A span the converter cannot handle keeps
    /// its source verbatim, with every ASCII punctuation mark escaped so `_` never
    /// becomes emphasis. An equation alone on its line (or a multi-line `$$` / `\[`
    /// block) becomes its own display paragraph. Code fences and inline code spans
    /// are left alone. A `$` opens only when followed by a non-space and closes only
    /// after a non-space and not before a digit (so "$5 and $10" stays text).
    ///
    /// With `streaming`, a span still open at the very end of the text (its closing
    /// delimiter has not arrived yet) is shown as math too, with open groups closed.
    static func protectMath(_ text: String, streaming: Bool = false) -> String {
        guard text.contains("$") || text.contains("\\(") || text.contains("\\[") else { return text }
        var out: [String] = []
        var inFence: (marker: Character, length: Int)?
        var display: (opener: String, closer: String, indent: String, body: [String])?
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (lineIndex, line) in lines.enumerated() {
            let indent = String(line.prefix(while: { $0 == " " || $0 == "\t" || $0 == ">" }))
            let trimmed = line.dropFirst(indent.count).trimmingCharacters(in: .whitespaces)

            if var block = display {
                if let close = trimmed.range(of: block.closer) {
                    block.body.append(String(trimmed[..<close.lowerBound]))
                    out.append(displayMath(block.body.joined(separator: " "), indent: block.indent,
                                           opener: block.opener, closer: block.closer))
                    display = nil
                } else {
                    block.body.append(trimmed)
                    display = block
                }
                continue
            }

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
                    out.append(String(line))
                    continue
                }
            }
            if inFence != nil {
                out.append(String(line))
                continue
            }

            // An equation alone on its line, or the opening line of a multi-line one.
            var handled = false
            for (opener, closer) in [("$$", "$$"), ("\\[", "\\]")] where trimmed.hasPrefix(opener) {
                let rest = trimmed.dropFirst(opener.count)
                if let close = rest.range(of: closer) {
                    let body = rest[..<close.lowerBound]
                    if !body.isEmpty, rest[close.upperBound...].allSatisfy({ $0 == " " }) {
                        out.append(displayMath(String(body), indent: indent, opener: opener, closer: closer))
                        handled = true
                    }
                } else {
                    display = (opener, closer, indent, [String(rest)])
                    handled = true
                }
                break
            }
            if handled { continue }

            if line.contains("$") || line.contains("\\(") || line.contains("\\[") {
                out.append(protectMathInLine(Array(line), atTail: streaming && lineIndex == lines.count - 1))
            } else {
                out.append(String(line))
            }
        }
        if let block = display {
            // Still open (usually mid-stream): show what has arrived so far.
            out.append(displayMath(closeOpenGroups(block.body.joined(separator: " ")), indent: block.indent,
                                   opener: block.opener, closer: ""))
        }
        return out.joined(separator: "\n")
    }

    /// A display equation as its own paragraph (blank lines around it, keeping the
    /// list or quote indentation), or its escaped source if it cannot be converted.
    private static func displayMath(_ latex: String, indent: String, opener: String, closer: String) -> String {
        if let markdown = MathConverter.markdown(for: latex, display: true) {
            return "\(indent)\n\(indent)\(markdown)\n\(indent)"
        }
        return indent + MathConverter.escape(opener + latex + closer)
    }

    /// Inline math as converted Markdown, or its escaped source as a fallback.
    private static func inlineMath(_ latex: String, opener: String, closer: String) -> String {
        MathConverter.markdown(for: latex, display: false) ?? MathConverter.escape(opener + latex + closer)
    }

    /// Makes a partial span parseable: drops a dangling `\\`, `^` or `_` and closes
    /// any `{` still open.
    static func closeOpenGroups(_ latex: String) -> String {
        var text = latex
        while let last = text.last, last == "\\" || last == "^" || last == "_" || last == " " {
            text.removeLast()
        }
        var depth = 0
        var escaped = false
        for ch in text {
            if escaped { escaped = false; continue }
            if ch == "\\" { escaped = true } else if ch == "{" { depth += 1 } else if ch == "}" { depth -= 1 }
        }
        return text + String(repeating: "}", count: max(0, depth))
    }

    private static func protectMathInLine(_ chars: [Character], atTail: Bool = false) -> String {
        var out = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count {
                let next = chars[i + 1]
                if next == "(" || next == "[" {
                    let closer: Character = next == "(" ? ")" : "]"
                    var j = i + 2
                    while j + 1 < chars.count, !(chars[j] == "\\" && chars[j + 1] == closer) { j += 1 }
                    if j + 1 < chars.count, j > i + 2 {
                        out += inlineMath(String(chars[(i + 2)..<j]), opener: "\\\(next)", closer: "\\\(closer)")
                        i = j + 2
                        continue
                    }
                    if atTail, i + 2 < chars.count {
                        out += inlineMath(closeOpenGroups(String(chars[(i + 2)...])), opener: "\\\(next)", closer: "")
                        break
                    }
                }
                out.append(c); out.append(next); i += 2; continue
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
                    let marker = String(repeating: "$", count: delimiter)
                    out += inlineMath(String(chars[start..<end]), opener: marker, closer: marker)
                    i = end + delimiter
                    continue
                }
                // Mid-stream: the closing `$` has not arrived. Only spans that look
                // like LaTeX and do not start with a digit, so prose like "$5 or
                // $10_000" stays as written.
                if atTail, start < chars.count, !chars[start].isWhitespace, !chars[start].isNumber {
                    let rest = String(chars[start...])
                    if !rest.contains("$"), rest.contains(where: { "\\^_{".contains($0) }) {
                        out += inlineMath(closeOpenGroups(rest), opener: String(repeating: "$", count: delimiter), closer: "")
                        break
                    }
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
            ForEach(MarkdownIdentity.identified(blocks), id: \.id) { entry in
                MarkdownBlockView(block: entry.block, listDepth: listDepth)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Content-derived identities so a block keeps its view state (an expanded code
/// block's "Copied" feedback, a table's edge fades) when an earlier block is
/// inserted or a later block streams in. Positional `id: \.offset` re-identified
/// every block after the change.
private enum MarkdownIdentity {
    struct Entry {
        let id: String
        let block: MarkdownBlock
    }

    static func identified(_ blocks: [MarkdownBlock]) -> [Entry] {
        var counts: [String: Int] = [:]
        return blocks.map { block in
            let seed = seed(for: block)
            let occurrence = counts[seed, default: 0]
            counts[seed] = occurrence + 1
            return Entry(id: "\(seed)#\(occurrence)", block: block)
        }
    }

    private static func seed(for block: MarkdownBlock) -> String {
        var hasher = Hasher()
        hash(block, into: &hasher)
        return String(hasher.finalize(), radix: 16)
    }

    private static func hash(_ block: MarkdownBlock, into hasher: inout Hasher) {
        switch block {
        case let .heading(level, text):
            hasher.combine(1)
            hasher.combine(level)
            hash(text, into: &hasher)
        case let .paragraph(text):
            hasher.combine(2)
            hash(text, into: &hasher)
        case let .list(ordered, items):
            hasher.combine(3)
            hasher.combine(ordered)
            for item in items {
                hasher.combine(item.ordinal)
                hasher.combine(item.checked)
                for child in item.blocks { hash(child, into: &hasher) }
            }
        case let .quote(blocks):
            hasher.combine(4)
            for child in blocks { hash(child, into: &hasher) }
        case let .code(language, code):
            hasher.combine(5)
            hasher.combine(language)
            hasher.combine(code)
        case let .table(table):
            hasher.combine(6)
            for cell in table.header { hash(cell, into: &hasher) }
            for row in table.rows {
                for cell in row { hash(cell, into: &hasher) }
            }
        case .rule:
            hasher.combine(7)
        case let .displayMath(text):
            hasher.combine(8)
            hash(text, into: &hasher)
        case let .displayText(text):
            hasher.combine(9)
            hash(text, into: &hasher)
        }
    }

    private static func hash(_ text: AttributedString, into hasher: inout Hasher) {
        hasher.combine(String(text.characters))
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
                .frame(maxWidth: MarkdownStyle.proseWidth, alignment: .leading)
                .padding(.top, level <= 2 ? 6 : 2)

        case let .paragraph(text):
            Text(text)
                .font(.system(size: MarkdownStyle.bodySize))
                .evenLineHeight(MarkdownStyle.bodyLineHeight)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: MarkdownStyle.proseWidth, alignment: .leading)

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

        case let .displayMath(text):
            Text(text)
                .font(.system(size: MarkdownStyle.displayMathSize))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: MarkdownStyle.proseWidth, alignment: .center)
                .padding(.vertical, 2)

        case let .displayText(text):
            Text(text)
                .font(.system(size: MarkdownStyle.bodySize))
                .evenLineHeight(MarkdownStyle.bodyLineHeight)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: MarkdownStyle.proseWidth - 24, alignment: .leading)
                .padding(.leading, 24)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        .system(size: MarkdownStyle.headingSize(level), weight: MarkdownStyle.headingWeight(level))
    }
}

/// Point sizes shared by the parser (for script offsets) and the views.
enum MarkdownStyle {
    static let bodySize: CGFloat = 15
    static let tableSize: CGFloat = 14
    /// Line pitch of body text: SF's natural 19pt at 15pt plus 2pt of spacing.
    static let bodyLineHeight: CGFloat = 21
    /// Line pitch of table cells: SF's natural pitch at 14pt.
    static let tableLineHeight: CGFloat = 17
    static let displayMathSize: CGFloat = 16
    /// Longest line for running text: about 90 characters at 15pt, against about
    /// 110 across the full 760pt chat column. Tables and code blocks still use the
    /// full column.
    static let proseWidth: CGFloat = 620
    /// STIX Two Math ships with macOS and covers every symbol and accent we emit.
    static let mathFont = "STIXTwoMath-Regular"
    /// The text companion of STIX Two Math, for bold and italic math letters.
    static let mathTextFont = "STIXTwoText"
    /// STIX's x-height is about 10% smaller than SF Pro's.
    static let mathScale: CGFloat = 1.1

    static func headingWeight(_ level: Int) -> Font.Weight {
        level <= 1 ? .bold : .semibold
    }

    static func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: 22
        case 2: 19
        case 3: 17
        default: 15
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
    @ScaledMetric(relativeTo: .caption) private var codeFontSize: CGFloat = 13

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
                    .font(.system(size: codeFontSize, design: .monospaced))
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

/// Tables that fit the chat column render at their natural width. Wider ones
/// scroll sideways, each column capped at a readable width with long cells
/// wrapping inside it, instead of squeezing every column to a few words.
private struct MarkdownTableView: View {
    let table: MarkdownTable
    /// Per-column width for the scrolling layout: the widest cell's single-line
    /// width plus padding, clamped to `minColumn…maxColumn`, but never narrower than
    /// the column's longest word, so identifiers such as `Player_Intentional_Action`
    /// are not broken.
    private let scrollingWidths: [CGFloat]

    private static let maxColumn: CGFloat = 280
    private static let minColumn: CGFloat = 60

    init(table: MarkdownTable) {
        self.table = table
        scrollingWidths = table.header.indices.map { column in
            var (widest, longestWord) = Self.measure(table.header[column], header: true)
            for row in table.rows where row.indices.contains(column) {
                let cell = Self.measure(row[column], header: false)
                widest = max(widest, cell.line)
                longestWord = max(longestWord, cell.word)
            }
            return max(min(max(widest, Self.minColumn), Self.maxColumn), longestWord)
        }
    }

    /// A cell's widest line and widest word, with padding, each run measured in
    /// the font it is drawn in (bold, italic, code, math).
    private static func measure(_ text: AttributedString, header: Bool) -> (line: CGFloat, word: CGFloat) {
        let size = MarkdownStyle.tableSize
        let base = NSFont.systemFont(ofSize: size, weight: header ? .semibold : .regular)
        let measured = NSMutableAttributedString()
        for run in text.runs {
            let intent = run.inlinePresentationIntent ?? []
            var font = base
            if run[MathScriptAttribute.self] != nil {
                font = NSFont.systemFont(ofSize: size * 0.8)
            } else if run[MathSpanAttribute.self] == true, run[MathWordAttribute.self] != true {
                font = NSFont(name: MarkdownStyle.mathFont, size: size * MarkdownStyle.mathScale) ?? base
            } else if intent.contains(.code) {
                font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            }
            if intent.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
            if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            measured.append(NSAttributedString(string: String(text[run.range].characters), attributes: [.font: font]))
        }
        let string = measured.string as NSString
        func widths(separatedBy separators: CharacterSet) -> [CGFloat] {
            var out: [CGFloat] = []
            var start = 0
            for index in 0...string.length {
                let atEnd = index == string.length
                if atEnd || separators.contains(UnicodeScalar(string.character(at: index)) ?? " ") {
                    if index > start {
                        let range = NSRange(location: start, length: index - start)
                        out.append(ceil(measured.attributedSubstring(from: range).size().width) + 24)
                    }
                    start = index + 1
                }
            }
            return out
        }
        // A point or two of slack per word for glyphs that overhang their advance.
        return (widths(separatedBy: .newlines).max() ?? 0, (widths(separatedBy: .whitespacesAndNewlines).max() ?? 0) + 2)
    }

    /// Whether there is more of a scrolling table to either side; that edge fades
    /// out as a hint to scroll.
    @State private var moreLeading = false
    @State private var moreTrailing = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ViewThatFits(in: .horizontal) {
            grid(columnWidths: nil)
            ScrollView(.horizontal) {
                grid(columnWidths: scrollingWidths)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onScrollGeometryChange(for: [Bool].self) { geometry in
                let end = geometry.contentSize.width - geometry.containerSize.width
                return [geometry.contentOffset.x > 1, geometry.contentOffset.x < end - 1]
            } action: { _, edges in
                moreLeading = edges[0]
                moreTrailing = edges[1]
            }
            .mask {
                HStack(spacing: 0) {
                    edgeFade(visible: moreLeading, toward: .leading)
                    Rectangle()
                    edgeFade(visible: moreTrailing, toward: .trailing)
                }
            }
        }
    }

    private func edgeFade(visible: Bool, toward edge: HorizontalEdge) -> some View {
        LinearGradient(
            colors: visible ? [.black, .black.opacity(0)] : [.black, .black],
            startPoint: edge == .leading ? .trailing : .leading,
            endPoint: edge == .leading ? .leading : .trailing
        )
        .frame(width: 36)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: visible)
    }

    private func grid(columnWidths: [CGFloat]?) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(table.header.enumerated()), id: \.offset) { column, text in
                    cell(text, column: column, header: true, width: columnWidths?[safe: column])
                }
            }
            ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                Divider()
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { column, text in
                        cell(text, column: column, header: false, width: columnWidths?[safe: column])
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator.opacity(0.8)))
    }

    @ViewBuilder
    private func cell(_ text: AttributedString, column: Int, header: Bool, width: CGFloat?) -> some View {
        let alignment: Alignment = switch table.alignments[safe: column] ?? .leading {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
        let content = Text(text)
            .font(.system(size: MarkdownStyle.tableSize, weight: header ? .semibold : .regular))
            .evenLineHeight(MarkdownStyle.tableLineHeight, spacing: 0)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        if let width {
            content
                .frame(width: width, alignment: alignment)
                .frame(maxHeight: .infinity, alignment: alignment)
                .background(header ? Color.primary.opacity(0.06) : Color.clear)
        } else {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                .background(header ? Color.primary.opacity(0.06) : Color.clear)
        }
    }
}

private extension View {
    /// The same distance between every line, so a line with a raised or lowered
    /// script is no taller than its neighbours (macOS 26 and later; before that,
    /// plain line spacing).
    @ViewBuilder
    func evenLineHeight(_ points: CGFloat, spacing: CGFloat = 2) -> some View {
        if #available(macOS 26, *) {
            lineHeight(.exact(points: points))
        } else {
            lineSpacing(spacing)
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
