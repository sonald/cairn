import CodeInsightCore
import Foundation

package func coreRange(_ node: Node) -> CodeInsightCore.ByteRange {
    CodeInsightCore.ByteRange(lowerBound: node.byteRange.lowerBound, upperBound: node.byteRange.upperBound)
}

package func text(_ node: Node, in bytes: [UInt8]) -> String? { text(coreRange(node), in: bytes) }

private func text(_ range: CodeInsightCore.ByteRange, in bytes: [UInt8]) -> String? {
    guard range.lowerBound <= range.upperBound, range.upperBound <= bytes.count else { return nil }
    return String(bytes: bytes[Int(range.lowerBound)..<Int(range.upperBound)], encoding: .utf8)
}

/// Why an extractor refuses a file.
package func extractionError(_ reason: String, code: CocoaError.Code = .featureUnsupported) -> CocoaError {
    CocoaError(code, userInfo: [NSLocalizedFailureReasonErrorKey: reason])
}

/// The nodes under `root` spelled `name`, in source order. An explicit stack,
/// not recursion: project search runs this on a cooperative thread, and a long
/// `+` chain nests thousands deep.
package func identifierRanges(
    named name: String,
    under root: Node,
    in bytes: [UInt8],
    where isIdentifier: (String) -> Bool
) -> [CodeInsightCore.ByteRange] {
    let name = Array(name.utf8)
    var hits: [CodeInsightCore.ByteRange] = []
    var pending = [root]
    while let node = pending.popLast() {
        if isIdentifier(node.kind), spells(node, name, in: bytes) { hits.append(coreRange(node)) }
        pending.append(contentsOf: node.namedChildren.reversed())
    }
    return hits
}

package func spells(_ node: Node, _ name: [UInt8], in bytes: [UInt8]) -> Bool {
    let range = node.byteRange
    return range.upperBound - range.lowerBound == UInt32(name.count)
        && bytes[Int(range.lowerBound)..<Int(range.upperBound)].elementsEqual(name)
}

/// The records of one file's index, and the scopes, regions and declarations
/// the walk is inside. Each language subclasses it with its walk.
open class ContentIndexBuilder {
    package let bytes: [UInt8]
    package let names: Interner<NameID>
    package let strings: Interner<StringID>

    package var symbols: [DeclarationFacet] = []
    package var implRelations: [ImplRelation] = []
    package private(set) var regions: [ExecutableRegionRecord] = []
    private var scopes: [ScopeRecord] = []
    package private(set) var bindings: [BindingRecord] = []
    private var supertypes: [SupertypeRelation] = []
    private var calls: [UnresolvedCall] = []
    private var imports: [ImportBinding] = []
    private var exports: [ExportRecord] = []

    package private(set) var scopeStack: [ScopeID] = []
    package private(set) var regionStack: [ExecutableRegionID] = []
    /// The facets whose bodies the walk is inside.
    package var facetStack: [UInt32] = []
    /// Where in the file the walked tree starts: a macro's body is parsed alone.
    package var offset: UInt32 = 0

    package init(bytes: [UInt8], interner: ExtractionInterners) {
        self.bytes = bytes
        names = interner.names
        strings = interner.strings
    }

    /// Runs `walk` inside the module's scope and region.
    package func build(key: ContentIndexKey, root: Node, walk: () -> Void) -> ContentIndex {
        let module = pushScope(root, kind: .module, parent: nil)
        pushRegion(root, kind: .moduleInitializer, scope: module, facet: nil)
        walk()
        return makeIndex(key: key, root: root)
    }

    package func makeIndex(key: ContentIndexKey, root: Node) -> ContentIndex {
        ContentIndex(
            key: key,
            scopes: scopes,
            bindings: bindings,
            executableRegions: regions,
            symbols: symbols,
            implRelations: implRelations,
            supertypes: supertypes,
            calls: calls,
            imports: imports,
            exports: exports,
            lineTable: LineTable(bytes: bytes),
            regions: contentRegions(in: root, language: key.languageMode.language)
        )
    }

    package func coreRange(_ node: Node) -> CodeInsightCore.ByteRange {
        let range = node.byteRange
        return CodeInsightCore.ByteRange(lowerBound: range.lowerBound + offset, upperBound: range.upperBound + offset)
    }

    package func text(_ node: Node) -> String? { TreeSitterKit.text(coreRange(node), in: bytes) }

    // MARK: Scopes and regions

    /// The innermost scope; the module's is always open during the walk.
    package var scope: ScopeID { scopeStack[scopeStack.count - 1] }
    package var isAtModuleLevel: Bool { scopeStack.count == 1 }

    package func kind(of scope: ScopeID) -> ScopeKind { scopes[Int(scope.rawValue)].kind }

    @discardableResult
    package func pushScope(_ node: Node, kind: ScopeKind, parent: ScopeID?) -> ScopeID {
        let id = ScopeID(rawValue: UInt32(scopes.count))
        scopes.append(ScopeRecord(id: id, parent: parent, kind: kind, range: coreRange(node)))
        scopeStack.append(id)
        return id
    }

    package func popScope() { scopeStack.removeLast() }

    package func pushRegion(_ node: Node, kind: ExecutableRegionKind, scope: ScopeID, facet: UInt32?) {
        let id = ExecutableRegionID(rawValue: UInt32(regions.count))
        regions.append(ExecutableRegionRecord(
            id: id, kind: kind, range: coreRange(node), enclosingScopeID: scope, associatedFacetIndex: facet
        ))
        regionStack.append(id)
    }

    package func popRegion() { regionStack.removeLast() }

    /// The nearest enclosing declaration of `kind` as a receiver type.
    package func selfType(_ kind: DeclarationKind) -> TypeRef? {
        facetStack.map { symbols[Int($0)] }.last { $0.kind == kind }.map { .selfType($0.nameRange) }
    }

    // MARK: Records

    /// The signature runs from `range` up to `body`, or to its end without one.
    @discardableResult
    package func appendFacet(
        _ kind: DeclarationKind,
        space: SymbolSpace = .value,
        name: Node,
        range: Node,
        body: Node? = nil,
        parent: UInt32?,
        hasFingerprint: Bool = true,
        typeRef: TypeRef? = nil,
        visibility: DeclarationVisibility? = nil
    ) -> UInt32? {
        guard let nameString = text(name) else { return nil }
        let index = UInt32(symbols.count)
        let whole = coreRange(range), bodyRange = body.map(coreRange)
        symbols.append(DeclarationFacet(
            symbolGroupID: SymbolGroupID(rawValue: index),
            space: space,
            kind: kind,
            nameID: names.intern(nameString),
            range: whole,
            nameRange: coreRange(name),
            parentFacetIndex: parent,
            signatureFingerprint: hasFingerprint
                ? fingerprint(whole.lowerBound, bodyRange?.lowerBound ?? whole.upperBound) : nil,
            bodyFingerprint: bodyRange.flatMap { fingerprint($0.lowerBound, $0.upperBound) },
            typeRef: typeRef,
            visibility: visibility
        ))
        return index
    }

    private func fingerprint(_ lower: UInt32, _ upper: UInt32) -> ContentID? {
        guard lower <= upper, upper <= bytes.count else { return nil }
        return ContentID.sha256(of: Array(bytes[Int(lower)..<Int(upper)]))
    }

    package func appendSupertype(_ base: Node, facet: UInt32) {
        guard let name = text(base) else { return }
        supertypes.append(SupertypeRelation(facetIndex: facet, nameID: names.intern(name), nameRange: coreRange(base)))
    }

    /// `name` is the bound name when `node` does not spell it.
    package func appendBinding(
        _ node: Node,
        name: String? = nil,
        scope: ScopeID,
        space: SymbolSpace = .value,
        kind: BindingKind,
        typeRef: TypeRef? = nil,
        hint: UnresolvedSymbolRef? = nil
    ) {
        guard let name = name ?? text(node) else { return }
        bindings.append(BindingRecord(
            scopeID: scope,
            localNameID: names.intern(name),
            space: space,
            kind: kind,
            declarationRange: coreRange(node),
            targetHint: hint,
            typeRef: typeRef
        ))
    }

    /// `argumentCount` defaults to what the call's `arguments` hold.
    package func appendCall(
        _ node: Node,
        name: Node,
        kind: CallKind,
        qualifier: Node? = nil,
        receiver: Node? = nil,
        argumentCount: UInt16? = nil
    ) {
        guard let region = regionStack.last, let nameString = text(name) else { return }
        calls.append(UnresolvedCall(
            regionID: region,
            nameID: names.intern(nameString),
            range: coreRange(node),
            nameRange: coreRange(name),
            syntacticKind: kind,
            qualifierRange: qualifier.map(coreRange),
            receiverRange: receiver.map(coreRange),
            argumentCount: argumentCount
                ?? node.child(namedField: "arguments").flatMap { UInt16(exactly: $0.namedChildren.count) }
        ))
    }

    package func appendImport(
        _ node: Node,
        from specifier: String,
        imported: String? = nil,
        local: String? = nil,
        kind: ImportKind,
        flags: ImportFlags = [],
        scope: ScopeID? = nil
    ) {
        imports.append(ImportBinding(
            moduleSpecifier: strings.intern(specifier),
            importedName: imported.map(names.intern),
            localName: local.map(names.intern),
            kind: kind,
            flags: flags,
            scopeID: scope ?? self.scope,
            range: coreRange(node)
        ))
    }

    /// `reexportsLast`: the name comes from the import just appended.
    package func appendExport(_ name: String, at node: Node, reexportsLast: Bool = false) {
        exports.append(ExportRecord(
            exportedName: names.intern(name),
            sourceBindingIndex: reexportsLast ? UInt32(imports.count - 1) : nil,
            range: coreRange(node)
        ))
    }
}
