import Foundation

public enum LanguageID: UInt8, Codable, Sendable {
    case rust = 0
    case python = 1
    case typescript = 2
    case javascript = 3
    case go = 4
    case swift = 5

    /// Lowercased, it is also part of every analysis profile's identity.
    public var displayName: String {
        switch self {
        case .rust: "Rust"
        case .python: "Python"
        case .typescript: "TypeScript"
        case .javascript: "JavaScript"
        case .go: "Go"
        case .swift: "Swift"
        }
    }
}

public struct LanguageMode: Codable, Hashable, Sendable {
    public let language: LanguageID
    public let variant: String?

    public init(language: LanguageID, variant: String? = nil) {
        self.language = language
        self.variant = variant?.precomposedStringWithCanonicalMapping
    }

    public static func classify(path: String, language: LanguageID) -> LanguageMode? {
        switch language {
        case .rust, .python, .go, .swift:
            let stringPath = path as NSString
            var pathExtension = stringPath.pathExtension
            if pathExtension.isEmpty {
                let lastComponent = stringPath.lastPathComponent
                if lastComponent == "." || lastComponent == ".." {
                    // Preserve URL normalization for callers passing a directory traversal.
                    pathExtension = URL(fileURLWithPath: path).pathExtension
                }
            }
            let expected = switch language {
            case .rust: "rs"
            case .python: "py"
            case .swift: "swift"
            default: "go"
            }
            guard pathExtension == expected else {
                return nil
            }
            return LanguageMode(language: language)
        case .typescript, .javascript:
            guard language == .typescript else { return nil }
            if path.hasSuffix(".ts")
                && !path.hasSuffix(".d.ts")
                && !path.hasSuffix(".mts")
                && !path.hasSuffix(".cts")
            {
                return LanguageMode(language: .typescript)
            }
            if path.hasSuffix(".tsx") {
                return LanguageMode(language: .typescript, variant: "tsx")
            }
            return nil
        }
    }

    /// Languages a project can be analyzed in, in `rawValue` order.
    public static let supported: [LanguageID] = [.rust, .python, .typescript, .go, .swift]

    /// Classifies against every supported language. Only snapshot language
    /// detection uses this; everything else classifies against the
    /// project's current set so a language it does not analyze stays a
    /// plain preview.
    public static func classify(path: String) -> LanguageMode? {
        classify(path: path, languages: supported)
    }

    package static func classify(
        path: String,
        languages: [LanguageID]
    ) -> LanguageMode? {
        for language in languages {
            if let mode = classify(path: path, language: language) {
                return mode
            }
        }
        return nil
    }

}

/// Whether `path` lies in the project unit rooted at `root`; `.` holds
/// every path.
package func isWithin(root: String, path: String) -> Bool {
    root == "." || root.isEmpty
        || path == root
        || path.hasPrefix(root + "/")
}

/// The deepest of `roots` that holds `path`. A source belongs to exactly
/// this one unit of its language, so nested units never share files.
package func deepestUnitRoot(containing path: String, among roots: [String]) -> String? {
    deepestUnitRootLookup(among: roots)(path)
}

/// `deepestUnitRoot(containing:among:)` prepared once for many paths. A
/// lookup walks the path and its ancestor directories, deepest first,
/// through a table of the roots, so it costs the path's depth rather than
/// the root count. `.` and the empty root hold everything; the first of
/// them in `roots` is the fallback. Duplicate roots keep their first
/// spelling, as the scan did.
package func deepestUnitRootLookup(among roots: [String]) -> (String) -> String? {
    let projectRoot = roots.first { $0 == "." || $0.isEmpty }
    let nested = Dictionary(
        roots.lazy.filter { $0 != "." && !$0.isEmpty }.map { (Substring($0), $0) },
        uniquingKeysWith: { first, _ in first }
    )
    return { path in
        var candidate = Substring(path)
        while true {
            if let root = nested[candidate] { return root }
            guard let slash = candidate.lastIndex(of: "/") else { return projectRoot }
            candidate = candidate[..<slash]
        }
    }
}

public struct ContentIndexKey: Codable, Hashable, Sendable {
    public let contentID: ContentID
    public let languageMode: LanguageMode
    public let grammarVersion: UInt32
    public let extractorVersion: UInt32

    public init(
        contentID: ContentID,
        languageMode: LanguageMode,
        grammarVersion: UInt32,
        extractorVersion: UInt32
    ) {
        self.contentID = contentID
        self.languageMode = languageMode
        self.grammarVersion = grammarVersion
        self.extractorVersion = extractorVersion
    }
}

public enum DeclarationKind: UInt8, Codable, Sendable {
    case rustFn
    case rustStruct
    case rustEnum
    case rustTrait
    case rustImpl
    case rustMod
    case rustConst
    case rustStatic
    case rustTypeAlias
    case rustMethod
    case rustField
    case pythonFunction = 11
    case pythonClass = 12
    case typescriptFunction = 13
    case typescriptClass = 14
    case typescriptInterface = 15
    case typescriptTypeAlias = 16
    case typescriptEnum = 17
    case rustEnumVariant = 18
    case rustMacro = 19
    /// A module-level `name = …` (first assignment per name and file).
    case pythonVariable = 20
    case goFunction = 21
    /// A function with a receiver; the receiver's base type name is in the
    /// file's `implRelations`.
    case goMethod = 22
    case goStruct = 23
    case goInterface = 24
    /// Any other `type T …` declaration, including `type T = U`.
    case goType = 25
    case goConst = 26
    case goVar = 27
    case goField = 28
    /// A member of a TypeScript `enum`; its parent is the enum.
    case typescriptEnumMember = 29
    case swiftFunction, swiftStruct, swiftEnum, swiftClass, swiftProtocol
    case swiftExtension, swiftProperty, swiftTypeAlias, swiftEnumCase
}

/// The visibility modifier written at a declaration (`pub`, `export`, a
/// leading `_`). It is syntax, not reachability: a `pub` item in a private
/// module is still `.public`. `nil` on a facet means the language gives the
/// declaration no modifier of its own (impl blocks, trait members).
public enum DeclarationVisibility: UInt8, Codable, Sendable {
    case `public`
    /// `pub(crate)`, `pub(super)`, `pub(in …)`, TypeScript `protected`.
    case restricted
    case `private`
}

public struct SymbolGroupID: Codable, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }
}

public struct DeclarationFacet: Codable, Sendable {
    public let symbolGroupID: SymbolGroupID
    public let space: SymbolSpace
    public let kind: DeclarationKind
    public package(set) var nameID: NameID
    public let range: ByteRange
    public let nameRange: ByteRange
    public let parentFacetIndex: UInt32?
    public let signatureFingerprint: ContentID?
    public let bodyFingerprint: ContentID?
    /// Where a field's type is spelled (only fields carry it today).
    public let typeRef: TypeRef?
    public private(set) var visibility: DeclarationVisibility?

    public init(
        symbolGroupID: SymbolGroupID,
        space: SymbolSpace,
        kind: DeclarationKind,
        nameID: NameID,
        range: ByteRange,
        nameRange: ByteRange,
        parentFacetIndex: UInt32?,
        signatureFingerprint: ContentID?,
        bodyFingerprint: ContentID?,
        typeRef: TypeRef? = nil,
        visibility: DeclarationVisibility? = nil
    ) {
        self.symbolGroupID = symbolGroupID
        self.space = space
        self.kind = kind
        self.nameID = nameID
        self.range = range
        self.nameRange = nameRange
        self.parentFacetIndex = parentFacetIndex
        self.signatureFingerprint = signatureFingerprint
        self.bodyFingerprint = bodyFingerprint
        self.typeRef = typeRef
        self.visibility = visibility
    }

    /// The same facet with another visibility (extractors that learn it
    /// after the walk, such as TypeScript's trailing `export { x }`).
    public func with(visibility: DeclarationVisibility?) -> DeclarationFacet {
        var facet = self
        facet.visibility = visibility
        return facet
    }
}

public struct ImplRelation: Codable, Sendable {
    public let implFacetIndex: UInt32
    public package(set) var traitNameID: NameID?
    public let traitNameRange: ByteRange?
    public package(set) var typeNameID: NameID

    public init(
        implFacetIndex: UInt32,
        traitNameID: NameID?,
        traitNameRange: ByteRange?,
        typeNameID: NameID
    ) {
        self.implFacetIndex = implFacetIndex
        self.traitNameID = traitNameID
        self.traitNameRange = traitNameRange
        self.typeNameID = typeNameID
    }
}

/// A base a declaration names: a Python class base, a TypeScript
/// `extends`/`implements` type, or a Rust supertrait. Only the last
/// identifier is kept (`mod.Base[T]` records `Base`).
public struct SupertypeRelation: Codable, Sendable {
    public let facetIndex: UInt32
    public package(set) var nameID: NameID
    public let nameRange: ByteRange

    public init(facetIndex: UInt32, nameID: NameID, nameRange: ByteRange) {
        self.facetIndex = facetIndex
        self.nameID = nameID
        self.nameRange = nameRange
    }
}

public enum ContentRegionKind: UInt8, Codable, Sendable {
    case comment
    case string
}

/// A syntax region. Indexes store these in source order without overlaps.
public struct ContentRegion: Codable, Equatable, Sendable {
    public let range: ByteRange
    public let kind: ContentRegionKind

    public init(range: ByteRange, kind: ContentRegionKind) {
        self.range = range
        self.kind = kind
    }

    // A compact tuple avoids repeating field names for every literal and comment.
    public init(from decoder: Decoder) throws {
        var values = try decoder.unkeyedContainer()
        let lower = try values.decode(UInt32.self)
        let upper = try values.decode(UInt32.self)
        guard lower < upper else {
            throw DecodingError.dataCorruptedError(in: values, debugDescription: "Empty or reversed content region")
        }
        range = ByteRange(lowerBound: lower, upperBound: upper)
        kind = try values.decode(ContentRegionKind.self)
        guard values.isAtEnd else {
            throw DecodingError.dataCorruptedError(in: values, debugDescription: "Extra content region fields")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.unkeyedContainer()
        try values.encode(range.lowerBound)
        try values.encode(range.upperBound)
        try values.encode(kind)
    }
}

public struct ContentIndex: Codable, Sendable {
    public let key: ContentIndexKey
    public let scopes: [ScopeRecord]
    public private(set) var bindings: [BindingRecord]
    public let executableRegions: [ExecutableRegionRecord]
    public private(set) var symbols: [DeclarationFacet]
    public private(set) var implRelations: [ImplRelation]
    public private(set) var supertypes: [SupertypeRelation]
    public private(set) var calls: [UnresolvedCall]
    public private(set) var imports: [ImportBinding]
    public private(set) var exports: [ExportRecord]
    public let lineTable: LineTable
    public let regions: [ContentRegion]

    public init(
        key: ContentIndexKey,
        scopes: [ScopeRecord],
        bindings: [BindingRecord],
        executableRegions: [ExecutableRegionRecord],
        symbols: [DeclarationFacet],
        implRelations: [ImplRelation] = [],
        supertypes: [SupertypeRelation] = [],
        calls: [UnresolvedCall],
        imports: [ImportBinding],
        exports: [ExportRecord],
        lineTable: LineTable,
        regions: [ContentRegion] = []
    ) {
        self.key = key
        self.scopes = scopes
        self.bindings = bindings
        self.executableRegions = executableRegions
        self.symbols = symbols
        self.implRelations = implRelations
        self.supertypes = supertypes
        self.calls = calls
        self.imports = imports
        self.exports = exports
        self.lineTable = lineTable
        self.regions = regions
    }

    /// Moves the names and strings of every record to other interners.
    package mutating func rename(names: (NameID) -> NameID, strings: (StringID) -> StringID) {
        for i in bindings.indices {
            bindings[i].localNameID = names(bindings[i].localNameID)
            if let hint = bindings[i].targetHint { bindings[i].targetHint?.nameID = names(hint.nameID) }
        }
        for i in symbols.indices { symbols[i].nameID = names(symbols[i].nameID) }
        for i in implRelations.indices {
            implRelations[i].traitNameID = implRelations[i].traitNameID.map(names)
            implRelations[i].typeNameID = names(implRelations[i].typeNameID)
        }
        for i in supertypes.indices { supertypes[i].nameID = names(supertypes[i].nameID) }
        for i in calls.indices { calls[i].nameID = names(calls[i].nameID) }
        for i in imports.indices {
            imports[i].moduleSpecifier = strings(imports[i].moduleSpecifier)
            imports[i].importedName = imports[i].importedName.map(names)
            imports[i].localName = imports[i].localName.map(names)
        }
        for i in exports.indices { exports[i].exportedName = names(exports[i].exportedName) }
    }

    /// The declaration at `index`; nil when the file has none there.
    public func facet(_ index: UInt32?) -> DeclarationFacet? {
        guard let index, symbols.indices.contains(Int(index)) else { return nil }
        return symbols[Int(index)]
    }

    /// The declaration `occurrence` names; nil for bindings, calls and imports.
    public func facet(for occurrence: SymbolOccurrenceID) -> DeclarationFacet? {
        occurrence.localKind == .declarationFacet ? facet(occurrence.localIndex) : nil
    }

    /// Whether one of `offsets` is where the declaration at `facet` names its
    /// base `name`: the recorded base, or the `import name as Base` that the
    /// recorded base comes through.
    public func derives(_ facet: UInt32, from name: NameID, at offsets: some Collection<UInt32>) -> Bool {
        supertypes.contains { base in
            base.facetIndex == facet && (offsets.contains(base.nameRange.lowerBound) || imports.contains { binding in
                binding.importedName == name && binding.localName == base.nameID
                    && offsets.contains(where: binding.range.contains)
            })
        }
    }

    /// Where the file names `occurrence`: a declaration's name, or the whole
    /// call or import.
    public func range(of occurrence: SymbolOccurrenceID) -> ByteRange? {
        let index = Int(occurrence.localIndex)
        return switch occurrence.localKind {
        case .declarationFacet: facet(for: occurrence)?.nameRange
        case .binding: bindings.indices.contains(index) ? bindings[index].declarationRange : nil
        case .callSite: calls.indices.contains(index) ? calls[index].range : nil
        case .importBinding: imports.indices.contains(index) ? imports[index].range : nil
        }
    }
}

public struct ExtractionInterners: Sendable {
    public let names: Interner<NameID>
    public let strings: Interner<StringID>

    public init(
        names: Interner<NameID>,
        strings: Interner<StringID>
    ) {
        self.names = names
        self.strings = strings
    }
}

public protocol LanguageExtractor: Sendable {
    var language: LanguageID { get }
    var grammarVersion: UInt32 { get }
    var extractorVersion: UInt32 { get }

    /// Content extraction interns syntax names and free-form strings. Paths are
    /// intentionally absent because they belong to SnapshotManifest.
    func extract(
        bytes: [UInt8],
        key: ContentIndexKey,
        interner: ExtractionInterners
    ) throws -> ContentIndex

    func extractWithDiagnostics(
        bytes: [UInt8],
        key: ContentIndexKey,
        interner: ExtractionInterners
    ) throws -> (index: ContentIndex, containsErrorNodes: Bool)

    func identifierRanges(
        named name: String,
        in bytes: [UInt8],
        mode: LanguageMode
    ) throws -> [ByteRange]
}

public extension LanguageExtractor {
    func extract(
        bytes: [UInt8],
        key: ContentIndexKey,
        interner: ExtractionInterners
    ) throws -> ContentIndex {
        try extractWithDiagnostics(
            bytes: bytes,
            key: key,
            interner: interner
        ).index
    }
}
