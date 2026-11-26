import Foundation

// Inline math the Apple way: LaTeX inside `$…$`, `$$…$$`, `\(…\)` and `\[…\]` is
// rewritten to Unicode text plus Foundation's Markdown extended attributes
// (`^[…](math: true)`, `^[2](script: 'sup')`, `^[…](mathDisplay: true)`). The
// Markdown parser decodes those into the custom attributes below, and the block
// renderer draws math runs in STIX Two Math and `script` runs smaller, raised or
// lowered. Word-like pieces (`\text{…}`, multi-letter names, plain numbers) are
// tagged `mathWord` and keep the body font. Fractions, roots and accents become
// their linear Unicode forms (a/b, √x, x⃗); environments (`\begin…`) stay as source.

enum MathScriptAttribute: CodableAttributedStringKey, MarkdownDecodableAttributedStringKey {
    enum Value: String, Codable, Hashable, Sendable { case sup, sub }
    static let name = "script"
}

/// Marks inline math, so it can be drawn in the math font.
enum MathSpanAttribute: CodableAttributedStringKey, MarkdownDecodableAttributedStringKey {
    typealias Value = Bool
    static let name = "math"
}

/// Marks the word-like part of a math span (`\text{…}`, multi-letter names, plain
/// numbers), which is drawn in the body font rather than the math font.
enum MathWordAttribute: CodableAttributedStringKey, MarkdownDecodableAttributedStringKey {
    typealias Value = Bool
    static let name = "mathWord"
}

/// Marks an equation alone on its line; implies math.
enum MathDisplayAttribute: CodableAttributedStringKey, MarkdownDecodableAttributedStringKey {
    typealias Value = Bool
    static let name = "mathDisplay"
}

extension AttributeScopes {
    struct ArityAttributes: AttributeScope {
        let script: MathScriptAttribute
        let math: MathSpanAttribute
        let mathWord: MathWordAttribute
        let mathDisplay: MathDisplayAttribute
        let foundation: FoundationAttributes
        let swiftUI: SwiftUIAttributes
    }

    var arity: ArityAttributes.Type { ArityAttributes.self }
}

enum MathConverter {
    /// Markdown for one math span, or `nil` when the source uses something this
    /// subset does not handle (the caller then keeps the source verbatim).
    static func markdown(for latex: String, display: Bool) -> String? {
        var reader = Reader(chars: Array(latex))
        guard let pieces = try? reader.sequence(closing: nil) else { return nil }
        let body = render(normalize(pieces))
        guard !body.isEmpty else { return nil }
        return display ? "^[\(body)](mathDisplay: true)" : "^[\(body)](math: true)"
    }

    // MARK: Pieces

    enum Piece: Equatable {
        /// Math drawn in the math font.
        case text(String)
        /// Words drawn in the body font.
        case word(String)
        case script(MathScriptAttribute.Value, String)

        func mapText(_ transform: (String) -> String) -> Piece {
            switch self {
            case let .text(text): .text(transform(text))
            case let .word(text): .word(transform(text))
            case .script: self
            }
        }
    }

    private static func render(_ pieces: [Piece]) -> String {
        var out = ""
        var afterWord = false
        for piece in pieces {
            switch piece {
            case let .text(text):
                out += escape(text)
                afterWord = false
            case let .word(text):
                out += "^[\(escape(text))](mathWord: true)"
                afterWord = true
            case let .script(kind, text):
                // A label (`P_{pos}`) or a word's number (`\text{Tag}_1`) reads as text.
                let isNumber = text.allSatisfy { $0.isNumber || $0 == "." }
                let word = isWordLike(text) && (!isNumber || afterWord) ? ", mathWord: true" : ""
                out += "^[\(escape(text))](script: '\(kind.rawValue)'\(word))"
            }
        }
        return out
    }

    /// Collapses whitespace runs, trims the ends and splits math text into words
    /// and symbols.
    private static func normalize(_ pieces: [Piece]) -> [Piece] {
        var out = merged(resolvingOperatorSpaces(pieces)).map { piece -> Piece in
            switch piece {
            case let .text(text): .text(text.replacing(#/[ \t\n]+/#, with: " "))
            case let .word(text): .word(text.replacing(#/[ \t\n]+/#, with: " "))
            case .script: piece
            }
        }
        if let first = out.first {
            out[0] = first.mapText { String($0.drop(while: { $0 == " " || $0 == "\u{2009}" })) }
        }
        if let last = out.last {
            out[out.count - 1] = last.mapText {
                String($0.reversed().drop(while: { $0 == " " || $0 == "\u{2009}" }).reversed())
            }
        }
        out = out.flatMap { piece -> [Piece] in
            if case let .text(text) = piece { return segment(text) }
            return [piece]
        }
        // A span of nothing but words, numbers and punctuation, such as `$145.3$`
        // or `$(123.4, 45.2, -99.1)$`, reads as plain text.
        let hasContent = out.contains { piece in
            switch piece {
            case .word: true
            case let .text(text): text.contains { $0.isASCII && $0.isNumber }
            case .script: false
            }
        }
        let allPlain = out.allSatisfy { piece in
            switch piece {
            case let .text(text): text.allSatisfy { plainPunctuation.contains($0) || ($0.isASCII && $0.isNumber) }
            case .word: true
            case .script: false
            }
        }
        if hasContent, allPlain {
            out = [.word(plain(out).replacing(#/ {2,}/#, with: " "))]
        }
        return merged(out).filter { $0 != .text("") && $0 != .word("") }
    }

    /// Placeholder after an operator name; becomes a small space, after the
    /// operator's own scripts, when what follows is an operand (`sin x`, `∑ᵢ xᵢ`)
    /// rather than a bracket (`sin(x)`) or nothing.
    static let operatorSpace = "\u{E000}"

    private static func resolvingOperatorSpaces(_ pieces: [Piece]) -> [Piece] {
        var out: [Piece] = []
        var i = 0
        while i < pieces.count {
            guard pieces[i] == .text(operatorSpace) else { out.append(pieces[i]); i += 1; continue }
            var j = i + 1
            while j < pieces.count, case .script = pieces[j] { out.append(pieces[j]); j += 1 }
            let next: Character? = switch j < pieces.count ? pieces[j] : nil {
            case let .text(text)?, let .word(text)?: text.first
            default: nil
            }
            if let next, !next.isWhitespace, !"([{⟨,;\u{E000}".contains(next), !relations.contains(next),
               !binaries.contains(next) {
                // A quarter em: the thin space alone reads as "sinx" at text sizes.
                out.append(.text("\u{2005}"))
            }
            i = j
        }
        return out
    }

    private static func merged(_ pieces: [Piece]) -> [Piece] {
        var out: [Piece] = []
        for piece in pieces {
            switch (out.last, piece) {
            case let (.text(previous)?, .text(text)): out[out.count - 1] = .text(previous + text)
            case let (.word(previous)?, .word(text)): out[out.count - 1] = .word(previous + text)
            default: out.append(piece)
            }
        }
        return out
    }

    private static let plainPunctuation = Set(" \u{2009}\u{00A0},.;:()[]−/%")

    /// Splits math text into words (runs of three or more Latin letters, such as
    /// `ObjX` or `max`) and the rest: variables and their products (`x`, `mc`),
    /// numbers, Greek, operators.
    private static func segment(_ text: String) -> [Piece] {
        let chars = Array(text)
        var out: [Piece] = []
        var math = ""
        var i = 0
        while i < chars.count {
            var j = i
            while j < chars.count, chars[j].isASCII, chars[j].isLetter { j += 1 }
            if j - i >= 3 {
                if !math.isEmpty { out.append(.text(math)); math = "" }
                out.append(.word(String(chars[i..<j])))
                i = j
            } else {
                let end = max(j, i + 1)
                math += String(chars[i..<end])
                i = end
            }
        }
        if !math.isEmpty { out.append(.text(math)) }
        return out
    }

    /// Whether a script reads as a word or label (`HR`, `pos`, `1`, `Time/Day`)
    /// rather than math (`t+1`, `i`).
    static func isWordLike(_ text: String) -> Bool {
        guard let first = text.first, first.isASCII, first.isLetter || first.isNumber else { return false }
        guard text.allSatisfy({ ($0.isASCII && ($0.isLetter || $0.isNumber)) || " _./-".contains($0) }) else {
            return false
        }
        if text.allSatisfy({ $0.isNumber || $0 == "." }) { return true }
        return text.contains(#/[A-Za-z]{2}/#)
    }

    /// Backslash-escapes ASCII punctuation so Markdown shows it literally.
    static func escape(_ text: String) -> String {
        var out = ""
        for ch in text {
            if ch.isASCII, ch.isPunctuation || ch.isSymbol { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    static func plain(_ pieces: [Piece]) -> String {
        pieces.map {
            switch $0 {
            case let .text(text), let .word(text): text
            case let .script(kind, text): (kind == .sup ? "^" : "_") + text
            }
        }.joined().replacing(operatorSpace, with: "")
    }

    // MARK: Reader

    private struct Unsupported: Error {}

    /// Spacing follows TeX: spaces typed in math are ignored; relations get a space
    /// on each side, binary operators too unless they are unary (`-5`, `(-x`),
    /// commas a thin space after, and operator names (`sin`, `max`, `∑`) a thin space
    /// before what they apply to. Scripts get none of it.
    private struct Reader {
        let chars: [Character]
        var i = 0
        var scriptDepth = 0

        mutating func sequence(closing: Character?) throws -> [Piece] {
            var out: [Piece] = []
            while i < chars.count {
                let c = chars[i]
                if let closing, c == closing { i += 1; return out }
                switch c {
                case " ", "\t", "\n":
                    i += 1
                case "}":
                    throw Unsupported()
                case "{":
                    i += 1
                    out += try sequence(closing: "}")
                case "^", "_":
                    i += 1
                    scriptDepth += 1
                    let script = MathConverter.flatScript(try self.argument())
                    scriptDepth -= 1
                    if !script.isEmpty { out.append(.script(c == "^" ? .sup : .sub, script)) }
                case "\\":
                    let pieces = try command()
                    if pieces.count == 1, case let .text(symbol) = pieces[0] {
                        emit(symbol, into: &out)
                    } else {
                        out += pieces
                    }
                case "&":
                    i += 1; out.append(.text(" "))
                case "~":
                    i += 1; out.append(.text("\u{00A0}"))
                case "-":
                    i += 1; emit("−", into: &out)
                case "*":
                    i += 1; emit("∗", into: &out)
                case "'":
                    i += 1; out.append(.text("′"))
                default:
                    i += 1; emit(String(c), into: &out)
                }
            }
            if closing != nil { throw Unsupported() }
            return out
        }

        /// Appends one symbol with the space TeX would put around it.
        func emit(_ symbol: String, into out: inout [Piece]) {
            guard scriptDepth == 0 else { out.append(.text(symbol)); return }
            if MathConverter.operatorNames.contains(symbol) {
                out += [.text(symbol), .text(MathConverter.operatorSpace)]
                return
            }
            guard symbol.count == 1, let c = symbol.first else { out.append(.text(symbol)); return }
            if MathConverter.relations.contains(c) {
                out.append(.text(" \(symbol) "))
            } else if MathConverter.binaries.contains(c) {
                out.append(.text(isUnaryPosition(out) ? symbol : " \(symbol) "))
            } else if c == "," || c == ";" {
                out.append(.text(symbol + "\u{2009}"))
            } else {
                out.append(.text(symbol))
            }
        }

        /// Whether a binary operator here has nothing to act on to its left.
        private func isUnaryPosition(_ out: [Piece]) -> Bool {
            switch out.last {
            case nil: return true
            case .word?, .script?: return false
            case let .text(text)?:
                guard let last = text.last(where: { $0 != " " && $0 != "\u{2009}" }) else { return true }
                return MathConverter.relations.contains(last) || MathConverter.binaries.contains(last)
                    || "([{⟨,;".contains(last)
            }
        }

        /// One argument: a `{group}`, a command, or a single character. A missing
        /// argument at the very end (a span still streaming in) is empty.
        mutating func argument() throws -> [Piece] {
            while i < chars.count, chars[i] == " " { i += 1 }
            guard i < chars.count else { return [] }
            let c = chars[i]
            if c == "{" {
                i += 1
                return try sequence(closing: "}")
            }
            if c == "\\" { return try command() }
            if c == "}" || c == "^" || c == "_" { throw Unsupported() }
            i += 1
            return [.text(c == "-" ? "−" : String(c))]
        }

        /// A `[…]` optional argument (as in `\xrightarrow[below]{above}`), or empty.
        mutating func optionalArgument() throws -> [Piece] {
            while i < chars.count, chars[i] == " " { i += 1 }
            guard i < chars.count, chars[i] == "[" else { return [] }
            i += 1
            return try sequence(closing: "]")
        }

        /// Raw text of a `{…}` group, braces balanced, for `\text{…}`.
        mutating func rawGroup() throws -> String {
            while i < chars.count, chars[i] == " " { i += 1 }
            guard i < chars.count, chars[i] == "{" else { throw Unsupported() }
            i += 1
            var depth = 1
            var out = ""
            while i < chars.count {
                let c = chars[i]
                i += 1
                if c == "\\", i < chars.count { out.append(chars[i]); i += 1; continue }
                if c == "{" { depth += 1 } else if c == "}" {
                    depth -= 1
                    if depth == 0 { return out }
                }
                out.append(c)
            }
            throw Unsupported()
        }

        mutating func command() throws -> [Piece] {
            i += 1 // the backslash
            guard i < chars.count else { return [.text("\\")] }
            let first = chars[i]
            guard first.isLetter else {
                i += 1
                switch first {
                case ",", ":", ">": return [.text("\u{2009}")]
                case ";", " ": return [.text(" ")]
                case "!": return []
                case "\\": return [.text(" ")]
                case "|": return [.text("‖")]
                default: return [.text(String(first))]
                }
            }
            var name = ""
            while i < chars.count, chars[i].isLetter { name.append(chars[i]); i += 1 }

            if let symbol = MathConverter.symbols[name] { return [.text(symbol)] }
            switch name {
            case "frac", "dfrac", "tfrac", "cfrac":
                let numerator = try argument(), denominator = try argument()
                // Mid-stream the denominator may not have arrived yet: no dangling slash.
                guard !denominator.isEmpty else { return MathConverter.grouped(numerator) }
                return MathConverter.grouped(numerator) + [.text("/")] + MathConverter.grouped(denominator)
            case "sqrt":
                var index: [Piece] = []
                if i < chars.count, chars[i] == "[" {
                    i += 1
                    index = try sequence(closing: "]")
                }
                let radicand = try argument()
                let root: [Piece] = index.isEmpty ? [] : [.script(.sup, MathConverter.flatScript(index))]
                return root + [.text("√")] + MathConverter.grouped(radicand)
            case "text", "textrm", "textnormal", "mbox", "textit", "textbf", "texttt", "textsf":
                return [.word(try rawGroup())]
            case "mathrm", "mathsf", "mathtt", "operatorname":
                // Upright roman: the body font, unless it wraps more than plain text.
                if name == "operatorname", i < chars.count, chars[i] == "*" { i += 1 }
                let argument = try argument()
                let isPlain = argument.allSatisfy { if case .script = $0 { false } else { true } }
                let body = isPlain ? [Piece.word(MathConverter.plain(argument))] : argument
                return name == "operatorname" && scriptDepth == 0 ? body + [.text(MathConverter.operatorSpace)] : body
            case "mathit", "mathbf", "boldsymbol", "bm", "mathcal", "mathscr", "mathfrak":
                return try argument()
            case "mathbb":
                return try argument().map {
                    guard case let .text(text) = $0 else { return $0 }
                    return .text(String(text.map { MathConverter.doubleStruck[$0] ?? $0 }))
                }
            case "vec", "overrightarrow":
                return MathConverter.accent(try argument(), mark: "\u{20D7}", everyCharacter: false)
            case "hat", "widehat":
                return MathConverter.accent(try argument(), mark: "\u{0302}", everyCharacter: false)
            case "tilde", "widetilde":
                return MathConverter.accent(try argument(), mark: "\u{0303}", everyCharacter: false)
            case "dot":
                return MathConverter.accent(try argument(), mark: "\u{0307}", everyCharacter: false)
            case "ddot":
                return MathConverter.accent(try argument(), mark: "\u{0308}", everyCharacter: false)
            case "bar", "overline":
                return MathConverter.accent(try argument(), mark: "\u{0305}", everyCharacter: true)
            case "underline":
                return MathConverter.accent(try argument(), mark: "\u{0332}", everyCharacter: true)
            case "not":
                return MathConverter.accent(try argument(), mark: "\u{0338}", everyCharacter: false)
            case "xrightarrow", "xleftarrow", "xRightarrow", "xLeftarrow", "xleftrightarrow", "xLeftrightarrow",
                 "xmapsto", "xhookrightarrow", "xlongequal":
                // An arrow with a label over it, written linearly as ─label→.
                let below = try optionalArgument()
                var label = try argument()
                if !below.isEmpty { label.append(.script(.sub, MathConverter.flatScript(below))) }
                let (head, tail) = MathConverter.labeledArrows[name] ?? ("─", "→")
                guard scriptDepth == 0 else { return [.text(head)] + label + [.text(tail)] }
                return [.text(" " + head)] + label + [.text(tail + " ")]
            case "overset", "stackrel", "underset":
                let mark = try argument(), base = try argument()
                let script = Piece.script(name == "underset" ? .sub : .sup, MathConverter.flatScript(mark))
                // `\overset{!}{=}` is still a relation: space it as a whole.
                let symbol = MathConverter.plain(base).trimmingCharacters(in: .whitespaces)
                if scriptDepth == 0, symbol.count == 1, let c = symbol.first, MathConverter.relations.contains(c) {
                    return [.text(" " + symbol), script, .text(" ")]
                }
                return base + [script]
            case "overbrace", "underbrace", "boxed", "cancel", "bcancel", "xcancel", "sout", "mathop", "mathbin",
                 "mathrel", "mathord", "mathopen", "mathclose", "mathpunct", "mathclap", "mathllap", "mathrlap",
                 "smash", "ensuremath", "substack", "emph", "pmb":
                return try argument()
            case "hbox", "fbox", "textup", "textsc", "textsl":
                return [.word(try rawGroup())]
            case "textsuperscript":
                return [.script(.sup, MathConverter.flatScript(try argument()))]
            case "textsubscript":
                return [.script(.sub, MathConverter.flatScript(try argument()))]
            case "textcolor", "colorbox":
                _ = try rawGroup()
                return try argument()
            case "color", "hspace", "vspace", "phantom", "hphantom", "vphantom", "label":
                // `\color{red}` switches colour for what follows; the rest only take space.
                _ = try rawGroup()
                return []
            case "tag":
                return [.text(" (\(try rawGroup()))")]
            case "binom", "dbinom", "tbinom":
                let n = try argument(), k = try argument()
                return [.text("C(")] + n + [.text(", ")] + k + [.text(")")]
            case "pmod":
                return [.text(" (mod ")] + (try argument()) + [.text(")")]
            case "bmod", "mod":
                return [.text(" mod ")]
            case "check":
                return MathConverter.accent(try argument(), mark: "\u{030C}", everyCharacter: false)
            case "breve":
                return MathConverter.accent(try argument(), mark: "\u{0306}", everyCharacter: false)
            case "acute":
                return MathConverter.accent(try argument(), mark: "\u{0301}", everyCharacter: false)
            case "grave":
                return MathConverter.accent(try argument(), mark: "\u{0300}", everyCharacter: false)
            case "mathring", "ring":
                return MathConverter.accent(try argument(), mark: "\u{030A}", everyCharacter: false)
            case "overleftarrow":
                return MathConverter.accent(try argument(), mark: "\u{20D6}", everyCharacter: false)
            case "left", "right", "big", "Big", "bigg", "Bigg", "bigl", "bigr", "Bigl", "Bigr", "biggl", "biggr",
                 "middle":
                while i < chars.count, chars[i] == " " { i += 1 }
                if i < chars.count, chars[i] == "." { i += 1; return [] }
                return []
            case "displaystyle", "textstyle", "scriptstyle", "limits", "nolimits":
                return []
            case "begin", "end":
                throw Unsupported()
            default:
                return [.text("\\" + name)]
            }
        }
    }

    /// A script's content as plain text: nested scripts use Unicode digits where
    /// they exist, otherwise a `^`/`_` marker, since attributes do not nest.
    fileprivate static func flatScript(_ pieces: [Piece]) -> String {
        pieces.map {
            switch $0 {
            case let .text(text), let .word(text): return text
            case let .script(kind, text):
                let map = kind == .sup ? superscripts : subscripts
                let mapped = text.compactMap { map[$0] }
                return mapped.count == text.count ? String(mapped) : (kind == .sup ? "^" : "_") + text
            }
        }.joined().replacing(operatorSpace, with: "").trimmingCharacters(in: .whitespaces)
    }

    /// Wraps a fraction or root argument in parentheses when it is more than one term.
    fileprivate static func grouped(_ pieces: [Piece]) -> [Piece] {
        // A single term (`n`, `2x`, `n(n+1)`, `x²`) reads fine bare; anything with a
        // top-level operator or space needs parentheses once written as a/b or √x.
        var depth = 0
        var compound = false
        for ch in plain(pieces).trimmingCharacters(in: .whitespaces) {
            switch ch {
            case "(", "[", "{", "⟨": depth += 1
            case ")", "]", "}", "⟩": depth -= 1
            case " ", "+", "−", "-", "=", ",", "/", "<", ">", "≤", "≥", "±", "·", "×":
                if depth == 0 { compound = true }
            default: break
            }
        }
        return compound ? [.text("(")] + pieces + [.text(")")] : pieces
    }

    fileprivate static func accent(_ pieces: [Piece], mark: Character, everyCharacter: Bool) -> [Piece] {
        var pieces = pieces
        guard let index = pieces.lastIndex(where: { if case .text = $0 { true } else { false } }),
              case let .text(text) = pieces[index], !text.isEmpty
        else { return pieces }
        if everyCharacter {
            pieces[index] = .text(text.map { $0 == " " ? " " : "\($0)\(mark)" }.joined())
        } else {
            pieces[index] = .text(text + String(mark))
        }
        return pieces
    }

    // MARK: Tables

    fileprivate static let superscripts: [Character: Character] = [
        "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
        "+": "⁺", "−": "⁻", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾", "n": "ⁿ", "i": "ⁱ",
    ]

    fileprivate static let subscripts: [Character: Character] = [
        "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
        "+": "₊", "−": "₋", "-": "₋", "=": "₌", "(": "₍", ")": "₎",
    ]

    /// TeX's relation symbols, spaced on both sides.
    fileprivate static let relations = Set("=<>:→←↔⇒⇐⇔⟹⟸⟺⟶⟵↑↓↕⇑⇓↦↗↘⇌↪≤≥≠≈∼≃≅≡∝≪≫∈∉∋⊂⊆⊃⊇⊥∥∣⊨⊢≔")

    /// TeX's binary operators, spaced on both sides unless unary.
    fileprivate static let binaries = Set("+−∗×·÷±∓⋆∘•⊕⊗∪∩∖∧∨")

    /// Big operators and named functions, followed by a thin space.
    fileprivate static let operatorNames: Set<String> = [
        "∑", "∏", "∐", "∫", "∬", "∮", "⋃", "⋂", "sin", "cos", "tan", "cot", "sec", "csc", "arcsin", "arccos",
        "arctan", "sinh", "cosh", "tanh", "log", "ln", "exp", "lim", "max", "min", "sup", "inf", "det", "dim",
        "deg", "arg", "gcd", "Pr", "argmax", "argmin",
    ]

    /// The pieces drawn before and after the label of `\xrightarrow{label}` and friends.
    fileprivate static let labeledArrows: [String: (String, String)] = [
        "xrightarrow": ("─", "→"), "xleftarrow": ("←", "─"), "xRightarrow": ("═", "⇒"),
        "xLeftarrow": ("⇐", "═"), "xleftrightarrow": ("←", "→"), "xLeftrightarrow": ("⇐", "⇒"),
        "xmapsto": ("↦", "→"), "xhookrightarrow": ("↪", "→"), "xlongequal": ("═", "═"),
    ]

    fileprivate static let doubleStruck:[Character: Character] = [
        "C": "ℂ", "H": "ℍ", "N": "ℕ", "P": "ℙ", "Q": "ℚ", "R": "ℝ", "Z": "ℤ", "E": "𝔼", "1": "𝟙",
    ]

    fileprivate static let symbols: [String: String] = [
        // Greek
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ϵ", "varepsilon": "ε", "zeta": "ζ",
        "eta": "η", "theta": "θ", "vartheta": "ϑ", "iota": "ι", "kappa": "κ", "lambda": "λ", "mu": "μ",
        "nu": "ν", "xi": "ξ", "pi": "π", "varpi": "ϖ", "rho": "ρ", "varrho": "ϱ", "sigma": "σ",
        "varsigma": "ς", "tau": "τ", "upsilon": "υ", "phi": "ϕ", "varphi": "φ", "chi": "χ", "psi": "ψ",
        "omega": "ω", "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π",
        "Sigma": "Σ", "Upsilon": "Υ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
        // Arrows
        "rightarrow": "→", "to": "→", "leftarrow": "←", "gets": "←", "leftrightarrow": "↔",
        "Rightarrow": "⇒", "Leftarrow": "⇐", "Leftrightarrow": "⇔", "implies": "⟹", "impliedby": "⟸",
        "iff": "⟺", "longrightarrow": "⟶", "longleftarrow": "⟵", "Longrightarrow": "⟹",
        "uparrow": "↑", "downarrow": "↓", "updownarrow": "↕", "Uparrow": "⇑", "Downarrow": "⇓",
        "mapsto": "↦", "nearrow": "↗", "searrow": "↘", "rightleftharpoons": "⇌",
        // Relations
        "le": "≤", "leq": "≤", "ge": "≥", "geq": "≥", "neq": "≠", "ne": "≠", "approx": "≈", "sim": "∼",
        "simeq": "≃", "cong": "≅", "equiv": "≡", "propto": "∝", "ll": "≪", "gg": "≫", "in": "∈",
        "notin": "∉", "ni": "∋", "subset": "⊂", "subseteq": "⊆", "supset": "⊃", "supseteq": "⊇",
        "perp": "⊥", "parallel": "∥", "mid": "∣", "models": "⊨", "vdash": "⊢", "coloneqq": "≔",
        // Operators
        "times": "×", "cdot": "·", "div": "÷", "pm": "±", "mp": "∓", "ast": "∗", "star": "⋆", "circ": "∘",
        "bullet": "•", "oplus": "⊕", "otimes": "⊗", "cup": "∪", "cap": "∩", "setminus": "∖",
        "wedge": "∧", "land": "∧", "vee": "∨", "lor": "∨", "neg": "¬", "lnot": "¬",
        "sum": "∑", "prod": "∏", "coprod": "∐", "int": "∫", "iint": "∬", "oint": "∮",
        "bigcup": "⋃", "bigcap": "⋂", "partial": "∂", "nabla": "∇",
        // Misc
        "infty": "∞", "forall": "∀", "exists": "∃", "nexists": "∄", "emptyset": "∅", "varnothing": "∅",
        "ldots": "…", "dots": "…", "cdots": "⋯", "vdots": "⋮", "ddots": "⋱", "angle": "∠", "degree": "°",
        "prime": "′", "hbar": "ℏ", "ell": "ℓ", "Re": "ℜ", "Im": "ℑ", "aleph": "ℵ", "top": "⊤", "bot": "⊥",
        "langle": "⟨", "rangle": "⟩", "lceil": "⌈", "rceil": "⌉", "lfloor": "⌊", "rfloor": "⌋",
        "lbrace": "{", "rbrace": "}", "vert": "|", "Vert": "‖", "backslash": "\\", "checkmark": "✓",
        "quad": "\u{2003}", "qquad": "\u{2003}\u{2003}", "cdotp": "·", "therefore": "∴", "because": "∵",
        // Named functions keep their names
        "sin": "sin", "cos": "cos", "tan": "tan", "cot": "cot", "sec": "sec", "csc": "csc", "arcsin": "arcsin",
        "arccos": "arccos", "arctan": "arctan", "sinh": "sinh", "cosh": "cosh", "tanh": "tanh", "log": "log",
        "ln": "ln", "exp": "exp", "lim": "lim", "max": "max", "min": "min", "sup": "sup", "inf": "inf",
        "det": "det", "dim": "dim", "deg": "deg", "arg": "arg", "gcd": "gcd", "Pr": "Pr", "argmax": "argmax",
        "argmin": "argmin",
    ]
}
