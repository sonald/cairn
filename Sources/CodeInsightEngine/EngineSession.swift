import CodeInsightCore
import Foundation

private final class SymbolSearchCache: @unchecked Sendable {
    private let lock = NSLock()
    private var index: SymbolSearchIndex?

    func get(orBuild build: () -> SymbolSearchIndex) -> SymbolSearchIndex {
        lock.withLock {
            if let index { return index }
            let built = build()
            index = built
            return built
        }
    }
}

/// Rust impls and other supertype relations of every content, by name.
private struct ImplIndex: Sendable {
    private(set) var byTraitName: [NameID: [(ContentIndexKey, UInt32)]] = [:]
    private(set) var byTypeName: [NameID: [(ContentIndexKey, UInt32)]] = [:]
    /// Supertype relations by the base name they spell.
    private(set) var byBaseName: [NameID: [(ContentIndexKey, SupertypeRelation)]] = [:]
    /// Supertype relations spelled through `import Base as B`, by `Base`.
    private(set) var byAliasedBaseName: [NameID: [(ContentIndexKey, SupertypeRelation)]] = [:]

    init(indexes: [ContentIndexKey: ContentIndex]) {
        for (key, index) in indexes {
            for relation in index.supertypes {
                byBaseName[relation.nameID, default: []].append((key, relation))
            }
            for binding in index.imports {
                guard let imported = binding.importedName, let local = binding.localName, imported != local
                else { continue }
                byAliasedBaseName[imported, default: []] += index.supertypes.filter { $0.nameID == local }
                    .map { (key, $0) }
            }
            for relation in index.implRelations {
                if let trait = relation.traitNameID {
                    byTraitName[trait, default: []].append((key, relation.implFacetIndex))
                }
                byTypeName[relation.typeNameID, default: []].append((key, relation.implFacetIndex))
            }
        }
    }
}

public enum EngineError: Error {
    case snapshotMismatch(expected: SnapshotID, actual: SnapshotID)
    case profileMismatch(expected: AnalysisProfileID, actual: AnalysisProfileID)
}

public struct CallerResult: Sendable {
    public let callSite: SymbolOccurrenceID
    public let region: ExecutableRegionRecord
    public let associatedFacet: DeclarationFacet?
    public let certainty: Certainty
    public let dispatch: DispatchKind
    public let provenance: ResolutionProvenance
    public let completeness: Completeness
    public let evidence: [ResolutionEvidence]
}

public struct OutgoingCall: Sendable {
    public let callSite: SymbolOccurrenceID
    public let call: UnresolvedCall
    public let calleeName: String
    public let candidates: [ResolutionCandidate]
}

public struct OutgoingCallsResult: Sendable {
    public let calls: [OutgoingCall]
    public let completeness: Completeness
}

public struct ImplementationResult: Sendable {
    public let implementation: SymbolOccurrenceID
    public let typeName: String
    public let certainty: Certainty
    public let traitDefinitions: [ResolutionCandidate]
}

public final class EngineSession: Sendable {
    typealias Definition = (SymbolOccurrenceID, DeclarationFacet, PathID)

    public var manifest: SnapshotManifest { snapshotView.manifest }
    public var contentIndexes: [ContentIndexKey: ContentIndex] {
        snapshotView.contentIndexes
    }
    public var stats: IndexStats { snapshotView.stats }
    public var names: Interner<NameID> { store.names }
    public var paths: Interner<PathID> { store.paths }
    public var strings: Interner<StringID> { store.strings }
    public var analysisProfile: AnalysisProfile { snapshotView.analysisProfile }
    /// The unit's source files, indexed or not; the manifest stays the
    /// whole snapshot.
    package var activePathIDs: Set<PathID> { snapshotView.activePathIDs }

    public var snapshotID: SnapshotID { manifest.snapshotID }
    public var moduleChildren: [PathID: [NameID: PathID]] {
        moduleMap.moduleChildren
    }
    var byTypeName: [NameID: [(ContentIndexKey, UInt32)]] {
        implIndex.byTypeName
    }

    let namePosting: NamePosting
    var moduleMap: ModuleMap { snapshotView.moduleMap }
    let store: ProjectIndexStore
    let snapshotView: SnapshotView
    let extractor: any LanguageExtractor
    private let filesByPath: [PathID: FileOccurrence]
    private let contentKeysByPath: [PathID: ContentIndexKey]
    private let occurrencesByContentKey: [ContentIndexKey: [FileOccurrence]]
    private let aliasIndex: [NameID: Set<NameID>]
    private let callOwnershipByContent: [ContentIndexKey: CallOwnershipIndex]
    private let implIndex: ImplIndex
    private let symbolSearchCache = SymbolSearchCache()

    init(
        store: ProjectIndexStore,
        snapshotView: SnapshotView
    ) {
        precondition(snapshotView.store === store)
        self.store = store
        self.snapshotView = snapshotView
        extractor = snapshotView.extractor
        filesByPath = Dictionary(uniqueKeysWithValues: snapshotView.manifest.files.map { ($0.pathID, $0) })
        let contentKeysByPath = snapshotView.contentKeysByPath
        self.contentKeysByPath = contentKeysByPath
        occurrencesByContentKey = Dictionary(
            grouping: snapshotView.manifest.files.filter { contentKeysByPath[$0.pathID] != nil }
        ) { contentKeysByPath[$0.pathID]! }

        let indexes = snapshotView.contentIndexes
        var aliasIndex: [NameID: Set<NameID>] = [:]
        for binding in indexes.values.lazy.flatMap(\.imports) {
            if let importedName = binding.importedName, let localName = binding.localName {
                aliasIndex[importedName, default: []].insert(localName)
            }
        }
        self.aliasIndex = aliasIndex
        callOwnershipByContent = indexes.mapValues { CallOwnershipIndex(content: $0) }
        implIndex = ImplIndex(indexes: indexes)
        namePosting = NamePosting(indexes: indexes)
    }

    public func reprofiled(
        featureSelection: FeatureSelection
    ) -> EngineSession {
        let profile = AnalysisProfile(
            language: analysisProfile.language,
            projectRoot: analysisProfile.projectRoot,
            projectUnitName: analysisProfile.projectUnitName,
            configFingerprint: analysisProfile.configFingerprint,
            environmentFingerprint: analysisProfile.environmentFingerprint,
            featureSelection: featureSelection,
            featureNames: analysisProfile.featureNames,
            edition: analysisProfile.edition,
            trustMode: analysisProfile.trustMode
        )
        return EngineSession(
            store: store,
            snapshotView: SnapshotView(reprofiling: snapshotView, analysisProfile: profile)
        )
    }

    public func definitions(
        of name: String,
        context: QueryContext
    ) throws -> [(SymbolOccurrenceID, DeclarationFacet, PathID)] {
        try validate(context)
        return definitionOccurrences(named: names.intern(name))
    }

    public func callers(
        of name: String,
        context: QueryContext
    ) throws -> [CallerResult] {
        try validate(context)
        return callers(nameID: names.intern(name), definition: nil)
    }

    public func callers(
        of definition: SymbolOccurrenceID,
        context: QueryContext
    ) throws -> [CallerResult] {
        try validate(context)
        return facet(for: definition).map { callers(nameID: $0.nameID, definition: definition) } ?? []
    }

    private func callers(nameID: NameID, definition: SymbolOccurrenceID?) -> [CallerResult] {
        var results: [CallerResult] = []
        let resolver = Resolver(session: self)
        for callNameID in (aliasIndex[nameID] ?? []).union([nameID]) {
            for posting in namePosting.calls[callNameID] ?? [] {
                let key = namePosting.keys[Int(posting.content)]
                guard let index = contentIndexes[key] else { continue }
                let call = index.calls[Int(posting.callIndex)]
                guard let region = callOwnershipByContent[key]?.regionIndexByID[call.regionID]
                    .map({ index.executableRegions[$0] })
                else { continue }
                for file in occurrences(of: key) {
                    let resolved = resolver.resolve(file: file.pathID, offset: call.nameRange.lowerBound)
                        .filter { $0.certainty >= .probable && facet(for: $0.target) != nil }
                    let matched = resolved.first {
                        definition == nil ? facet(for: $0.target)?.nameID == nameID : $0.target == definition
                    }
                    // The call is another declaration's.
                    if definition != nil, matched == nil, !resolved.isEmpty { continue }
                    let isMethodCall = call.syntacticKind == .methodCall
                    results.append(CallerResult(
                        callSite: occurrence(.callSite, posting.callIndex, in: file.pathID),
                        region: region,
                        associatedFacet: index.facet(region.associatedFacetIndex),
                        certainty: callerCertainty(from: matched, definitionNameID: nameID),
                        dispatch: matched?.dispatch ?? (isMethodCall ? .dynamicDispatch
                            : call.syntacticKind == .macroInvocation ? .macroGenerated : .direct),
                        provenance: .fuzzyResolver,
                        completeness: .complete,
                        evidence: matched?.evidence
                            ?? [isMethodCall ? .methodNameOnly(nameID: nameID) : .nameOnly(nameID: nameID)]
                    ))
                }
            }
        }
        return results.sorted {
            $0.certainty == $1.certainty ? precedes($0.callSite, $1.callSite) : $0.certainty > $1.certainty
        }
    }

    public func outgoingCalls(
        from definition: SymbolOccurrenceID,
        context: QueryContext
    ) throws -> OutgoingCallsResult {
        try validate(context)
        guard facet(for: definition) != nil, let (key, index) = content(at: definition.pathID) else {
            return OutgoingCallsResult(calls: [], completeness: .complete)
        }
        let matching = callOwnershipByContent[key]?.callIndicesByFacet[Int(definition.localIndex)] ?? []
        let resolver = Resolver(session: self)
        return OutgoingCallsResult(calls: matching.prefix(512).map { offset in
            let call = index.calls[offset]
            return OutgoingCall(
                callSite: occurrence(.callSite, UInt32(offset), in: definition.pathID),
                call: call,
                calleeName: names.resolve(call.nameID),
                candidates: resolver.resolve(file: definition.pathID, offset: call.nameRange.lowerBound)
            )
        }, completeness: matching.count > 512 ? .truncated : .complete)
    }

    public func implementations(
        ofTrait name: String,
        context: QueryContext
    ) throws -> [ImplementationResult] {
        try validate(context)
        let traitNameID = names.intern(name)
        let traits = traitDefinitions(named: traitNameID)
        let certainty: Certainty = traits.count == 1 ? .strong : .possible
        let candidates = traits.map {
            relatedCandidate($0.0, certainty, .languageProof, .nameOnly(nameID: traitNameID))
        }
        return (implIndex.byTraitName[traitNameID] ?? []).flatMap { key, impl -> [ImplementationResult] in
            guard let index = contentIndexes[key], index.facet(impl) != nil,
                  let relation = index.implRelations.first(where: { $0.implFacetIndex == impl })
            else { return [] }
            return occurrences(of: key).map {
                ImplementationResult(
                    implementation: occurrence(.declarationFacet, impl, in: $0.pathID),
                    typeName: names.resolve(relation.typeNameID),
                    certainty: certainty,
                    traitDefinitions: candidates
                )
            }
        }.sorted { precedes($0.implementation, $1.implementation) }
    }

    private func traitDefinitions(named nameID: NameID) -> [Definition] {
        definitionOccurrences(named: nameID).filter { $0.1.kind == .rustTrait }
    }

    private func relatedCandidate(
        _ target: SymbolOccurrenceID,
        _ certainty: Certainty,
        _ provenance: ResolutionProvenance,
        _ evidence: ResolutionEvidence
    ) -> ResolutionCandidate {
        ResolutionCandidate(
            target: target, certainty: certainty, dispatch: .traitDispatch, provenance: provenance,
            completeness: .complete, evidence: [evidence]
        )
    }

    /// Declarations that name `declaration` as a direct base: Python and
    /// TypeScript classes and interfaces, Rust supertraits. A base in the
    /// declaration's own file is strong, one whose file defines its own
    /// declaration of that name is dropped; elsewhere the resolver decides,
    /// and a base it resolves to another declaration is dropped. A base spelled
    /// through `import Base as B` is looked up by `B` in the importing file.
    public func subtypes(
        of declaration: SymbolOccurrenceID,
        context: QueryContext
    ) throws -> [ResolutionCandidate] {
        try validate(context)
        let kinds: Set<DeclarationKind> = [
            .pythonClass, .typescriptClass, .typescriptInterface, .rustTrait, .goInterface, .goStruct,
        ]
        guard let base = facet(for: declaration), kinds.contains(base.kind) else { return [] }
        let resolver = Resolver(session: self)
        var results: [SymbolOccurrenceID: ResolutionCandidate] = [:]
        for (key, relation) in (implIndex.byBaseName[base.nameID] ?? [])
            + (implIndex.byAliasedBaseName[base.nameID] ?? [])
        {
            guard let index = contentIndexes[key] else { continue }
            let definesBase = index.symbols.contains {
                $0.parentFacetIndex == nil && $0.nameID == base.nameID && kinds.contains($0.kind)
            }
            for file in occurrences(of: key) {
                let target = occurrence(.declarationFacet, relation.facetIndex, in: file.pathID)
                guard target != declaration, results[target] == nil else { continue }
                if file.pathID == declaration.pathID {
                    results[target] = relatedCandidate(target, .strong, .fuzzyResolver, .sameFile(pathID: file.pathID))
                    continue
                }
                if definesBase { continue }
                var resolved = resolver.resolve(file: file.pathID, offset: relation.nameRange.lowerBound)
                // A member base (`h.Base`) can resolve to a binding in
                // another file; only this file's own import is followed.
                if resolved.contains(where: {
                    $0.target.localKind == .binding && $0.target.pathID == file.pathID
                        && index.bindings[Int($0.target.localIndex)].kind == .importBinding
                }) {
                    resolved = resolver.importTargets(named: relation.nameID, in: file.pathID)
                }
                resolved.removeAll { $0.certainty == .unresolved }
                if let match = resolved.first(where: { $0.target == declaration }) {
                    results[target] = relatedCandidate(target, match.certainty, .fuzzyResolver, match.evidence[0])
                } else if resolved.isEmpty {
                    results[target] = relatedCandidate(target, .possible, .fuzzyResolver, .nameOnly(nameID: base.nameID))
                }
            }
        }
        return results.values.sorted { precedes($0.target, $1.target) }
    }

    public func overrides(
        ofTraitMethod method: SymbolOccurrenceID,
        context: QueryContext
    ) throws -> [ResolutionCandidate] {
        try validate(context)
        guard let traitMethod = facet(for: method), traitMethod.kind == .rustMethod,
              let trait = content(at: method.pathID)?.1.facet(traitMethod.parentFacetIndex), trait.kind == .rustTrait
        else { return [] }
        let certainty: Certainty = traitDefinitions(named: trait.nameID).count == 1 ? .strong : .possible
        let targets = (implIndex.byTraitName[trait.nameID] ?? []).flatMap { key, impl in
            indices(in: contentIndexes[key]?.symbols ?? []) {
                $0.kind == .rustMethod && $0.parentFacetIndex == impl && $0.nameID == traitMethod.nameID
            }.flatMap { index in occurrences(of: key).map { occurrence(.declarationFacet, index, in: $0.pathID) } }
        }
        return Set(targets).sorted(by: precedes).map {
            relatedCandidate($0, certainty, .languageProof, .methodNameOnly(nameID: traitMethod.nameID))
        }
    }

    public func searchSymbols(
        query: String,
        limit: Int,
        boost: SearchBoost,
        context: QueryContext
    ) throws -> [SymbolSearchHit] {
        try validate(context)
        guard limit > 0 else { return [] }
        let index = symbolSearchCache.get { SymbolSearchIndex(nameIDs: namePosting.definitions.keys, names: names) }
        let recentWeights = Dictionary(
            boost.recentFiles.prefix(20).enumerated().reversed().map {
                ($0.element, Double(20 - $0.offset))
            },
            uniquingKeysWith: max
        )
        let currentDirectory = boost.currentFile.map(directory)
        var hits: [SymbolSearchHit] = []
        for candidate in index.candidates(for: query) {
            for (occurrence, facet, pathID) in definitionOccurrences(named: candidate.nameID) {
                guard let (_, contentIndex) = content(at: pathID),
                      let coordinate = contentIndex.lineTable.lineColumn(
                        at: facet.nameRange.lowerBound
                      )
                else { continue }
                var score = candidate.score + kindWeight(facet.kind)
                if pathID == boost.currentFile {
                    score += 32
                } else if let currentDirectory,
                          directory(of: pathID) == currentDirectory
                {
                    score += 12
                }
                score += recentWeights[pathID] ?? 0
                hits.append(SymbolSearchHit(
                    nameID: candidate.nameID,
                    facet: facet,
                    occurrence: occurrence,
                    path: paths.resolve(pathID),
                    line: coordinate.line,
                    column: coordinate.column,
                    score: score,
                    matchRanges: candidate.matchRanges
                ))
            }
        }
        return hits.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.path != $1.path { return $0.path < $1.path }
            return $0.occurrence.localIndex < $1.occurrence.localIndex
        }.prefix(limit).map { $0 }
    }

    public func resolve(
        file: PathID,
        offset: UInt32,
        context: QueryContext
    ) throws -> [ResolutionCandidate] {
        try validate(context)
        return Resolver(session: self).resolve(file: file, offset: offset)
    }

    /// The second hop of the lens type follow (P1): for a value binding or a
    /// field under `offset`, resolve the head type its `typeRef` spells.
    /// `.none` leaves the door open for the Exact layer (P2).
    public func typeHop(
        file: PathID,
        offset: UInt32,
        context: QueryContext
    ) throws -> TypeHopResult {
        try validate(context)
        return typeHop(file: file, offset: offset, memberHops: 0)
    }

    /// `memberHops` counts the Python attribute hops already on the stack
    /// (`resolve → typeHop of the receiver → resolve …`), so a receiver
    /// whose annotation spells the name being resolved (`config:
    /// config.Config`) stops instead of recursing forever.
    func typeHop(file: PathID, offset: UInt32, memberHops: Int) -> TypeHopResult {
        let resolver = Resolver(session: self, memberHops: memberHops)
        guard let name = typedName(at: offset, in: file, resolver), let typeRef = name.typeRef else { return .none }
        switch typeRef {
        case let .primitive(range):
            return .primitive(name: spelling(of: range, in: name.file))
        case let .genericUnbounded(parameter):
            return .genericUnbounded(name: spelling(of: parameter, in: name.file))
        case let .named(range), let .selfType(range), let .genericBound(_, range):
            return typeTargets(spelledAt: range, of: name, resolver)
        case let .constructed(range):
            // Inferred from `S::new()` / `S { .. }` (R1.2).
            guard case let .targets(targets, certainty) = typeTargets(spelledAt: range, of: name, resolver)
            else { return .none }
            return .targets(targets, certainty: min(certainty, .probable))
        case let .union(members):
            // Every member that resolves; the weakest member's certainty.
            var targets: [ResolutionCandidate] = []
            var certainty = Certainty.exact
            for member in members {
                guard case let .targets(found, foundCertainty) = typeTargets(spelledAt: member, of: name, resolver)
                else { continue }
                targets += found.filter { candidate in !targets.contains { $0.target == candidate.target } }
                certainty = min(certainty, foundCertainty)
            }
            return targets.isEmpty ? .none : .targets(targets, certainty: certainty)
        }
    }

    /// A name that may carry a spelled type: a lexical binding, a class
    /// attribute, or a Rust or Go field (P1.3).
    private struct TypedName {
        let certainty: Certainty
        /// The file that holds the record, and so the bytes its ranges are
        /// in; it may differ from the file being read.
        let file: PathID
        let nameRange: ByteRange
        let typeRef: TypeRef?
        /// nil for a field declaration.
        var binding: BindingKind?
        var isMember = true
    }

    private func typedName(at offset: UInt32, in file: PathID, _ resolver: Resolver) -> TypedName? {
        let candidates = resolver.resolve(file: file, offset: offset)
        if let found = candidates.first(where: { $0.target.localKind == .binding }) {
            guard let index = content(at: found.target.pathID)?.1 else { return nil }
            let binding = index.bindings[Int(found.target.localIndex)]
            return TypedName(
                certainty: found.certainty, file: found.target.pathID,
                nameRange: binding.declarationRange, typeRef: binding.typeRef, binding: binding.kind,
                isMember: found.evidence.contains { if case .memberBinding = $0 { true } else { false } }
            )
        }
        for found in candidates {
            guard let facet = facet(for: found.target), facet.kind == .rustField || facet.kind == .goField
            else { continue }
            return TypedName(
                certainty: found.certainty, file: found.target.pathID, nameRange: facet.nameRange, typeRef: facet.typeRef
            )
        }
        return nil
    }

    /// R7.1: the spelled source text of the binding or field under the first
    /// hop — `ps: &S`, `&self`, `made`, `inner: Inner` — plus its kind.
    public func bindingSpelling(
        file: PathID,
        offset: UInt32,
        context: QueryContext
    ) throws -> (text: String, kind: TypeHopViaKind, boundNote: String?)? {
        try validate(context)
        guard let name = typedName(at: offset, in: file, Resolver(session: self)),
              let bytes = sourceBytes(at: name.file)
        else { return nil }
        let text = Self.bindingSpellingText(bytes: bytes, nameRange: name.nameRange)
        let kind: TypeHopViaKind = if name.isMember {
            .field
        } else if name.binding != .param {
            .letBinding
        } else {
            text == "self" || text.hasSuffix("self") && text.contains("&") ? .receiver : .parameter
        }
        guard name.binding != nil, case let .genericBound(parameter, bound) = name.typeRef else { return (text, kind, nil) }
        return (text, kind, spelling(of: parameter, in: name.file) + ":" + spelling(of: bound, in: name.file))
    }

    private func spelling(of range: ByteRange, in file: PathID) -> String {
        guard let bytes = sourceBytes(at: file), Int(range.lowerBound) < bytes.count else { return "" }
        return String(decoding: bytes[Int(range.lowerBound)..<min(Int(range.upperBound), bytes.count)], as: UTF8.self)
    }

    /// Expands a declaration name range to the full binding spelling: a
    /// leading `&`/`mut` for receivers and, when a `: type` annotation
    /// follows, the type up to the first top-level separator.
    private static func bindingSpellingText(bytes: [UInt8], nameRange: ByteRange) -> String {
        func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }
        var start = Int(nameRange.lowerBound)
        while true {
            let before = bytes[..<(bytes[..<start].lastIndex { !isBlank($0) }.map { $0 + 1 } ?? 0)]
            guard let modifier = ["&", "mut"].first(where: { before.suffix($0.utf8.count).elementsEqual($0.utf8) })
            else { break }
            start = before.endIndex - modifier.utf8.count
        }
        var end = Int(nameRange.upperBound)
        let annotation = bytes[end...].drop(while: isBlank)
        if annotation.count > 1, annotation.starts(with: ":".utf8), !annotation.starts(with: "::".utf8) {
            var depth = 0
            end = annotation.firstIndex { byte in
                switch UnicodeScalar(byte) {
                case "<", "(":
                    depth += 1
                case ">", ")":
                    if depth == 0 { return true }
                    depth -= 1
                case ",", "=", ";", "{", "}":
                    return depth == 0
                default:
                    break
                }
                return false
            } ?? bytes.count
        }
        return String(decoding: bytes[start..<end], as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    /// Resolves the type spelled at `range` and keeps type-kind facets. The
    /// result certainty is the weaker of the two hops.
    private func typeTargets(
        spelledAt range: ByteRange, of name: TypedName, _ resolver: Resolver
    ) -> TypeHopResult {
        let resolved = resolver.resolve(file: name.file, offset: range.lowerBound).filter {
            facet(for: $0.target).map { Self.typeKinds.contains($0.kind) } ?? false
        }
        if let first = resolved.first {
            return .targets(resolved, certainty: min(name.certainty, first.certainty))
        }
        // Some grammars do not index annotation positions (TS type
        // annotations, quoted Python annotations), so `resolve` answers
        // nothing there. Fall back to the head name's definition
        // occurrences at name-only certainty.
        let head = spelling(of: range, in: name.file)
        guard !head.isEmpty else { return .none }
        let nameID = names.intern(head)
        let named = definitionOccurrences(named: nameID).filter { Self.typeKinds.contains($0.1.kind) }.map {
            ResolutionCandidate(
                target: $0.0, certainty: .possible, dispatch: .direct, provenance: .fuzzyResolver,
                completeness: .complete, evidence: [.nameOnly(nameID: nameID)]
            )
        }
        return named.isEmpty ? .none : .targets(named, certainty: min(name.certainty, .possible))
    }

    static let typeKinds: Set<DeclarationKind> = [
        .rustStruct, .rustEnum, .rustTrait, .rustTypeAlias,
        .pythonClass, .typescriptClass,
        .typescriptInterface, .typescriptTypeAlias, .typescriptEnum,
        .goStruct, .goInterface, .goType,
    ]

    public func tokenRange(
        file: PathID,
        offset: UInt32,
        context: QueryContext
    ) throws -> ByteRange? {
        try validate(context)
        return Resolver(session: self).tokenRange(file: file, offset: offset)
    }

    package func content(at pathID: PathID) -> (ContentIndexKey, ContentIndex)? {
        guard let key = contentKeysByPath[pathID],
              let index = contentIndexes[key]
        else { return nil }
        return (key, index)
    }

    /// CLI read access to a file's content index (type hop output, R8.1).
    public func contentForCLI(at pathID: PathID) -> ContentIndex? {
        content(at: pathID)?.1
    }

    func occurrence(_ kind: LocalOccurrenceKind, _ index: UInt32, in file: PathID) -> SymbolOccurrenceID {
        SymbolOccurrenceID(snapshotID: snapshotID, pathID: file, localKind: kind, localIndex: index)
    }

    /// By path, then by place in the file.
    func precedes(_ lhs: SymbolOccurrenceID, _ rhs: SymbolOccurrenceID) -> Bool {
        guard lhs.pathID != rhs.pathID else { return lhs.localIndex < rhs.localIndex }
        return paths.resolve(lhs.pathID) < paths.resolve(rhs.pathID)
    }

    func definitionOccurrences(named nameID: NameID) -> [Definition] {
        (namePosting.definitions[nameID] ?? []).flatMap { posting -> [Definition] in
            let key = namePosting.keys[Int(posting.content)]
            guard let facet = contentIndexes[key]?.facet(posting.facetIndex) else { return [] }
            return occurrences(of: key).map {
                (occurrence(.declarationFacet, posting.facetIndex, in: $0.pathID), facet, $0.pathID)
            }
        }.sorted { precedes($0.0, $1.0) }
    }

    func directory(of pathID: PathID) -> String {
        paths.resolve(pathID).split(separator: "/").dropLast()
            .joined(separator: "/")
    }

    /// nil when no source file of this snapshot has the content; throws
    /// when its bytes cannot be read back with the same identity.
    package func sourceBytes(for contentID: ContentID) throws -> [UInt8]? {
        try snapshotView.sourceBytes(for: contentID)
    }

    /// nil for a file that is not a source, and for one that cannot be read
    /// back; callers that can report the difference use `capturedSource`.
    package func sourceBytes(at pathID: PathID) -> [UInt8]? {
        filesByPath[pathID].flatMap { try? sourceBytes(for: $0.contentID) }
    }

    /// nil when the path is not a source file of this snapshot.
    package func capturedSource(
        atManifestPath path: String
    ) throws -> (contentID: ContentID, bytes: [UInt8])? {
        guard let file = manifest.files.first(where: {
            paths.resolve($0.pathID) == path
        }), let bytes = try sourceBytes(for: file.contentID)
        else { return nil }
        return (file.contentID, bytes)
    }

    func occurrences(of key: ContentIndexKey) -> [FileOccurrence] {
        occurrencesByContentKey[key] ?? []
    }

    private func facet(for occurrence: SymbolOccurrenceID) -> DeclarationFacet? {
        guard occurrence.snapshotID == snapshotID else { return nil }
        return content(at: occurrence.pathID)?.1.facet(for: occurrence)
    }

    func validate(_ context: QueryContext) throws {
        guard context.snapshotID == snapshotID else {
            throw EngineError.snapshotMismatch(
                expected: snapshotID,
                actual: context.snapshotID
            )
        }
        guard context.analysisProfileID == analysisProfile.id else {
            throw EngineError.profileMismatch(
                expected: analysisProfile.id,
                actual: context.analysisProfileID
            )
        }
        // M0 不校验 generation。
    }

    private func callerCertainty(from candidate: ResolutionCandidate?, definitionNameID: NameID) -> Certainty {
        guard let candidate else { return .possible }
        for evidence in candidate.evidence {
            switch evidence {
            case .receiverType:
                return candidate.certainty
            case .uniqueImport where candidate.certainty == .strong:
                return .strong
            case let .sameFile(pathID) where candidate.certainty == .strong:
                // A Go method has no parent but is not a package-level name.
                let named = indices(in: content(at: pathID)?.1.symbols ?? []) {
                    $0.parentFacetIndex == nil && $0.nameID == definitionNameID && $0.kind != .goMethod
                }
                if named.count == 1 { return .strong }
            default:
                continue
            }
        }
        return .possible
    }

    private func kindWeight(_ kind: DeclarationKind) -> Double {
        switch kind {
        case .rustFn, .pythonFunction, .typescriptFunction, .goFunction, .swiftFunction: 24
        case .rustStruct, .pythonClass, .typescriptClass, .goStruct, .swiftStruct, .swiftClass: 22
        case .rustMethod, .goMethod: 20
        case .rustEnum, .rustTrait, .typescriptInterface, .typescriptEnum, .goInterface, .swiftEnum,
             .swiftProtocol: 18
        case .rustMacro: 16
        case .rustTypeAlias, .rustMod, .typescriptTypeAlias, .goType, .swiftTypeAlias: 14
        case .rustEnumVariant, .typescriptEnumMember: 12
        case .rustConst, .rustStatic, .pythonVariable, .goConst, .goVar, .swiftProperty, .swiftEnumCase: 10
        case .rustImpl, .swiftExtension: 8
        case .rustField, .goField: 0
        }
    }
}

/// Result of the syntactic type hop (P1.3).
public enum TypeHopResult: Sendable {
    case targets([ResolutionCandidate], certainty: Certainty)
    case primitive(name: String)
    case genericUnbounded(name: String)
    /// Nothing spelled at the syntax level; the Exact layer may still answer.
    case none
}

/// What the first hop of a type hop points at (R7.1).
public enum TypeHopViaKind: Sendable {
    case parameter
    case letBinding
    case receiver
    case field
}
