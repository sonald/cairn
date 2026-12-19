import Foundation

/// Structural Swift indexing without compiler services or a build of the user's project.
/// Positions are UTF-8 offsets throughout. Only named, balanced bodies own calls.
public struct SwiftExtractor: LanguageExtractor {
    public init() {}
    public let language: LanguageID = .swift
    public let grammarVersion: UInt32 = 1
    public let extractorVersion: UInt32 = 1

    private typealias Token = (text: String, range: ByteRange)
    private static let declarations: [String: DeclarationKind] = [
        "struct": .swiftStruct, "class": .swiftClass, "actor": .swiftClass, "enum": .swiftEnum,
        "protocol": .swiftProtocol, "extension": .swiftExtension, "func": .swiftFunction,
        "init": .swiftFunction, "var": .swiftProperty, "let": .swiftProperty,
        "typealias": .swiftTypeAlias, "case": .swiftEnumCase,
    ]

    public func identifierRanges(named name: String, in bytes: [UInt8], mode: LanguageMode) throws -> [ByteRange] {
        guard mode == LanguageMode(language: .swift) else { throw CocoaError(.featureUnsupported) }
        return lex(bytes).tokens.compactMap { $0.text == name ? $0.range : nil }
    }

    public func extractWithDiagnostics(
        bytes: [UInt8], key: ContentIndexKey, interner: ExtractionInterners
    ) throws -> (index: ContentIndex, containsErrorNodes: Bool) {
        guard key.languageMode == LanguageMode(language: .swift) else { throw CocoaError(.featureUnsupported) }
        let scanned = lex(bytes)
        let tokens = scanned.tokens
        var stack: [Int] = []
        var closes: [Int: Int] = [:]
        var malformed = false
        for (i, token) in tokens.enumerated() {
            if token.text == "{" { stack.append(i) }
            if token.text == "}" {
                if let start = stack.popLast() { closes[start] = i } else { malformed = true }
            }
        }
        var scopes = [ScopeRecord(
            id: ScopeID(rawValue: 0), parent: nil, kind: .module,
            range: ByteRange(lowerBound: 0, upperBound: UInt32(bytes.count))
        )]
        var symbols: [DeclarationFacet] = []
        var regions: [ExecutableRegionRecord] = []
        var calls: [UnresolvedCall] = []
        var owners: [(end: Int, facet: UInt32, region: ExecutableRegionID?, scope: ScopeID)] = []
        let nonCalls: Set<String> = ["if", "guard", "switch", "while", "for", "return", "catch", "try", "await", "in"]
        var i = 0
        while i < tokens.count {
            defer { i += 1 }
            while let owner = owners.last, owner.end <= i { owners.removeLast() }
            let token = tokens[i]
            let word = token.text
            let previous = i == 0 ? "" : tokens[i - 1].text
            let next = i + 1 < tokens.count ? tokens[i + 1].text : ""
            if let region = owners.last?.region {
                if next == "(", previous != "func", Self.isName(word), !nonCalls.contains(word) {
                    calls.append(UnresolvedCall(
                        regionID: region, nameID: interner.names.intern(word), range: token.range,
                        nameRange: token.range, syntacticKind: previous == "." ? .methodCall : .directCall,
                        qualifierRange: nil, receiverRange: nil, argumentCount: nil
                    ))
                }
                continue
            }
            if word == "{", let end = closes[i] { i = end; continue }
            guard let kind = Self.declarations[word], previous != ".", previous != "import",
                  word != "class" || !["func", "var", "subscript"].contains(next),
                  word != "case" || owners.last.map({ symbols[Int($0.facet)].kind == .swiftEnum }) == true,
                  word == "init" || Self.isName(next) else { continue }
            let nameIndex = word == "init" ? i : i + 1
            let name = tokens[nameIndex]
            var end = nameIndex
            var body: Int?
            var parens = 0
            for j in (nameIndex + 1)..<tokens.count {
                let part = tokens[j].text
                if part == "}" { break }
                if parens == 0 {
                    if part == ";" { break }
                    if part == "{" {
                        if closes[j] != nil { body = j }
                        break
                    }
                    if Self.declarations[part] != nil && tokens[j - 1].text != "." { break }
                    if kind.shape == .value || kind == .swiftTypeAlias {
                        let gap = Int(tokens[j - 1].range.upperBound)..<Int(tokens[j].range.lowerBound)
                        if bytes[gap].contains(10) || part == "," { break }
                    }
                }
                if part == "(" { parens += 1 }
                if part == ")" { parens = max(0, parens - 1) }
                end = j
            }
            let close = body.flatMap { closes[$0] }
            let range = ByteRange(lowerBound: token.range.lowerBound, upperBound: tokens[close ?? end].range.upperBound)
            let id = UInt32(symbols.count)
            let signature = Int(range.lowerBound)..<Int(tokens[end].range.upperBound)
            symbols.append(DeclarationFacet(
                symbolGroupID: SymbolGroupID(rawValue: id),
                space: kind.shape == .function || kind.shape == .value ? .value : .type,
                kind: kind, nameID: interner.names.intern(name.text), range: range, nameRange: name.range,
                parentFacetIndex: owners.last?.facet,
                signatureFingerprint: ContentID.sha256(of: Data(bytes[signature])),
                bodyFingerprint: body.map { ContentID.sha256(of: Data(bytes[Int(tokens[$0].range.lowerBound)..<Int(range.upperBound)])) }
            ))
            guard let body, let close else { i = end; continue }
            i = body
            if kind.shape == .value { i = close; continue }
            let scope = ScopeID(rawValue: UInt32(scopes.count))
            scopes.append(ScopeRecord(
                id: scope, parent: owners.last?.scope ?? scopes[0].id,
                kind: kind == .swiftFunction ? .function : .class, range: range
            ))
            var region: ExecutableRegionID?
            if kind == .swiftFunction {
                let regionID = ExecutableRegionID(rawValue: UInt32(regions.count))
                regions.append(ExecutableRegionRecord(
                    id: regionID, kind: owners.isEmpty ? .function : .method, range: range,
                    enclosingScopeID: scope, associatedFacetIndex: id
                ))
                region = regionID
            }
            owners.append((close, id, region, scope))
        }
        let index = ContentIndex(
            key: key, scopes: scopes, bindings: [], executableRegions: regions, symbols: symbols,
            calls: calls, imports: [], exports: [], lineTable: LineTable(bytes: bytes), regions: scanned.regions
        )
        return (index, malformed || !stack.isEmpty)
    }

    private static func isName(_ text: String) -> Bool {
        guard let first = text.utf8.first else { return false }
        return first >= 128 || first == 95 || (65...90).contains(first) || (97...122).contains(first)
    }

    private func lex(_ bytes: [UInt8]) -> (tokens: [Token], regions: [ContentRegion]) {
        var tokens: [Token] = [], regions: [ContentRegion] = []
        var i = 0
        func byte(_ position: Int) -> UInt8 { position < bytes.count ? bytes[position] : 0 }
        func word(_ b: UInt8) -> Bool {
            b >= 128 || b == 95 || (65...90).contains(b) || (97...122).contains(b) || (48...57).contains(b)
        }
        while i < bytes.count {
            if bytes[i] <= 32 { i += 1; continue }
            let start = i
            var kind: ContentRegionKind?
            if byte(i) == 47 && byte(i + 1) == 47 {
                kind = .comment
                while i < bytes.count && byte(i) != 10 { i += 1 }
            } else if byte(i) == 47 && byte(i + 1) == 42 {
                kind = .comment
                var depth = 1
                i += 2
                while i < bytes.count && depth > 0 {
                    if byte(i) == 47 && byte(i + 1) == 42 { depth += 1; i += 2 }
                    else if byte(i) == 42 && byte(i + 1) == 47 { depth -= 1; i += 2 }
                    else { i += 1 }
                }
            } else {
                while byte(i) == 35 { i += 1 }
                if i > start && byte(i) == 47 {
                    // Extended regex literals can contain unmatched quotes and braces.
                    let hashes = i - start
                    kind = .string
                    i += 1
                    while i < bytes.count {
                        if byte(i) == 47 && (1...hashes).allSatisfy({ byte(i + $0) == 35 }) {
                            i += hashes + 1
                            break
                        }
                        i += 1
                    }
                } else if byte(i) == 34 {
                    kind = .string
                    let hashes = i - start
                    let quotes = byte(i + 1) == 34 && byte(i + 2) == 34 ? 3 : 1
                    i += quotes
                    while i < bytes.count {
                        if byte(i) == 92 && hashes == 0 { i = min(i + 2, bytes.count); continue }
                        if byte(i) == 34 && (0..<quotes).allSatisfy({ byte(i + $0) == 34 })
                            && (0..<hashes).allSatisfy({ byte(i + quotes + $0) == 35 }) {
                            i += quotes + hashes
                            break
                        }
                        i += 1
                    }
                } else if i == start {
                    i += 1
                    if word(bytes[start]) { while word(byte(i)) { i += 1 } }
                }
            }
            let range = ByteRange(lowerBound: UInt32(start), upperBound: UInt32(i))
            if let kind { regions.append(ContentRegion(range: range, kind: kind)) }
            else { tokens.append((String(decoding: bytes[start..<i], as: UTF8.self), range)) }
        }
        return (tokens, regions)
    }
}
