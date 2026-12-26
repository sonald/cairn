import CodeInsightCore
import Foundation

/// A highlighted run in UTF-16 offsets, ready for text-view attribute ranges.
public struct TextFormatSpan: Equatable, Sendable {
    public let range: Range<Int>
    public let kind: HighlightKind
}

/// Configuration, template and script formats that are read as text previews
/// rather than through the indexed source reader. Highlighting is lexical:
/// it colors structure (keys, sections, strings, template holes) and never
/// drives navigation.
public enum TextFormat: Equatable, Hashable, Sendable {
    case toml
    case yaml
    case json
    case ini
    case shell
    case dockerfile
    case makefile
    case diff
    case markup
    /// Source languages Cairn does not analyze, colored lexically.
    case code(CodeLanguage)
    /// A bundled tree-sitter grammar the project is not analyzing:
    /// `.js`/`.jsx`/`.mjs`/`.cjs` through the TSX grammar (it parses
    /// JavaScript and JSX without errors), and `.rs`/`.py`/`.ts`/`.tsx`/`.go`
    /// where the worktree had none, e.g. at a commit that adds them.
    case syntaxTree(LanguageMode)

    public static let javascript = TextFormat.syntaxTree(LanguageMode(language: .javascript))
    /// Jinja-family templates, lexed over the host format named by the inner
    /// extension (`values.yaml.j2`); `nil` hosts use markup-style tags.
    indirect case jinja(host: TextFormat?)

    public var displayName: String {
        switch self {
        case .toml: "TOML"
        case .yaml: "YAML"
        case .json: "JSON"
        case .ini: "INI"
        case .shell: "Shell"
        case .dockerfile: "Dockerfile"
        case .makefile: "Makefile"
        case .diff: "Diff"
        case .markup: "XML"
        case .code(let language): language.displayName
        case .syntaxTree(let mode): mode.language.displayName
        case .jinja: "Jinja"
        }
    }

    /// Files beyond this size render monospaced but unhighlighted: attribute
    /// application, not lexing, dominates at that scale.
    public static let highlightUTF16Limit = 1_500_000

    public static func detect(fileName: String, firstLine: String? = nil) -> TextFormat? {
        let lower = fileName.lowercased()
        if let format = exactNames[lower] { return format }
        if lower.hasPrefix(".env") || lower.hasSuffix(".env") { return .ini }
        if lower.hasPrefix("dockerfile") || lower.hasSuffix(".dockerfile")
            || lower.hasPrefix("containerfile")
        {
            return .dockerfile
        }
        let parts = lower.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count >= 2, let last = parts.last {
            if templateExtensions.contains(String(last)) {
                let host = parts.count >= 3
                    ? extensionFormats[String(parts[parts.count - 2])]
                    : nil
                return .jinja(host: host.flatMap { $0 == .markup ? nil : $0 })
            }
            if let format = extensionFormats[String(last)] { return format }
        }
        if let mode = LanguageMode.classify(path: lower) { return .syntaxTree(mode) }
        if let firstLine, firstLine.hasPrefix("#!") {
            let interpreter = firstLine.split(whereSeparator: { $0 == "/" || $0 == " " })
            if interpreter.contains(where: { shellInterpreters.contains(String($0)) }) {
                return .shell
            }
        }
        return nil
    }

    /// Fenced-code language hints (` ```yaml `) for the lexical formats.
    public static func fromLanguageHint(_ hint: String) -> TextFormat? {
        let hint = hint.lowercased().split(separator: " ").first.map(String.init) ?? ""
        switch hint {
        case "toml": return .toml
        case "yaml", "yml": return .yaml
        case "json", "jsonc", "json5", "jsonl": return .json
        case "ini", "cfg", "conf", "properties", "env", "dotenv", "editorconfig", "gitconfig":
            return .ini
        case "sh", "bash", "zsh", "shell", "console", "shellsession", "ksh":
            return .shell
        case "dockerfile", "docker", "containerfile": return .dockerfile
        case "make", "makefile", "mk": return .makefile
        case "diff", "patch": return .diff
        case "xml", "html", "svg", "plist", "xhtml": return .markup
        case "jinja", "jinja2", "j2", "django", "twig", "nunjucks", "njk", "tera", "liquid":
            return .jinja(host: nil)
        default: return CodeLanguage.fromLanguageHint(hint).map { .code($0) }
        }
    }

    public func highlight(_ text: String) -> [TextFormatSpan] {
        let units = Array(text.utf16)
        guard units.count <= Self.highlightUTF16Limit else { return [] }
        return highlight(units: units)
    }

    func highlight(units: [UInt16]) -> [TextFormatSpan] {
        var lexer = TextLexer(units)
        switch self {
        case .toml: lexer.toml()
        case .yaml: lexer.yaml()
        case .json: lexer.json()
        case .ini: lexer.ini()
        case .shell: lexer.shell(0, units.count, dockerfile: false)
        case .dockerfile: lexer.shell(0, units.count, dockerfile: true)
        case .makefile: lexer.makefile()
        case .diff: lexer.diff()
        case .markup: lexer.markup()
        case .code(let language): lexer.code(language.syntax)
        case .syntaxTree(let mode):
            // Parsing runs on the main thread with the preview; past the
            // snippet limit (~0.4 s in a debug build) the file stays plain.
            guard units.count <= CodeSnippetHighlighter.snippetUTF16Limit else { return [] }
            let text = String(utf16CodeUnits: units, count: units.count)
            return CodeSnippetHighlighter.syntaxSpans(for: text, mode: mode.parsed)
        case .jinja(let host):
            return Self.jinja(units: units, host: host)
        }
        return lexer.spans
    }

    /// Lexes the host with every template region masked by placeholder
    /// letters (newlines kept, so line-based hosts stay aligned), then lays the
    /// template spans over host spans clipped around those regions.
    private static func jinja(units: [UInt16], host: TextFormat?) -> [TextFormatSpan] {
        var template = TextLexer(units)
        let regions = template.jinjaRegions()
        var masked = units
        for region in regions {
            for index in region where masked[index] != TextLexer.newline {
                masked[index] = TextLexer.x
            }
        }
        let hostSpans = (host ?? .markup).highlight(units: masked)
        var result: [TextFormatSpan] = []
        result.reserveCapacity(hostSpans.count + template.spans.count)
        var regionIndex = 0
        for span in hostSpans {
            var lower = span.range.lowerBound
            while regionIndex < regions.count, regions[regionIndex].upperBound <= lower {
                regionIndex += 1
            }
            var probe = regionIndex
            while lower < span.range.upperBound {
                guard probe < regions.count, regions[probe].lowerBound < span.range.upperBound else {
                    result.append(TextFormatSpan(range: lower..<span.range.upperBound, kind: span.kind))
                    break
                }
                let region = regions[probe]
                if region.lowerBound > lower {
                    result.append(TextFormatSpan(range: lower..<region.lowerBound, kind: span.kind))
                }
                lower = max(lower, region.upperBound)
                probe += 1
            }
        }
        result += template.spans
        result.sort { $0.range.lowerBound < $1.range.lowerBound }
        return result
    }

    private static let shellInterpreters: Set<String> = ["sh", "bash", "zsh", "ksh", "dash"]
    private static let templateExtensions: Set<String> = [
        "j2", "jinja", "jinja2", "njk", "twig", "tera", "liquid", "tpl", "gotmpl",
    ]
    private static let extensionFormats: [String: TextFormat] = [
        "toml": .toml,
        "yaml": .yaml, "yml": .yaml,
        "json": .json, "jsonc": .json, "json5": .json, "jsonl": .json,
        "geojson": .json, "webmanifest": .json, "code-workspace": .json,
        "ini": .ini, "cfg": .ini, "properties": .ini, "env": .ini,
        "sh": .shell, "bash": .shell, "zsh": .shell, "ksh": .shell,
        "mk": .makefile, "mak": .makefile,
        "diff": .diff, "patch": .diff,
        "xml": .markup, "plist": .markup, "xsd": .markup, "xsl": .markup,
        "xslt": .markup, "svg": .markup, "html": .markup, "htm": .markup,
        "js": .javascript, "jsx": .javascript, "mjs": .javascript, "cjs": .javascript,
    ].merging(CodeLanguage.byExtension.mapValues { .code($0) }) { format, _ in format }
    private static let exactNames: [String: TextFormat] = [
        "cargo.lock": .toml, "pipfile": .toml, "poetry.lock": .toml, "uv.lock": .toml,
        ".editorconfig": .ini, ".gitconfig": .ini, ".gitmodules": .ini, ".npmrc": .ini,
        ".flake8": .ini, ".pylintrc": .ini, ".coveragerc": .ini,
        ".bashrc": .shell, ".bash_profile": .shell, ".zshrc": .shell, ".zprofile": .shell,
        ".zshenv": .shell, ".profile": .shell, ".envrc": .shell,
        "makefile": .makefile, "gnumakefile": .makefile, "justfile": .makefile,
        ".clang-format": .yaml, ".clang-tidy": .yaml,
    ]
}

// MARK: - Lexer

/// A set of ASCII units, written as the characters themselves.
struct Units: ExpressibleByStringLiteral, Sendable {
    private var low: UInt64 = 0
    private var high: UInt64 = 0

    init(stringLiteral characters: String) {
        for unit in characters.utf16 {
            if unit < 64 { low |= 1 << unit } else { high |= 1 << (unit - 64) }
        }
    }

    static func + (a: Units, b: Units) -> Units {
        var both = a
        both.low |= b.low
        both.high |= b.high
        return both
    }

    func contains(_ unit: UInt16) -> Bool {
        unit < 64 ? low >> unit & 1 == 1 : unit < 128 && high >> (unit - 64) & 1 == 1
    }
}

/// Operates on UTF-16 code units: every delimiter these formats use is
/// ASCII, so offsets map directly onto NSString ranges.
struct TextLexer {
    static let newline: UInt16 = 0x0A
    static let x: UInt16 = 0x78
    static let blanks: Units = " \t\r"
    static let digits: Units = "0123456789"
    static let letters: Units = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    static let wordUnits = letters + digits + "_"
    static let bareKey = wordUnits + "-"

    let s: [UInt16]
    let n: Int
    var spans: [TextFormatSpan] = []

    init(_ units: [UInt16]) {
        s = units
        n = units.count
    }

    /// Records a span and returns its end, where lexing goes on.
    @discardableResult
    mutating func emit(_ start: Int, _ end: Int, _ kind: HighlightKind) -> Int {
        if end > start { spans.append(TextFormatSpan(range: start..<end, kind: kind)) }
        return end
    }

    /// `emit` without the blanks before `end`.
    @discardableResult
    mutating func emitTrimmed(_ start: Int, _ end: Int, _ kind: HighlightKind) -> Int {
        emit(start, trimEnd(start, end), kind)
    }

    // MARK: Scanning

    static func isSpace(_ c: UInt16) -> Bool { c == 0x20 || c == 0x09 || c == 0x0D }
    static func isDigit(_ c: UInt16) -> Bool { c >= 0x30 && c <= 0x39 }
    static func isAlpha(_ c: UInt16) -> Bool { (c | 0x20) >= 0x61 && (c | 0x20) <= 0x7A }
    static func isWord(_ c: UInt16) -> Bool { isAlpha(c) || isDigit(c) || c == 0x5F }
    static func isQuote(_ c: UInt16) -> Bool { c == 0x22 || c == 0x27 }

    func char(_ i: Int) -> UInt16 { i < n ? s[i] : 0 }
    /// The first index from `i` on, short of `end`, whose unit is not one of `units`.
    func skip(_ i: Int, _ end: Int, _ units: Units) -> Int {
        var j = i
        while j < end, units.contains(s[j]) { j += 1 }
        return j
    }
    /// The first index from `i` on, short of `end`, whose unit is one of `units`.
    func find(_ i: Int, _ end: Int, _ units: Units) -> Int {
        var j = i
        while j < end, !units.contains(s[j]) { j += 1 }
        return j
    }
    func lineEnd(_ i: Int) -> Int {
        var j = i
        while j < n, s[j] != Self.newline { j += 1 }
        return j
    }
    func skipSpaces(_ i: Int, _ end: Int) -> Int { skip(i, end, Self.blanks) }
    func trimEnd(_ start: Int, _ end: Int) -> Int {
        var j = end
        while j > start, Self.isSpace(s[j - 1]) { j -= 1 }
        return j
    }
    /// Whether a token before `i` ends there: at `end` or a blank.
    func breaks(_ i: Int, _ end: Int) -> Bool { i == end || Self.isSpace(s[i]) }
    func word(_ start: Int, _ end: Int) -> String {
        String(utf16CodeUnits: Array(s[start..<end]), count: end - start)
    }
    func has(_ marker: some Collection<UInt16>, at i: Int) -> Bool {
        i <= n && s[i...].starts(with: marker)
    }
    func matches(_ i: Int, _ literal: String) -> Bool { has(literal.utf16, at: i) }
    /// The index past the next `marker` from `i` on; the end without one.
    func past(_ marker: some Collection<UInt16>, from i: Int) -> Int {
        var j = i
        while j < n, !has(marker, at: j) { j += 1 }
        return min(n, j + marker.count)
    }

    /// Where every line starts and ends, its line break left out.
    var lines: [(start: Int, end: Int)] {
        var found: [(Int, Int)] = []
        var i = 0
        while i < n {
            let end = lineEnd(i)
            found.append((i, end))
            i = end + 1
        }
        return found
    }

    /// Scans a quoted string starting at `i`; returns the index past the
    /// closing quote (or `limit` when unterminated).
    func quoted(_ i: Int, limit: Int, escapes: Bool = true) -> Int {
        let quote = s[i]
        var j = i + 1
        while j < limit {
            let c = s[j]
            if escapes, c == 0x5C { j += 2; continue }
            if c == quote { return j + 1 }
            j += 1
        }
        return limit
    }

    /// `quoted` where only double quotes take escapes (TOML, YAML).
    func literal(_ i: Int, limit: Int) -> Int { quoted(i, limit: limit, escapes: s[i] == 0x22) }

    /// The end of the `"""` or `'''` block opening at `i`; nil when none does.
    func tripleQuoted(_ i: Int) -> Int? {
        let quote = s[i]
        func isTriple(_ j: Int) -> Bool { s[j] == quote && char(j + 1) == quote && char(j + 2) == quote }
        guard isTriple(i) else { return nil }
        var j = i + 3
        while j < n, !isTriple(j) { j += quote == 0x22 && s[j] == 0x5C ? 2 : 1 }
        return min(n, j + 3)
    }

    /// Past the bracket closing the `(` or `{` at `i`; the line's end or
    /// `end` while it stays open.
    func pastBracket(_ i: Int, _ end: Int) -> Int {
        let open = s[i]
        let close: UInt16 = open == 0x28 ? 0x29 : 0x7D
        var depth = 0
        for j in i..<end {
            if s[j] == open { depth += 1 }
            if s[j] == close { depth -= 1; if depth == 0 { return j + 1 } }
            if s[j] == Self.newline { return j }
        }
        return end
    }

    /// A scalar token such as `-1_000.5e3`, `0x1F`, `1979-05-27T07:32:00Z`.
    func isNumberLike(_ start: Int, _ end: Int) -> Bool {
        guard start < end else { return false }
        let j = s[start] == 0x2B || s[start] == 0x2D ? start + 1 : start
        guard j < end else { return false }
        if [".inf", ".Inf", ".nan", ".NaN", "inf", "nan"].contains(where: { matches(j, $0) }) {
            return end - j <= 4
        }
        guard Self.isDigit(s[j]) || (s[j] == 0x2E && j + 1 < end && Self.isDigit(s[j + 1]))
        else { return false }
        if s[j] == 0x30, j + 1 < end, [0x78, 0x6F, 0x62].contains(s[j + 1] | 0x20) {
            return skip(j + 2, end, Self.wordUnits) == end
        }
        return skip(j, end, Self.digits + "_.-+:eETZ ") == end
    }

    // MARK: TOML

    mutating func toml() {
        let number = Self.wordUnits + ".:+-"
        var i = 0
        var stack: [UInt16] = []
        var expectKey = true
        var lineStart = true
        while i < n {
            let c = s[i]
            if c == Self.newline {
                i += 1
                lineStart = true
                if stack.isEmpty { expectKey = true }
                continue
            }
            if Self.isSpace(c) { i += 1; continue }
            if c == 0x23 { i = emit(i, lineEnd(i), .comment); continue }
            if lineStart, stack.isEmpty, c == 0x5B {
                i = emitTrimmed(i, find(i, n, "\n#"), .declarationTitle)
                lineStart = false
                expectKey = false
                continue
            }
            lineStart = false
            if expectKey, Self.bareKey.contains(c) || Self.isQuote(c) {
                var j = i
                var last = i
                while j < n {
                    if Self.isQuote(s[j]) {
                        j = literal(j, limit: lineEnd(j))
                        last = j
                    } else if Self.bareKey.contains(s[j]) {
                        j += 1
                        last = j
                    } else if s[j] == 0x2E || Self.isSpace(s[j]) {
                        j += 1
                    } else {
                        break
                    }
                }
                i = emit(i, last, .property)
                expectKey = false
                continue
            }
            expectKey = false
            switch c {
            case 0x22, 0x27:
                // A block may close on more quotes than three; the extra ones are text.
                let end = tripleQuoted(i).map { skip($0, n, c == 0x22 ? "\"" : "'") }
                i = emit(i, end ?? literal(i, limit: lineEnd(i)), .string)
            case 0x5B, 0x7B:
                stack.append(c)
                expectKey = c == 0x7B
                i += 1
            case 0x5D, 0x7D:
                if !stack.isEmpty { stack.removeLast() }
                i += 1
            case 0x2C:
                expectKey = stack.last == 0x7B
                i += 1
            default:
                if Self.isDigit(c) || c == 0x2B || c == 0x2D {
                    var j = skip(i + 1, n, number)
                    // Local date-times may separate date and time with a space.
                    if char(j) == 0x20, Self.isDigit(char(j + 1)), Self.isDigit(char(j + 2)), char(j + 3) == 0x3A {
                        j = skip(j + 1, n, number)
                    }
                    i = emit(i, j, .number)
                } else if Self.isAlpha(c) {
                    let j = skip(i, n, Self.bareKey)
                    switch word(i, j) {
                    case "true", "false": emit(i, j, .keyword)
                    case "inf", "nan": emit(i, j, .number)
                    default: break
                    }
                    i = j
                } else {
                    i += 1
                }
            }
        }
    }

    // MARK: YAML

    mutating func yaml() {
        var blockParentIndent: Int?
        for (start, end) in lines {
            var p = skipSpaces(start, end)
            guard p < end else { continue }
            let indent = p - start
            if let parent = blockParentIndent, indent > parent {
                emitTrimmed(p, end, .string)
                continue
            }
            blockParentIndent = nil
            if indent == 0, matches(p, "---") || matches(p, "..."), breaks(p + 3, end) {
                blockParentIndent = yamlValue(emit(p, p + 3, .keyword), end, parentIndent: -1)
                continue
            }
            if s[p] == 0x23 || (indent == 0 && s[p] == 0x25) {
                emitTrimmed(p, end, s[p] == 0x23 ? .comment : .attribute)
                continue
            }
            var parentIndent = indent
            var sawDash = false
            while p < end, s[p] == 0x2D, breaks(p + 1, end) {
                parentIndent = p - start
                sawDash = true
                p = skipSpaces(p + 1, end)
            }
            if let colon = yamlKeyColon(p, end) {
                emitTrimmed(p, colon, indent == 0 && !sawDash ? .declarationTitle : .property)
                blockParentIndent = yamlValue(colon + 1, end, parentIndent: p - start)
            } else {
                blockParentIndent = yamlValue(p, end, parentIndent: parentIndent)
            }
        }
    }

    /// The colon ending a block-mapping key on this line, if any.
    func yamlKeyColon(_ p: Int, _ end: Int) -> Int? {
        guard p < end else { return nil }
        if Self.isQuote(s[p]) {
            let j = skipSpaces(literal(p, limit: end), end)
            return j < end && s[j] == 0x3A && breaks(j + 1, end) ? j : nil
        }
        let indicators: Units = "[{&*!|>@`#"  // None of them can begin a plain key.
        guard !indicators.contains(s[p]) else { return nil }
        for j in p..<end {
            if s[j] == 0x3A, breaks(j + 1, end) { return j }
            if s[j] == 0x23, j > p, Self.isSpace(s[j - 1]) { return nil }
        }
        return nil
    }

    /// Returns the parent indent when the value opens a block scalar.
    mutating func yamlValue(_ start: Int, _ end: Int, parentIndent: Int) -> Int? {
        var p = skipSpaces(start, end)
        while p < end {
            let c = s[p]
            switch c {
            case 0x23:
                emitTrimmed(p, end, .comment)
                return nil
            case 0x21, 0x26, 0x2A:
                p = skipSpaces(emit(p, find(p + 1, end, c == 0x21 ? " \t\r" : " \t\r,]}"), .attribute), end)
            case 0x7C, 0x3E:
                let j = skip(p + 1, end, Self.digits + "-+")
                let rest = skipSpaces(j, end)
                guard rest == end || s[rest] == 0x23 else {
                    yamlPlain(p, end)
                    return nil
                }
                emit(p, j, .keyword)
                emitTrimmed(rest, end, .comment)
                return parentIndent
            case 0x22, 0x27:
                p = skipSpaces(emit(p, literal(p, limit: end), .string), end)
                if p < end, s[p] != 0x23 { p += 1 }
            case 0x5B, 0x7B:
                yamlFlow(p, end)
                return nil
            default:
                yamlPlain(p, end)
                return nil
            }
        }
        return nil
    }

    mutating func yamlPlain(_ p: Int, _ end: Int) {
        let comment = (p..<end).first { $0 > p && s[$0] == 0x23 && Self.isSpace(s[$0 - 1]) } ?? end
        yamlScalar(p, trimEnd(p, comment))
        emitTrimmed(comment, end, .comment)
    }

    mutating func yamlScalar(_ start: Int, _ end: Int) {
        guard start < end else { return }
        switch word(start, end) {
        case "true", "false", "True", "False", "TRUE", "FALSE", "yes", "no", "Yes", "No",
             "on", "off", "On", "Off", "null", "Null", "NULL", "~":
            emit(start, end, .keyword)
        default:
            emit(start, end, isNumberLike(start, end) ? .number : .string)
        }
    }

    mutating func yamlFlow(_ start: Int, _ end: Int) {
        let punctuation: Units = ",[]{}"
        var p = start
        while p < end {
            let c = s[p]
            if Self.isSpace(c) || punctuation.contains(c) { p += 1; continue }
            if c == 0x23, p > start, Self.isSpace(s[p - 1]) {
                emitTrimmed(p, end, .comment)
                return
            }
            if Self.isQuote(c) {
                let close = literal(p, limit: end)
                let after = skipSpaces(close, end)
                p = emit(p, close, after < end && s[after] == 0x3A ? .property : .string)
                continue
            }
            var j = p
            while j < end, !punctuation.contains(s[j]), !(s[j] == 0x3A && breaks(j + 1, end)) { j += 1 }
            if j < end, s[j] == 0x3A {
                emitTrimmed(p, j, .property)
                p = j + 1
            } else {
                yamlScalar(p, trimEnd(p, j))
                p = max(j, p + 1)
            }
        }
    }

    // MARK: JSON

    mutating func json() {
        var i = 0
        while i < n {
            let c = s[i]
            if Self.isQuote(c) {
                let end = quoted(i, limit: lineEnd(i))
                i = emit(i, end, char(skip(end, n, " \t\r\n")) == 0x3A ? .property : .string)
            } else if c == 0x2F, char(i + 1) == 0x2F {
                i = emit(i, lineEnd(i), .comment)
            } else if c == 0x2F, char(i + 1) == 0x2A {
                i = emit(i, past("*/".utf16, from: i + 2), .comment)
            } else if Self.isDigit(c) || c == 0x2D {
                i = emit(i, skip(i + 1, n, Self.wordUnits + ".+-"), .number)
            } else if Self.isAlpha(c) {
                let end = skip(i, n, Self.wordUnits)
                if ["true", "false", "null"].contains(word(i, end)) {
                    emit(i, end, .keyword)
                } else if char(skipSpaces(end, n)) == 0x3A {
                    // JSON5 unquoted keys.
                    emit(i, end, .property)
                }
                i = end
            } else {
                i += 1
            }
        }
    }

    // MARK: INI / .env / properties

    mutating func ini() {
        var continuing = false
        for (start, end) in lines {
            let p = skipSpaces(start, end)
            guard p < end else { continuing = false; continue }
            switch s[p] {
            case 0x23, 0x3B:
                emitTrimmed(p, end, .comment)
            case 0x5B:
                emitTrimmed(p, end, .declarationTitle)
                continuing = false
            case _ where continuing && p > start:
                iniValue(p, end)
            default:
                var key = p
                if matches(p, "export "), p + 7 < end { key = skipSpaces(emit(p, p + 6, .keyword), end) }
                let separator = find(key, end, "=:")
                emitTrimmed(key, separator, .property)
                let value = skipSpaces(separator + 1, end)
                // A separator with nothing after it; without one `value` is past the end.
                continuing = value == end
                iniValue(value, end)
            }
        }
    }

    mutating func iniValue(_ start: Int, _ end: Int) {
        guard start < end else { return }
        var comment = start
        while comment < end {
            if s[comment] == 0x23 || s[comment] == 0x3B, comment > start, Self.isSpace(s[comment - 1]) { break }
            comment = Self.isQuote(s[comment]) ? quoted(comment, limit: end) : comment + 1
        }
        let valueEnd = trimEnd(start, comment)
        switch word(start, valueEnd).lowercased() {
        case "true", "false", "yes", "no", "on", "off", "none", "null":
            emit(start, valueEnd, .keyword)
        default:
            if isNumberLike(start, valueEnd) {
                emit(start, valueEnd, .number)
            } else {
                emitInterpolated(start, valueEnd, base: .string)
            }
        }
        emitTrimmed(comment, end, .comment)
    }

    /// Emits `base` over the range with `${VAR}` / `$VAR` holes as parameters.
    mutating func emitInterpolated(_ start: Int, _ end: Int, base: HighlightKind) {
        var run = start
        var j = start
        while j < end {
            guard s[j] == 0x24, j + 1 < end, s[j + 1] == 0x7B || Self.isAlpha(s[j + 1]) || s[j + 1] == 0x5F else {
                j += 1
                continue
            }
            emit(run, j, base)
            j = emit(j, s[j + 1] == 0x7B ? min(end, find(j + 1, end, "}") + 1) : skip(j + 1, end, Self.wordUnits), .parameter)
            run = j
        }
        emit(run, end, base)
    }

    // MARK: Shell / Dockerfile

    private static let shellKeywords: Set<String> = [
        "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case",
        "esac", "function", "select", "return", "local", "export", "readonly", "declare",
        "typeset", "unset", "shift", "exit", "break", "continue", "source", "set", "trap",
        "eval", "exec", "time", "!", "[[", "]]",
    ]
    private static let dockerInstructions: Set<String> = [
        "FROM", "RUN", "CMD", "LABEL", "MAINTAINER", "EXPOSE", "ENV", "ADD", "COPY",
        "ENTRYPOINT", "VOLUME", "USER", "WORKDIR", "ARG", "ONBUILD", "STOPSIGNAL",
        "HEALTHCHECK", "SHELL",
    ]

    /// What the next shell word can be.
    private enum ShellPlace {
        /// The name of a program, or `NAME=`.
        case program
        /// `NAME=` only, as after `export`.
        case assignment
        case argument

        init(afterKeyword keyword: String) {
            switch keyword {
            // Their next word is a command name (`if grep …`, `do make`).
            case "if", "then", "else", "elif", "do", "while", "until", "!", "time", "exec": self = .program
            case "unset", "return", "exit", "shift", "source", "for", "select", "case": self = .argument
            default: self = .assignment
            }
        }
    }

    /// Command names read as declaration titles and `-`/`--` options as
    /// attributes, so README command lines show their structure.
    mutating func shell(_ start: Int, _ end: Int, dockerfile: Bool) {
        let separators: Units = " \t\r\n;|&(){}`"
        let wordStarts = Self.wordUnits + "[]!-./"
        let wordParts = wordStarts + ":+@%,"
        var i = start
        var place = ShellPlace.program
        var lineStart = true
        var expectIn = 0
        var heredocs: [(delimiter: String, stripTabs: Bool)] = []
        while i < end {
            let c = s[i]
            if c == Self.newline {
                i += 1
                lineStart = i < 2 || s[i - 2] != 0x5C
                if lineStart { place = .program }
                for heredoc in heredocs { i = hereDocument(heredoc.delimiter, stripTabs: heredoc.stripTabs, i, end) }
                heredocs.removeAll()
                continue
            }
            if Self.isSpace(c) { i += 1; continue }
            if c == 0x23, i == start || separators.contains(s[i - 1]) {
                i = emit(i, min(lineEnd(i), end), .comment)
                continue
            }
            if dockerfile, lineStart, Self.isAlpha(c) {
                let j = skip(i, end, Self.letters)
                let instruction = word(i, j).uppercased()
                if Self.dockerInstructions.contains(instruction) {
                    i = emit(i, j, .keyword)
                    // RUN takes a command; ARG/ENV take assignments.
                    place = instruction == "RUN" ? .program : ["ARG", "ENV"].contains(instruction) ? .assignment : .argument
                    lineStart = false
                    continue
                }
            }
            lineStart = false
            switch c {
            case 0x27:
                i = emit(i, quoted(i, limit: end, escapes: false), .string)
                place = .argument
            case 0x22:
                var j = i + 1
                var run = i
                while j < end, s[j] != 0x22 {
                    if s[j] == 0x5C { j += 2; continue }
                    let hole = s[j] == 0x24 && j + 1 < end && s[j + 1] != 0x28 ? shellVariableEnd(j, end) : j
                    if hole > j + 1 {
                        emit(run, j, .string)
                        j = emit(j, hole, .parameter)
                        run = j
                    } else {
                        j += 1
                    }
                }
                i = emit(run, min(end, j + 1), .string)
                place = .argument
            case 0x24 where char(i + 1) == 0x27:
                i = emit(i, quoted(i + 1, limit: end), .string)
            case 0x24 where char(i + 1) == 0x28:
                i += 2
                place = .program
            case 0x24:
                i = max(emit(i, shellVariableEnd(i, end), .parameter), i + 1)
                if place == .program { place = .assignment }
            case 0x3C where char(i + 1) == 0x3C && char(i + 2) == 0x3C:
                i += 3
            case 0x3C where char(i + 1) == 0x3C:
                let stripTabs = char(i + 2) == 0x2D
                let j = skipSpaces(i + (stripTabs ? 3 : 2), end)
                let quote = Self.isQuote(char(j)) ? 1 : 0
                let close = quote == 1 ? quoted(j, limit: end, escapes: false) : skip(j, end, Self.bareKey)
                if close - quote > j + quote {
                    emit(i, close, .keyword)
                    heredocs.append((word(j + quote, close - quote), stripTabs))
                }
                i = max(close, i + 2)
            case 0x3B, 0x7C, 0x26, 0x28, 0x7B, 0x60:
                place = .program
                i += 1
            case 0x5C where i + 1 >= end || char(i + 1) == Self.newline || char(i + 1) == 0x0D:
                // A line continuation recedes like a comment.
                i = emit(i, i + 1, .comment)
            default:
                guard wordStarts.contains(c) else { i += 1; continue }
                let j = skip(i, end, wordParts)
                if j < end, s[j] == 0x3D, place != .argument, skip(i, j, Self.wordUnits) == j {
                    i = emit(i, j, .property) + 1
                    continue
                }
                let token = word(i, j)
                if dockerfile, token == "AS" || token == "as" {
                    i = emit(i, j, .keyword)
                    continue
                }
                if expectIn > 0 {
                    expectIn -= 1
                    if expectIn == 0, token == "in" {
                        i = emit(i, j, .keyword)
                        place = .argument
                        continue
                    }
                }
                if place != .argument, Self.shellKeywords.contains(token) {
                    i = emit(i, j, .keyword)
                    if ["for", "select", "case"].contains(token) { expectIn = 2 }
                    // Declarations keep command position so `export NAME=` reads as an assignment.
                    place = ShellPlace(afterKeyword: token)
                    if token == "function" {
                        let name = skipSpaces(j, end)
                        i = emit(name, skip(name, end, Self.bareKey), .functionName)
                        place = .argument
                    }
                    continue
                }
                let after = skipSpaces(j, end)
                if place != .argument, after + 1 < end, s[after] == 0x28, s[after + 1] == 0x29 {
                    emit(i, j, .functionName)
                } else if skip(i, j, Self.digits) == j {
                    emit(i, j, .number)
                } else if place == .program {
                    emit(i, j, .declarationTitle)
                } else if s[i] == 0x2D, j > i + 1 {
                    emit(i, j, .attribute)
                }
                place = .argument
                i = j
            }
        }
    }

    /// Emits the lines of a here-document and its closing delimiter; returns
    /// where the script goes on.
    private mutating func hereDocument(_ delimiter: String, stripTabs: Bool, _ start: Int, _ end: Int) -> Int {
        var i = start
        while i < end {
            let lineStop = min(lineEnd(i), end)
            let contentEnd = lineStop > i && s[lineStop - 1] == 0x0D ? lineStop - 1 : lineStop
            let content = stripTabs ? skip(i, contentEnd, "\t") : i
            if s[content..<contentEnd].elementsEqual(delimiter.utf16) {
                emit(start, i, .string)
                emit(content, contentEnd, .keyword)
                return min(end, lineStop + 1)
            }
            i = lineStop + 1
        }
        return emit(start, end, .string)
    }

    func shellVariableEnd(_ i: Int, _ end: Int) -> Int {
        let j = i + 1
        guard j < end else { return j }
        if s[j] == 0x7B { return pastBracket(j, end) }
        let special = Self.digits + "@*#?$!-"
        return special.contains(s[j]) ? j + 1 : skip(j, end, Self.wordUnits)
    }

    // MARK: Makefile

    private static let makeDirectives: Set<String> = [
        "include", "-include", "sinclude", "ifeq", "ifneq", "ifdef", "ifndef", "else", "endif",
        "define", "endef", "export", "unexport", "override", "private", "vpath",
    ]

    mutating func makefile() {
        for (start, end) in lines where start < end {
            let first = spans.count
            if s[start] == 0x09 {
                shell(start + 1, end, dockerfile: false)
                makeVariables(start, end, lineSpans: first)
                continue
            }
            let p = skipSpaces(start, end)
            guard p < end else { continue }
            if s[p] == 0x23 {
                emitTrimmed(p, end, .comment)
                continue
            }
            let directive = find(p, end, " \t\r:=")
            if Self.makeDirectives.contains(word(p, directive)) {
                makeVariables(emit(p, directive, .keyword), end, lineSpans: first)
                continue
            }
            let j = find(p, end, ":=#")
            if char(j) == 0x3D || matches(j, ":=") {
                var keyEnd = trimEnd(p, j)
                if keyEnd > p, [0x3F, 0x2B, 0x21, 0x3A].contains(s[keyEnd - 1]) { keyEnd -= 1 }
                emitTrimmed(p, keyEnd, .property)
                makeVariables(j, end, lineSpans: first)
            } else if char(j) == 0x3A {
                emitTrimmed(p, j, s[p] == 0x2E ? .keyword : .functionName)
                makeVariables(j, end, lineSpans: first)
                emitTrimmed(find(j, end, "#"), end, .comment)
            } else {
                makeVariables(p, end, lineSpans: first)
            }
        }
        spans.sort { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// `lineSpans` is where this line's spans begin; earlier lines' spans
    /// end before it, so only this line's can overlap a variable.
    mutating func makeVariables(_ start: Int, _ end: Int, lineSpans first: Int) {
        let automatic: Units = "@<^*?%+"
        var j = start
        while j < end {
            guard s[j] == 0x24, j + 1 < end else { j += 1; continue }
            if s[j + 1] == 0x28 || s[j + 1] == 0x7B {
                let close = pastBracket(j + 1, end)
                let kept = spans[first...].filter { !$0.range.overlaps(j..<close) }
                spans.replaceSubrange(first..., with: kept)
                j = emit(j, close, .parameter)
            } else {
                if automatic.contains(s[j + 1]) { emit(j, j + 2, .parameter) }
                j += 2
            }
        }
    }

    // MARK: Diff

    mutating func diff() {
        for (start, end) in lines where start < end {
            if ["+++", "---", "diff ", "index "].contains(where: { matches(start, $0) }) {
                emitTrimmed(start, end, .declarationTitle)
            } else if matches(start, "@@") {
                emitTrimmed(start, end, .attribute)
            } else if s[start] == 0x2B || s[start] == 0x2D {
                emitTrimmed(start, end, s[start] == 0x2B ? .string : .keyword)
            }
        }
    }

    // MARK: Markup

    mutating func markup() {
        let tagName = Self.wordUnits + "-:."
        var i = 0
        while i < n {
            if s[i] == 0x26 {
                let j = skip(i + 1, min(n, i + 12), Self.wordUnits + "#")
                i = j > i + 1 && char(j) == 0x3B ? emit(i, j + 1, .number) : i + 1
                continue
            }
            guard s[i] == 0x3C else { i += 1; continue }
            if matches(i, "<!--") { i = emit(i, past("-->".utf16, from: i + 4), .comment); continue }
            if char(i + 1) == 0x21 || char(i + 1) == 0x3F {
                i = emit(i, past(">".utf16, from: i + 2), char(i + 1) == 0x3F ? .attribute : .keyword)
                continue
            }
            var j = char(i + 1) == 0x2F ? i + 2 : i + 1
            guard Self.isAlpha(char(j)) || char(j) == 0x5F else { i += 1; continue }
            j = emit(i, skip(j, n, tagName), .typeName)
            while j < n, s[j] != 0x3E, s[j] != 0x3C, !matches(j, "/>") {
                let c = s[j]
                if Self.isQuote(c) {
                    j = emit(j, quoted(j, limit: n, escapes: false), .string)
                } else if Self.isAlpha(c) || c == 0x5F || c == 0x40 || c == 0x3A {
                    j = emit(j, skip(j, n, tagName + "@"), .property)
                } else {
                    j += 1
                }
            }
            if char(j) == 0x2F || char(j) == 0x3E { j = emit(j, char(j) == 0x2F ? j + 2 : j + 1, .typeName) }
            i = j
        }
    }

    // MARK: Jinja

    private static let jinjaKeywords: Set<String> = [
        "if", "elif", "else", "endif", "for", "endfor", "in", "not", "and", "or", "is",
        "block", "endblock", "extends", "include", "import", "from", "as", "set", "endset",
        "macro", "endmacro", "call", "endcall", "filter", "endfilter", "with", "endwith",
        "raw", "endraw", "autoescape", "endautoescape", "recursive", "without", "context",
        "ignore", "missing", "scoped", "true", "false", "none", "True", "False", "None",
        "do", "break", "continue", "trans", "endtrans", "pluralize",
        // Go templates share the delimiters (Helm, Hugo).
        "define", "end", "range", "template", "nil",
    ]

    /// Emits template spans and returns every `{{ }}`, `{% %}`, `{# #}` region.
    mutating func jinjaRegions() -> [Range<Int>] {
        let whitespaceMarks: Units = "-+~"
        var regions: [Range<Int>] = []
        var i = 0
        var inRaw = false
        while i + 1 < n {
            let kind = s[i + 1]
            guard s[i] == 0x7B, [0x7B, 0x25, 0x23].contains(kind) else { i += 1; continue }
            let close = kind == 0x7B ? 0x7D : kind
            var j = i + 2
            while j + 1 < n, !(s[j] == close && s[j + 1] == 0x7D) {
                j = kind != 0x23 && Self.isQuote(s[j]) ? quoted(j, limit: n) : j + 1
            }
            guard j + 1 < n else { i += 2; continue }
            let end = j + 2
            func isTag(_ name: String) -> Bool { kind == 0x25 && matches(skip(i + 2, j, " \t\r\n-+"), name) }
            if inRaw {
                guard isTag("endraw") else { i += 2; continue }
                inRaw = false
            }
            regions.append(i..<end)
            if kind == 0x23 {
                emit(i, end, .comment)
            } else {
                let open = i + 2 < j && whitespaceMarks.contains(s[i + 2]) ? i + 3 : i + 2
                let shut = j > open && whitespaceMarks.contains(s[j - 1]) ? j - 1 : j
                inRaw = isTag("raw")
                jinjaExpression(emit(i, open, .macro), shut)
                emit(shut, end, .macro)
            }
            i = end
        }
        return regions
    }

    mutating func jinjaExpression(_ start: Int, _ end: Int) {
        var j = start
        var afterPipe = false
        var afterDot = false
        while j < end {
            let c = s[j]
            if Self.isQuote(c) || c == 0x60 {
                j = emit(j, min(end, quoted(j, limit: end)), .string)
                afterPipe = false
                afterDot = false
            } else if Self.isDigit(c) {
                j = emit(j, skip(j, end, Self.wordUnits + "."), .number)
            } else if Self.isAlpha(c) || c == 0x5F || c == 0x24 {
                let k = skip(j + 1, end, Self.wordUnits)
                let next = skipSpaces(k, end)
                let kind: HighlightKind = if afterPipe || (next < end && s[next] == 0x28) {
                    .functionCall
                } else if afterDot {
                    .property
                } else {
                    Self.jinjaKeywords.contains(word(j, k)) ? .keyword : .parameter
                }
                j = emit(j, k, kind)
                afterPipe = false
                afterDot = false
            } else {
                if c == 0x7C { afterPipe = true }
                if c == 0x2E { afterDot = true }
                j += 1
            }
        }
    }
}

/// Highlights short code excerpts (Markdown fences) by language hint, using
/// the source reader's tree-sitter passes where one exists and the lexical
/// formats otherwise.
public enum CodeSnippetHighlighter {
    public static let snippetUTF16Limit = 200_000

    public static func spans(for text: String, languageHint: String) -> [TextFormatSpan] {
        guard text.utf16.count <= snippetUTF16Limit else { return [] }
        let hint = languageHint.lowercased().split(separator: " ").first.map(String.init) ?? ""
        if let format = TextFormat.fromLanguageHint(hint) {
            return format.highlight(text)
        }
        let mode: LanguageMode
        switch hint {
        case "rust", "rs": mode = LanguageMode(language: .rust)
        case "python", "py", "python3", "pycon": mode = LanguageMode(language: .python)
        case "typescript", "ts", "mts", "cts": mode = LanguageMode(language: .typescript)
        case "go", "golang": mode = LanguageMode(language: .go)
        case "tsx", "jsx", "javascript", "js", "mjs", "cjs":
            mode = LanguageMode(language: .typescript, variant: "tsx")
        default: return []
        }
        return syntaxSpans(for: text, mode: mode)
    }

    static func syntaxSpans(for text: String, mode: LanguageMode) -> [TextFormatSpan] {
        let bytes = Array(text.utf8)
        guard let highlighted = try? DocumentLoader.highlightWithFolds(
            bytes: bytes,
            languageMode: mode,
            resolutionObserver: nil
        ) else { return [] }
        let map = ByteUTF16Map(validUTF8: bytes)
        return highlighted.spans.compactMap { span in
            guard let range = map.nsRange(
                byteLowerBound: Int(span.range.lowerBound),
                byteUpperBound: Int(span.range.upperBound)
            ), range.length > 0 else { return nil }
            return TextFormatSpan(range: range.location..<(range.location + range.length), kind: span.kind)
        }
    }
}
