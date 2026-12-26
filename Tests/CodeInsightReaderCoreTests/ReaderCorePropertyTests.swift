import CodeInsightCore
import CodeInsightReaderCore
import CodeInsightRustExtractor
import Foundation
import Testing

private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Random values, half of them out of range, set one property at a time so
/// a property that misses its clamp or its key shows up by name.
private func randomSettings(using rng: inout SplitMix64) -> ReaderSettings {
    func number(_ range: ClosedRange<Double>, _ rng: inout SplitMix64) -> Double {
        let width = range.upperBound - range.lowerBound
        return .random(in: (range.lowerBound - width / 2)...(range.upperBound + width / 2), using: &rng)
    }
    func theme(_ matches: (ThemeEntry) -> Bool, _ rng: inout SplitMix64) -> ReaderSettings.Theme {
        ThemeCatalog.entries.filter { $0.source != .user && matches($0) }.randomElement(using: &rng)!.theme
    }
    var settings = ReaderSettings()
    settings.lineHeightMultiple = number(ReaderSettings.lineHeightRange, &rng)
    settings.fontSize = number(ReaderSettings.fontSizeRange, &rng)
    settings.functionNameDelta = number(ReaderSettings.functionNameDeltaRange, &rng)
    settings.typeNameDelta = number(ReaderSettings.typeNameDeltaRange, &rng)
    settings.parameterReferenceAlpha = number(ReaderSettings.parameterReferenceAlphaRange, &rng)
    settings.declarationMarkerAlpha = number(ReaderSettings.declarationMarkerAlphaRange, &rng)
    settings.functionDeclarationFontWeight = number(ReaderSettings.functionDeclarationFontWeightRange, &rng)
    settings.declarationEmphasisFontWeight = number(ReaderSettings.declarationEmphasisFontWeightRange, &rng)
    settings.tabWidth = .random(in: -4...12, using: &rng)
    settings.codeFont = [.systemMonospaced, .postScriptName(" "), .postScriptName("Menlo-Regular"), .postScriptName("源")]
        .randomElement(using: &rng)!
    settings.codeLigatures = CodeLigatureMode.allCases.randomElement(using: &rng)!
    settings.theme = theme({ _ in true }, &rng)
    settings.autoLightTheme = theme({ $0.variant == .light }, &rng)
    settings.autoDarkTheme = theme({ $0.variant == .dark }, &rng)
    settings.quietSyntax = .random(using: &rng)
    settings.syntaxFormatting = .random(using: &rng)
    settings.humanistComments = .random(using: &rng)
    settings.lineNumbers = .random(using: &rng)
    settings.relativeLineNumbers = .random(using: &rng)
    settings.wrapLines = .random(using: &rng)
    settings.hoverDocs = .random(using: &rng)
    settings.historyClock = .random(using: &rng)
    settings.blockEndAnnotations = .random(using: &rng)
    settings.indentGuides = .random(using: &rng)
    settings.overviewRuler = .random(using: &rng)
    settings.overviewChangeAge = .random(using: &rng)
    settings.showQuerySuggestions = .random(using: &rng)
    return settings
}

@Test
func readerSettingsStayInRangeAndSurviveSaving() throws {
    let suite = NSTemporaryDirectory() + "ReaderSettingsTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    // Loading repeats every default from the initializer; the two must agree.
    #expect(ReaderSettings(defaults: defaults) == ReaderSettings())

    var seen: [String: Set<String>] = [:]
    for seed in UInt64(0)..<60 {
        var rng = SplitMix64(state: seed)
        let settings = randomSettings(using: &rng)
        let inRange: [(String, Double, ClosedRange<Double>)] = [
            ("lineHeightMultiple", settings.lineHeightMultiple, ReaderSettings.lineHeightRange),
            ("fontSize", settings.fontSize, ReaderSettings.fontSizeRange),
            ("functionNameDelta", settings.functionNameDelta, ReaderSettings.functionNameDeltaRange),
            ("typeNameDelta", settings.typeNameDelta, ReaderSettings.typeNameDeltaRange),
            ("parameterReferenceAlpha", settings.parameterReferenceAlpha, ReaderSettings.parameterReferenceAlphaRange),
            ("declarationMarkerAlpha", settings.declarationMarkerAlpha, ReaderSettings.declarationMarkerAlphaRange),
            ("functionDeclarationFontWeight", settings.functionDeclarationFontWeight,
             ReaderSettings.functionDeclarationFontWeightRange),
            ("declarationEmphasisFontWeight", settings.declarationEmphasisFontWeight,
             ReaderSettings.declarationEmphasisFontWeightRange),
        ]
        for (name, value, range) in inRange { #expect(range.contains(value), "seed \(seed) \(name) \(value)") }
        #expect(ReaderSettings.tabWidthRange.contains(settings.tabWidth), "seed \(seed)")
        #expect(settings.codeFont != .postScriptName(" "), "seed \(seed)")

        // Saved over the previous sample, so a key left behind would be read back.
        settings.save(to: defaults)
        #expect(ReaderSettings(defaults: defaults) == settings, "seed \(seed)")
        for child in Mirror(reflecting: settings).children {
            seen[child.label ?? "", default: []].insert("\(child.value)")
        }
    }
    // A new setting must be added to randomSettings, or saving it goes unchecked.
    for (name, values) in seen { #expect(values.count > 1, "\(name) never varied") }
}

/// Changes counted by the textbook longest-common-subsequence table.
@Test
func lineDiffIsMinimalAndRebuildsBothSides() throws {
    func split(_ bytes: [UInt8]) -> [Range<Int>] {
        var lines: [Range<Int>] = []
        var start = 0
        for (offset, byte) in bytes.enumerated() where byte == 0x0A || offset == bytes.count - 1 {
            lines.append(start..<offset + 1)
            start = offset + 1
        }
        return lines
    }
    for seed in UInt64(0)..<400 {
        var rng = SplitMix64(state: seed)
        func file(_ rng: inout SplitMix64) -> [UInt8] {
            let lines = (0..<Int.random(in: 0...24, using: &rng)).map { _ in
                ["a\n", "a\r\n", "b\n", "c\n", "\n"].randomElement(using: &rng)!
            }
            return Array((lines.joined() + (Bool.random(using: &rng) ? "a" : "")).utf8)
        }
        // Half the pairs share most lines, so there are far-apart hunks too.
        let left = file(&rng) + (seed.isMultiple(of: 2) ? file(&rng) : [])
        var right = file(&rng)
        if seed.isMultiple(of: 2) {
            right = left
            for _ in 0..<Int.random(in: 0...3, using: &rng) {
                let at = Int.random(in: 0...right.count, using: &rng)
                if Bool.random(using: &rng), at < right.count {
                    right.remove(at: at)
                } else {
                    right.insert([0x0A, 0x62].randomElement(using: &rng)!, at: at)
                }
            }
        }
        let leftLines = split(left)
        let rightLines = split(right)
        var common = Array(repeating: Array(repeating: 0, count: rightLines.count + 1), count: leftLines.count + 1)
        for (i, l) in leftLines.enumerated() {
            for (j, r) in rightLines.enumerated() {
                common[i + 1][j + 1] = left[l] == right[r]
                    ? common[i][j] + 1
                    : max(common[i][j + 1], common[i + 1][j])
            }
        }
        let shared = common[leftLines.count][rightLines.count]

        let result = DiffCore().compare(left: left, right: right)
        #expect(try DiffCore().compare(left: left, right: right, languageMode: LanguageMode(language: .rust)) == result)
        #expect(!result.truncated)
        #expect(result.leftLineCount == leftLines.count && result.rightLineCount == rightLines.count, "seed \(seed)")
        #expect(result.changeCount == leftLines.count + rightLines.count - 2 * shared, "seed \(seed)")

        let lines = result.hunks.flatMap(\.lines)
        let removed = lines.filter { $0.kind == .removed }.compactMap(\.leftLine)
        let added = lines.filter { $0.kind == .added }.compactMap(\.rightLine)
        #expect(removed.count + added.count == result.changeCount, "seed \(seed)")
        // What the hunks leave alone is the same text on both sides.
        #expect(
            leftLines.indices.filter { !removed.contains($0 + 1) }.map { Array(left[leftLines[$0]]) }
                == rightLines.indices.filter { !added.contains($0 + 1) }.map { Array(right[rightLines[$0]]) },
            "seed \(seed)"
        )
        for line in lines {
            #expect((line.leftLine != nil) == (line.kind != .added), "seed \(seed)")
            #expect((line.rightLine != nil) == (line.kind != .removed), "seed \(seed)")
            #expect(line.leftByteRange == line.leftLine.map { leftLines[$0 - 1] }, "seed \(seed)")
            #expect(line.rightByteRange == line.rightLine.map { rightLines[$0 - 1] }, "seed \(seed)")
            if let l = line.leftLine, let r = line.rightLine {
                #expect(
                    l - removed.count { $0 < l } == r - added.count { $0 < r },
                    "seed \(seed): line \(l) is paired with \(r)"
                )
            }
        }

        var leftMarkers: [Int: DiffCore.MarkerKind] = [:]
        var rightMarkers: [Int: DiffCore.MarkerKind] = [:]
        for hunk in result.hunks {
            #expect(hunk.lines.compactMap(\.leftLine) == hunk.lines.compactMap(\.leftLine).sorted(), "seed \(seed)")
            #expect(hunk.lines.compactMap(\.rightLine) == hunk.lines.compactMap(\.rightLine).sorted(), "seed \(seed)")
            // Three context lines around each change, fewer only at a file edge.
            let before = hunk.lines.prefix { $0.kind == .context }
            let after = hunk.lines.reversed().prefix { $0.kind == .context }
            #expect(before.count == 3 || (before.count < 3 && hunk.lines[0].leftLine ?? 1 == 1
                && hunk.lines[0].rightLine ?? 1 == 1), "seed \(seed)")
            #expect(after.count == 3 || (after.count < 3 && hunk.lines.last!.leftLine ?? leftLines.count == leftLines.count
                && hunk.lines.last!.rightLine ?? rightLines.count == rightLines.count), "seed \(seed)")
            // In each run of changes the nth removed line pairs with the nth added one.
            for run in hunk.lines.split(whereSeparator: { $0.kind == .context }) {
                let old = run.compactMap(\.leftLine)
                let new = run.compactMap(\.rightLine)
                for (n, line) in old.enumerated() { leftMarkers[line] = n < new.count ? .changed : .removed }
                for (n, line) in new.enumerated() { rightMarkers[line] = n < old.count ? .changed : .added }
            }
        }
        #expect(result.leftMarkers == leftMarkers, "seed \(seed)")
        #expect(result.rightMarkers == rightMarkers, "seed \(seed)")
    }
}

@Test
func viewportGatingMatchesALinearScan() {
    for seed in UInt64(0)..<500 {
        var rng = SplitMix64(state: seed)
        // Half the samples end at the last offset a UInt32 can hold.
        var end = seed.isMultiple(of: 2) ? Int(UInt32.max) : 400
        var spans: [HighlightSpan] = []
        for _ in 0..<Int.random(in: 0...40, using: &rng) {
            let upper = end - Int.random(in: 0...3, using: &rng)
            let lower = upper - Int.random(in: 1...5, using: &rng)
            spans.insert(HighlightSpan(
                range: ByteRange(lowerBound: UInt32(lower), upperBound: UInt32(upper)), kind: .keyword
            ), at: 0)
            end = lower
        }
        for _ in 0..<20 {
            let base = seed.isMultiple(of: 2) ? Int(UInt32.max) - 400 : 0
            let lower = base + Int.random(in: 0...400, using: &rng)
            let upper = Int.random(in: lower...base + 400, using: &rng)
            let buffer = [0, 1, Int.random(in: 0...500, using: &rng)].randomElement(using: &rng)!
            let expected = spans.filter {
                max(Int($0.range.lowerBound), lower - buffer) < min(Int($0.range.upperBound), upper + buffer)
            }
            let viewport = ByteRange(lowerBound: UInt32(lower), upperBound: UInt32(upper))
            #expect(
                ViewportGating.spans(spans, intersecting: viewport, buffer: UInt32(buffer)) == expected,
                "seed \(seed) \(viewport) ±\(buffer)"
            )
        }
    }
}

/// Writes a random Rust program while interpreting its scopes: a `let` is
/// visible after its own initializer until its block ends, and hides any
/// earlier binding of the same name.
private struct ScopedProgram {
    struct Binding {
        var isParameter: Bool
        var declaration: ByteRange
        var references: [ByteRange] = []
    }

    private(set) var source = ""
    private(set) var bindings: [Binding] = []
    private(set) var unbound: [ByteRange] = []
    private var scopes: [[String: Int]] = []
    private var rng: SplitMix64

    init(seed: UInt64) {
        rng = SplitMix64(state: seed)
        for index in 0..<Int.random(in: 1...3, using: &rng) {
            scopes = [[:]]
            source += "fn f\(index)("
            for name in ["a", "b"].shuffled(using: &rng).prefix(Int.random(in: 0...2, using: &rng)) {
                bind(name, isParameter: true)
                source += ": i32, "
            }
            source += ") "
            block(depth: 0)
        }
    }

    private mutating func block(depth: Int) {
        source += "{\n"
        scopes.append([:])
        for _ in 0..<Int.random(in: 1...6, using: &rng) {
            switch Int.random(in: 0..<(depth < 3 ? 4 : 3), using: &rng) {
            case 0:
                use()
                source += ";\n"
            case 1, 2:
                source += "let "
                let name = ["a", "b", "源"].randomElement(using: &rng)!
                let range = write(name)
                source += " = 1 + "
                use()
                source += ";\n"
                declare(name, at: range, isParameter: false)
            default:
                block(depth: depth + 1)
            }
        }
        scopes.removeLast()
        source += "}\n"
    }

    private mutating func use() {
        let name = ["a", "b", "源"].randomElement(using: &rng)!
        let range = write(name)
        if let index = scopes.reversed().lazy.compactMap({ $0[name] }).first {
            bindings[index].references.append(range)
        } else {
            unbound.append(range)
        }
    }

    private mutating func bind(_ name: String, isParameter: Bool) {
        declare(name, at: write(name), isParameter: isParameter)
    }

    private mutating func declare(_ name: String, at range: ByteRange, isParameter: Bool) {
        scopes[scopes.count - 1][name] = bindings.count
        bindings.append(Binding(isParameter: isParameter, declaration: range))
    }

    private mutating func write(_ name: String) -> ByteRange {
        let lower = UInt32(source.utf8.count)
        source += name
        return ByteRange(lowerBound: lower, upperBound: UInt32(source.utf8.count))
    }
}

@Test
func localReferencesMatchAScopeInterpreter() throws {
    for seed in UInt64(0)..<150 {
        let program = ScopedProgram(seed: seed)
        let bytes = Array(program.source.utf8)
        let highlighted = try RustHighlighter().highlight(bytes: bytes)
        let document = ReaderDocument(
            bytes: bytes,
            highlightSpans: highlighted.spans,
            outlineFacets: highlighted.outlineFacets,
            localBindings: highlighted.bindings,
            referencesByBinding: highlighted.referencesByBinding
        )
        for expected in program.bindings {
            for range in [expected.declaration] + expected.references {
                let found = try #require(document.localBinding(at: range.lowerBound), "seed \(seed) \(range)")
                #expect(found.binding.declarationRange == expected.declaration, "seed \(seed) \(range)\n\(program.source)")
                #expect((found.binding.kind == .param) == expected.isParameter, "seed \(seed) \(range)")
                #expect(found.references == expected.references, "seed \(seed) \(range)\n\(program.source)")
            }
        }
        for range in program.unbound {
            #expect(document.localBinding(at: range.lowerBound) == nil, "seed \(seed) \(range)\n\(program.source)")
        }
    }
}
