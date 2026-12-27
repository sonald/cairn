import CodeInsightCore

/// The positions of the matching `records`, as a content index refers to them.
func indices<Record>(in records: [Record], where matches: (Record) -> Bool) -> [UInt32] {
    records.indices.filter { matches(records[$0]) }.map { UInt32($0) }
}

/// Answers what a name in a file of `session` refers to, for a query the
/// session has validated.
struct Resolver {
    let session: EngineSession
    /// Attribute hops already on the stack; see `EngineSession.resolve`.
    var memberHops = 0
    private var language: LanguageID { session.analysisProfile.language }

    /// The name at an offset, and how it was found.
    private struct LocatedName {
        let range: ByteRange
        let nameID: NameID
        var call: UnresolvedCall?
        var importIndex: UInt32?
        /// Only an identifier in the text; no record of the file is named by it.
        var identifierFallback = false
    }

    func tokenRange(file: PathID, offset: UInt32) -> ByteRange? {
        session.content(at: file).flatMap { _, index in
            locatedName(at: offset, in: index, bytes: session.sourceBytes(at: file))?.range
        }
    }

    func resolve(file: PathID, offset: UInt32) -> [ResolutionCandidate] {
        let bytes = session.sourceBytes(at: file)
        guard let (_, index) = session.content(at: file),
              let located = locatedName(at: offset, in: index, bytes: bytes)
        else { return [] }
        let name = located.nameID
        let kind = located.call?.syntacticKind
        if let importIndex = located.importIndex {
            return importCandidates(importIndex, index.imports[Int(importIndex)], from: file)
        }
        if language == .swift {
            // No type checker: even a unique spelling is only a possible target.
            let isMethod = kind == .methodCall
            return declarations(
                named: name, from: file, dispatch: isMethod ? .dynamicDispatch : .direct, .nameOnly(nameID: name)
            ) { !isMethod || $0.1.kind == .swiftFunction }
        }
        let isGo = language == .go
        if isGo, let selected = goSelectorCandidates(located, from: file, index: index, bytes: bytes) {
            return selected
        }
        if kind == .methodCall, let call = located.call {
            if language == .python || language == .typescript {
                return receiverModuleImport(call, from: file, index: index, bytes: bytes).map { [$0] }
                    ?? methodCandidates(name, from: file)
            }
            return receiverMethodCandidates(call, name, from: file, index: index, bytes: bytes)
                ?? declarations(named: name, from: file, dispatch: .dynamicDispatch, .methodNameOnly(nameID: name)) {
                    $0.1.kind == .rustMethod || $0.1.kind == .rustFn
                }
        }
        if kind == .macroInvocation {
            return declarations(named: name, from: file, dispatch: .macroGenerated, .nameOnly(nameID: name)) {
                $0.1.space == .macro
            }
        }

        // A click on a binding's own declaration name resolves that binding
        // (a `let` is not yet in scope at its own name, so the lexical walk
        // below would miss it).
        if located.call == nil, let own = index.bindings.firstIndex(where: { $0.declarationRange == located.range }) {
            return [binding(UInt32(own), in: file)]
        }
        let scopes = scopeChain(at: offset, in: index)
        if let lexical = lexicalBinding(named: name, at: offset, scopes: scopes, in: index) {
            let isCallback = kind == .directCall && [.letBinding, .patternBinding].contains(lexical.binding.kind)
            return [binding(lexical.index, in: file, isCallback ? .callback : .direct)]
        }
        if language == .python,
           let members = memberAttributeCandidates(name, at: located.range, from: file, bytes: bytes)
        {
            return members
        }

        func ownDeclaration() -> [ResolutionCandidate]? {
            guard located.call == nil,
                  let own = index.symbols.firstIndex(where: { $0.nameRange == located.range })
            else { return nil }
            return [candidate(file, UInt32(own), .strong, .direct, .sameFile(pathID: file))]
        }
        if isGo {
            // A declaration's own name is that declaration (a method is not
            // in the package's name space).
            if let own = ownDeclaration() { return own }
            // Every file of the package sees its package-level names.
            let found = goPackageLevel(named: name, in: session.moduleMap.goPackageFiles(containing: file))
            if !found.isEmpty {
                return sorted(found.map {
                    candidate($0.0, $0.1, found.count == 1 ? .strong : .probable, .direct, .sameFile(pathID: $0.0))
                }, from: file)
            }
            let dotImported = indices(in: index.imports) { $0.flags.contains(.wildcard) }.flatMap { importIndex in
                goImported(name, by: index.imports[Int(importIndex)]).map {
                    candidate($0.0, $0.1, .probable, .direct, .uniqueImport(importBindingIndex: importIndex))
                }
            }
            if !dotImported.isEmpty { return sorted(dotImported, from: file) }
        } else if !located.identifierFallback {
            let sameFile = indices(in: index.symbols) {
                $0.parentFacetIndex == nil && $0.space != .macro && $0.nameID == name
            }
            if !sameFile.isEmpty {
                return sorted(sameFile.map {
                    candidate(file, $0, .strong, .direct, .sameFile(pathID: file))
                }, from: file)
            }
        }

        let visibleScopes = Set(scopes.map(\.id))
        let bound = indices(in: index.imports) { $0.localName == name && visibleScopes.contains($0.scopeID) }
        let imported = bound.flatMap { importCandidates($0, index.imports[Int($0)], from: file) }
        let resolved = imported.filter { $0.certainty != .unresolved }
        if !resolved.isEmpty { return sorted(resolved, from: file) }
        if !imported.isEmpty { return imported }

        // No global name fallback in TypeScript, so a click on a member's
        // own declaration name (a method) resolves that declaration here.
        if language == .typescript { return ownDeclaration() ?? [] }

        let admitted = fallbackDefinitions(
            session.definitionOccurrences(named: name),
            qualifier: pathQualifier(before: located.range, in: bytes)
        ).filter {
            // A bare Go name is never a method or a field.
            !isGo || ($0.1.kind != .goMethod && $0.1.kind != .goField)
        }
        let groups = located.identifierFallback
            ? [SymbolSpace.type, .value].map { space in admitted.filter { $0.1.space == space } } : [admitted]
        let hasVisibleGlob = index.imports.contains {
            $0.flags.contains(.wildcard) && visibleScopes.contains($0.scopeID)
        }
        let isOnlyOne = groups.reduce(0) { $0 + $1.count } == 1 && !hasVisibleGlob && bound.isEmpty
        return groups.flatMap { group in
            sorted(group.map {
                candidate($0.2, $0.0.localIndex, isOnlyOne ? .probable : .possible, .direct, .nameOnly(nameID: name))
            }, from: file)
        }
    }

    /// The name-only fallback for a bare or path-qualified name. Macros
    /// answer only macro invocations, and a Python module variable is reached
    /// through its own file or an import, never by name from elsewhere. An
    /// enum variant answers only `Enum::Variant` / `Self::Variant` naming its
    /// own enum, and then the variants alone answer (std's `Some` is not a
    /// project variant named `Some`; `Shape::Circle` is not `struct Circle`).
    /// A TypeScript enum member never answers by name (ponytail: `Color.Red`
    /// goes to the member through Exact only).
    private func fallbackDefinitions(
        _ occurrences: [EngineSession.Definition],
        qualifier: String?
    ) -> [EngineSession.Definition] {
        let general = occurrences.filter {
            $0.1.space != .macro && ![.pythonVariable, .rustEnumVariant, .typescriptEnumMember].contains($0.1.kind)
        }
        guard let qualifier else { return general }
        let variants = occurrences.filter { _, facet, pathID in
            facet.kind == .rustEnumVariant && (qualifier == "Self"
                || session.content(at: pathID)?.1.facet(facet.parentFacetIndex)
                    .map { session.names.resolve($0.nameID) } == qualifier)
        }
        return variants.isEmpty ? general : variants
    }

    // MARK: Names in the text

    private func isIdentifierByte(_ byte: UInt8) -> Bool {
        byte < 0x80 && byte.isIdentifierByte
    }

    /// The identifier that ends right before `end`, empty when none does.
    private func identifier(endingAt end: Int, in bytes: [UInt8]) -> Range<Int> {
        (bytes[..<end].lastIndex { !isIdentifierByte($0) }.map { $0 + 1 } ?? 0)..<end
    }

    /// The name `range` spells when it holds one identifier and nothing else.
    private func identifier(at range: ByteRange?, in bytes: [UInt8]?) -> NameID? {
        guard let range, let bytes, range.length > 0, Int(range.upperBound) <= bytes.count,
              bytes[range.indices].allSatisfy(isIdentifierByte)
        else { return nil }
        return session.names.intern(String(decoding: bytes[range.indices], as: UTF8.self))
    }

    /// Where the text before `separator` ends, when the separator comes right
    /// before byte `start`; `blanks` may stand on either side of it.
    private func operandEnd(
        before start: Int, _ separator: String, blanks: [UInt8] = [0x20, 0x09], in bytes: [UInt8]
    ) -> Int? {
        func skippingBlanks(_ end: Int) -> Int { bytes[..<end].lastIndex { !blanks.contains($0) }.map { $0 + 1 } ?? 0 }
        let end = skippingBlanks(start)
        guard bytes[..<end].suffix(separator.utf8.count).elementsEqual(separator.utf8) else { return nil }
        return skippingBlanks(end - separator.utf8.count)
    }

    /// `x` in `x.name`, right before `range`; nil when no identifier-ended
    /// operand precedes it.
    private func selectorOperand(before range: ByteRange, in bytes: [UInt8]) -> ByteRange? {
        guard range.lowerBound <= bytes.count,
              let end = operandEnd(before: Int(range.lowerBound), ".", in: bytes)
        else { return nil }
        let operand = identifier(endingAt: end, in: bytes)
        return operand.isEmpty ? nil : ByteRange(lowerBound: UInt32(operand.lowerBound), upperBound: UInt32(end))
    }

    /// `Shape` in `Shape::Circle` / `crate::Shape::Circle`: the identifier
    /// right before the `::` that precedes `range`.
    private func pathQualifier(before range: ByteRange, in bytes: [UInt8]?) -> String? {
        guard let bytes, let end = operandEnd(before: Int(range.lowerBound), "::", blanks: [0x20], in: bytes)
        else { return nil }
        let name = identifier(endingAt: end, in: bytes)
        return name.isEmpty ? nil : String(decoding: bytes[name], as: UTF8.self)
    }

    private func locatedName(at offset: UInt32, in index: ContentIndex, bytes: [UInt8]?) -> LocatedName? {
        // A click resolves the token under it (2026-10-03, superseding the
        // M7-S0A receiver rule): only the method name names the call. A
        // receiver (`ps` in `ps.get()`, `repo` in `self.repo.open()`) falls
        // through to the binding / member / identifier lookup below, so it
        // resolves as itself; `receiverRange` still drives method dispatch.
        let matches = index.calls.filter { $0.nameRange.contains(offset) }
            .map { LocatedName(range: $0.nameRange, nameID: $0.nameID, call: $0) }
            + index.bindings.filter { $0.declarationRange.contains(offset) }
            .map { LocatedName(range: $0.declarationRange, nameID: $0.localNameID) }
            + index.symbols.filter { $0.nameRange.contains(offset) }
            .map { LocatedName(range: $0.nameRange, nameID: $0.nameID) }
        if let match = matches.min(by: { $0.range.length < $1.range.length }) { return match }
        let qualified = index.calls.compactMap { call -> LocatedName? in
            guard let range = call.qualifierRange, range.contains(offset) else { return nil }
            return LocatedName(range: range, nameID: call.nameID, call: call)
        }.min { $0.range.length < $1.range.length }

        // M0 identifier fallback is ASCII-only.
        guard let bytes, Int(offset) < bytes.count, isIdentifierByte(bytes[Int(offset)]) else { return qualified }
        let lower = identifier(endingAt: Int(offset), in: bytes).lowerBound
        let upper = bytes[Int(offset)...].firstIndex { !isIdentifierByte($0) } ?? bytes.count
        let nameID = session.names.intern(String(decoding: bytes[lower..<upper], as: UTF8.self))
        let range = ByteRange(lowerBound: UInt32(lower), upperBound: UInt32(upper))
        if let importIndex = index.imports.firstIndex(where: {
            $0.range.contains(offset) && ($0.localName == nameID || $0.importedName == nameID)
        }) {
            return LocatedName(range: range, nameID: nameID, importIndex: UInt32(importIndex))
        }
        let hasLocalBinding = index.bindings.contains { $0.localNameID == nameID }
        // Python attribute access (`h.repo`): the name may be declared only
        // in another file's class body — let it reach the member lookup.
        guard hasLocalBinding
                || session.definitionOccurrences(named: nameID).contains(where: { [.type, .value].contains($0.1.space) })
                || language == .python && operandEnd(before: lower, ".", in: bytes) != nil
        else { return qualified }
        return LocatedName(range: range, nameID: nameID, identifierFallback: !hasLocalBinding)
    }

    // MARK: Imports

    /// What the imports binding `nameID` in `file` bring in, for a name the
    /// lexical walk stops at (a TypeScript import is also a binding).
    func importTargets(named nameID: NameID, in file: PathID) -> [ResolutionCandidate] {
        guard let (_, index) = session.content(at: file) else { return [] }
        return indices(in: index.imports) { $0.localName == nameID }
            .flatMap { importCandidates($0, index.imports[Int($0)], from: file) }
    }

    private func unresolvedImport(
        _ index: UInt32, in file: PathID, _ dispatch: DispatchKind = .direct
    ) -> ResolutionCandidate {
        candidate(file, index, as: .importBinding, .unresolved, dispatch, .uniqueImport(importBindingIndex: index))
    }

    private func importCandidates(
        _ index: UInt32, _ binding: ImportBinding, from source: PathID
    ) -> [ResolutionCandidate] {
        // A Go import names a package, not a declaration; `pkg.F` resolves
        // through `goSelectorCandidates`.
        if language == .go { return [unresolvedImport(index, in: source)] }
        if let target = importTarget(index, binding, from: source, .uniqueImport(importBindingIndex: index)) {
            return [target]
        }
        if language == .typescript { return [unresolvedImport(index, in: source)] }
        return binding.importedName.map {
            declarations(named: $0, from: source, dispatch: .direct, .nameOnly(nameID: $0))
        } ?? []
    }

    /// The declaration an import brings in, through at most four re-exports;
    /// `visited` holds the imports followed to get here.
    private func importTarget(
        _ index: UInt32,
        _ binding: ImportBinding,
        from source: PathID,
        _ evidence: ResolutionEvidence,
        requestedName: NameID? = nil,
        visited: Set<SymbolOccurrenceID> = []
    ) -> ResolutionCandidate? {
        let isTypeScript = language == .typescript
        let unresolved = candidate(source, index, as: .importBinding, .unresolved, .direct, evidence)
        if isTypeScript, binding.flags.contains(.typeOnly) || binding.kind == .default
            || (binding.kind == .namespace && !binding.flags.contains(.reexport))
        {
            return unresolved
        }
        guard !visited.contains(unresolved.target) else { return nil }
        guard let targetFile = session.moduleMap.targetFile(
            for: binding, from: source, names: session.names, strings: session.strings
        ) else {
            // External crates are deliberately not resolved by the M0 engine.
            return unresolved
        }
        guard let importedName = requestedName ?? binding.importedName,
              let (_, target) = session.content(at: targetFile)
        else { return nil }
        let matches = indices(in: target.symbols) {
            $0.parentFacetIndex == nil && $0.nameID == importedName && $0.kind != .rustImpl
        }
        let exports = target.exports.filter { $0.exportedName == importedName }
        if isTypeScript, !matches.isEmpty, exports.isEmpty { return nil }
        if matches.count == 1 {
            return candidate(
                targetFile, matches[0], isTypeScript ? .probable : .strong, .direct, evidence,
                isTypeScript ? .partial : .complete
            )
        }
        guard matches.isEmpty, visited.count < 4 else { return nil }

        let reexports: [(UInt32, NameID?)] = exports.compactMap(\.sourceBindingIndex)
            .filter { target.imports.indices.contains(Int($0)) }.map { ($0, nil) }
            + indices(in: target.imports) { $0.flags.contains([.reexport, .wildcard]) }.map { ($0, importedName) }
        let resolved = reexports.compactMap { index, requestedName in
            importTarget(
                index, target.imports[Int(index)], from: targetFile, evidence,
                requestedName: requestedName, visited: visited.union([unresolved.target])
            )
        }
        return resolved.count == 1 ? resolved[0] : nil
    }

    // MARK: Members

    /// Python attribute access `<receiver>.<name>`: the receiver's type
    /// (through the type hop) is a project class whose body declares
    /// `name` (`repo: Repository`). Certainty follows the receiver's hop;
    /// nil when the name is not an attribute access or nothing matches.
    private func memberAttributeCandidates(
        _ nameID: NameID, at range: ByteRange, from file: PathID, bytes: [UInt8]?
    ) -> [ResolutionCandidate]? {
        // ponytail: a fixed depth also bounds legitimate `a.b.c…` chains;
        // eight attribute hops is deeper than any real annotation chain.
        guard memberHops < 8, let bytes, let receiver = selectorOperand(before: range, in: bytes),
              case let .targets(classes, certainty) = session.typeHop(
                  file: file, offset: receiver.upperBound - 1, memberHops: memberHops + 1
              )
        else { return nil }
        let result = classes.flatMap { found -> [ResolutionCandidate] in
            let file = found.target.pathID
            guard let (_, index) = session.content(at: file),
                  let facet = index.facet(for: found.target), facet.kind == .pythonClass,
                  let body = index.scopes.filter({
                      $0.kind == .class
                          && facet.range.lowerBound <= $0.range.lowerBound
                          && $0.range.upperBound <= facet.range.upperBound
                  }).max(by: { $0.range.length < $1.range.length })
            else { return [] }
            return indices(in: index.bindings) { $0.scopeID == body.id && $0.localNameID == nameID }.map {
                candidate(file, $0, as: .binding, certainty, .direct, .memberBinding(bindingIndex: $0))
            }
        }
        return result.isEmpty ? nil : result
    }

    private func receiverMethodCandidates(
        _ call: UnresolvedCall, _ methodNameID: NameID, from source: PathID, index: ContentIndex, bytes: [UInt8]?
    ) -> [ResolutionCandidate]? {
        guard let receiver = call.receiverRange, let name = identifier(at: receiver, in: bytes),
              let hint = lexicalBinding(
                  named: name, at: receiver.lowerBound,
                  scopes: scopeChain(at: receiver.lowerBound, in: index), in: index
              )?.binding.targetHint,
              hint.hintKind == .unqualified || hint.hintKind == .member
        else { return nil }
        let methods = (session.byTypeName[hint.nameID] ?? []).flatMap { key, impl -> [ResolutionCandidate] in
            guard let target = session.contentIndexes[key],
                  let relation = target.implRelations.first(where: { $0.implFacetIndex == impl })
            else { return [] }
            return indices(in: target.symbols) {
                $0.kind == .rustMethod && $0.parentFacetIndex == impl && $0.nameID == methodNameID
            }.flatMap { method in
                session.occurrences(of: key).map {
                    candidate(
                        $0.pathID, method, hint.hintKind == .unqualified ? .strong : .probable,
                        relation.traitNameID == nil ? .direct : .traitDispatch, .receiverType(nameID: hint.nameID)
                    )
                }
            }
        }
        return sorted(methods, from: source)
    }

    private func receiverModuleImport(
        _ call: UnresolvedCall, from source: PathID, index: ContentIndex, bytes: [UInt8]?
    ) -> ResolutionCandidate? {
        guard let receiver = call.receiverRange, let name = identifier(at: receiver, in: bytes) else { return nil }
        let visibleScopes = Set(scopeChain(at: receiver.lowerBound, in: index).map(\.id))
        let kind: ImportKind = language == .typescript ? .namespace : .module
        return index.imports.firstIndex {
            $0.localName == name && $0.kind == kind && visibleScopes.contains($0.scopeID)
        }.map { unresolvedImport(UInt32($0), in: source, .dynamicDispatch) }
    }

    private func methodCandidates(_ methodNameID: NameID, from source: PathID) -> [ResolutionCandidate] {
        let (method, owner): (DeclarationKind, DeclarationKind) = language == .typescript
            ? (.typescriptFunction, .typescriptClass) : (.pythonFunction, .pythonClass)
        return declarations(
            named: methodNameID, from: source, dispatch: .dynamicDispatch, .methodNameOnly(nameID: methodNameID)
        ) { _, facet, pathID in
            facet.kind == method && session.content(at: pathID)?.1.facet(facet.parentFacetIndex)?.kind == owner
        }
    }

    // MARK: Go

    /// Go selectors: `pkg.F` through the imported package, `x.M` through
    /// the receiver's type when its binding spells one, else by member
    /// name. Nil leaves a name that is not a selector to the lexical and
    /// package lookup in `resolve`.
    private func goSelectorCandidates(
        _ located: LocatedName, from file: PathID, index: ContentIndex, bytes: [UInt8]?
    ) -> [ResolutionCandidate]? {
        guard let bytes else { return nil }
        let kind = located.call?.syntacticKind
        let operand: ByteRange?
        switch kind {
        case .qualifiedCall: operand = located.call?.qualifierRange
        case .methodCall: operand = located.call?.receiverRange
        case nil: operand = selectorOperand(before: located.range, in: bytes)
        default: return nil
        }
        guard let operand else { return kind == .methodCall ? goMembers(named: located.nameID, from: file) : nil }
        if let operandName = identifier(at: operand, in: bytes) {
            let lexical = lexicalBinding(
                named: operandName, at: operand.lowerBound,
                scopes: scopeChain(at: operand.lowerBound, in: index), in: index
            )?.binding
            if lexical == nil || lexical?.kind == .importBinding,
               let importIndex = index.imports.firstIndex(where: { $0.localName == operandName }).map(UInt32.init)
            {
                // An import outside the unit's modules, or a name its package
                // does not declare, stays unresolved. Build-tag variants
                // declare the name once per file.
                let dispatch: DispatchKind = kind == .methodCall ? .dynamicDispatch : .direct
                let found = goImported(located.nameID, by: index.imports[Int(importIndex)])
                return found.isEmpty ? [unresolvedImport(importIndex, in: file, dispatch)] : sorted(found.map {
                    candidate(
                        $0.0, $0.1, found.count == 1 ? .strong : .probable, dispatch,
                        .uniqueImport(importBindingIndex: importIndex)
                    )
                }, from: file)
            }
            if let hint = lexical?.targetHint,
               let typed = goMembers(named: located.nameID, ofType: hint, from: file)
            {
                return typed
            }
        }
        return goMembers(named: located.nameID, from: file)
    }

    /// `nameID` in the package an import names.
    private func goImported(_ nameID: NameID, by binding: ImportBinding) -> [(PathID, UInt32)] {
        session.moduleMap.goPackageFiles(importPath: session.strings.resolve(binding.moduleSpecifier))
            .map { goPackageLevel(named: nameID, in: $0) } ?? []
    }

    /// Package-level declarations named `nameID` in `files`. Methods have
    /// no parent facet but are not package-level names.
    private func goPackageLevel(named nameID: NameID, in files: [PathID]) -> [(PathID, UInt32)] {
        files.flatMap { file in
            indices(in: session.content(at: file)?.1.symbols ?? []) {
                $0.parentFacetIndex == nil && $0.kind != .goMethod && $0.nameID == nameID
            }.map { (file, $0) }
        }
    }

    /// Methods and fields named `nameID`: those of the receiver's type
    /// (`ofType`; nil when the type has none), else all of them at
    /// `.possible`.
    private func goMembers(
        named nameID: NameID, ofType hint: UnresolvedSymbolRef? = nil, from file: PathID
    ) -> [ResolutionCandidate]? {
        var interfaceMembers = Set<SymbolOccurrenceID>()
        let members = session.definitionOccurrences(named: nameID).filter { occurrence, facet, pathID in
            guard facet.kind == .goMethod || facet.kind == .goField,
                  let (_, target) = session.content(at: pathID)
            else { return false }
            if let parent = target.facet(facet.parentFacetIndex) {
                if parent.kind == .goInterface { interfaceMembers.insert(occurrence) }
                return hint == nil || parent.nameID == hint?.nameID
            }
            return hint == nil || target.implRelations.contains {
                $0.implFacetIndex == occurrence.localIndex && $0.typeNameID == hint?.nameID
            }
        }
        guard !members.isEmpty else { return hint == nil ? [] : nil }
        let certainty: Certainty = hint.map {
            $0.hintKind == .unqualified && members.count == 1 ? .strong : .probable
        } ?? .possible
        return sorted(members.map { occurrence, _, pathID in
            candidate(
                pathID, occurrence.localIndex, certainty,
                hint == nil || interfaceMembers.contains(occurrence) ? .dynamicDispatch : .direct,
                hint.map { .receiverType(nameID: $0.nameID) } ?? .methodNameOnly(nameID: nameID)
            )
        }, from: file)
    }

    // MARK: Scopes

    private func scopeChain(at offset: UInt32, in index: ContentIndex) -> [ScopeRecord] {
        guard let innermost = index.scopes.filter({ $0.range.contains(offset) })
            .min(by: { $0.range.length < $1.range.length })
        else { return [] }
        let scopesByID = Dictionary(uniqueKeysWithValues: index.scopes.map { ($0.id, $0) })
        return Array(sequence(first: innermost) { $0.parent.flatMap { scopesByID[$0] } })
    }

    /// The last binding of `nameID` before `offset` in the innermost scope
    /// that has one; a parameter holds in all of its scope.
    private func lexicalBinding(
        named nameID: NameID, at offset: UInt32, scopes: [ScopeRecord], in index: ContentIndex
    ) -> (index: UInt32, binding: BindingRecord)? {
        for scope in scopes {
            let visible = index.bindings.enumerated().filter { _, binding in
                binding.scopeID == scope.id && binding.localNameID == nameID
                    && (binding.kind == .param || binding.declarationRange.lowerBound < offset)
            }
            if let last = visible.max(by: {
                $0.element.declarationRange.lowerBound < $1.element.declarationRange.lowerBound
            }) {
                return (UInt32(last.offset), last.element)
            }
        }
        return nil
    }

    // MARK: Candidates

    /// The project's declarations of `nameID` that `admits` lets through, by
    /// name alone.
    private func declarations(
        named nameID: NameID,
        from source: PathID,
        dispatch: DispatchKind,
        _ evidence: ResolutionEvidence,
        where admits: (EngineSession.Definition) -> Bool = { _ in true }
    ) -> [ResolutionCandidate] {
        sorted(session.definitionOccurrences(named: nameID).filter(admits).map {
            candidate($0.2, $0.0.localIndex, .possible, dispatch, evidence)
        }, from: source)
    }

    private func binding(_ index: UInt32, in file: PathID, _ dispatch: DispatchKind = .direct) -> ResolutionCandidate {
        candidate(file, index, as: .binding, .strong, dispatch, .lexicalBinding(bindingIndex: index))
    }

    private func candidate(
        _ pathID: PathID,
        _ localIndex: UInt32,
        as localKind: LocalOccurrenceKind = .declarationFacet,
        _ certainty: Certainty,
        _ dispatch: DispatchKind,
        _ evidence: ResolutionEvidence,
        _ completeness: Completeness = .complete
    ) -> ResolutionCandidate {
        // Design red line: this heuristic engine may emit Strong, never Exact.
        ResolutionCandidate(
            target: session.occurrence(localKind, localIndex, in: pathID),
            certainty: min(certainty, .strong),
            dispatch: dispatch,
            provenance: .fuzzyResolver,
            completeness: completeness,
            evidence: [evidence]
        )
    }

    private func sorted(_ candidates: [ResolutionCandidate], from source: PathID) -> [ResolutionCandidate] {
        let sourceDirectory = session.directory(of: source)
        func isNearby(_ candidate: ResolutionCandidate) -> Bool {
            session.directory(of: candidate.target.pathID) == sourceDirectory
        }
        return candidates.sorted {
            if $0.certainty != $1.certainty { return $0.certainty > $1.certainty }
            let isFirstNearby = isNearby($0)
            if isFirstNearby != isNearby($1) { return isFirstNearby }
            return session.precedes($0.target, $1.target)
        }
    }
}
