import CodeInsightCore

struct Resolver {
    let session: EngineSession
    /// Attribute hops already on the stack; see `EngineSession.resolve`.
    var memberHops = 0

    func tokenRange(file: PathID, offset: UInt32) -> ByteRange? {
        guard let (_, index) = session.content(at: file) else { return nil }
        return locatedName(
            at: offset,
            in: index,
            bytes: session.sourceBytes(at: file)
        )?.range
    }

    func resolve(
        file: PathID,
        offset: UInt32,
        context: QueryContext
    ) -> [ResolutionCandidate] {
        guard let (_, index) = session.content(at: file),
              let located = locatedName(
                at: offset,
                in: index,
                bytes: session.sourceBytes(at: file)
              )
        else { return [] }

        let kind = located.call?.syntacticKind
        if let importIndex = located.importIndex {
            guard index.imports.indices.contains(Int(importIndex)) else { return [] }
            return importCandidates(
                index: importIndex,
                binding: index.imports[Int(importIndex)],
                from: file,
                kind: kind,
                context: context
            )
        }
        if session.analysisProfile.language == .swift {
            // No type checker: even a unique spelling is only a possible target.
            return globalCandidates(
                nameID: located.nameID, from: file, certainty: .possible,
                dispatch: kind == .methodCall ? .dynamicDispatch : .direct,
                evidence: [.nameOnly(nameID: located.nameID)], context: context,
                kinds: kind == .methodCall ? [.swiftFunction] : nil
            )
        }
        let isGo = session.analysisProfile.language == .go
        if isGo, let selected = goSelectorCandidates(
            located: (located.range, located.nameID, located.call), file: file, index: index, context: context
        ) {
            return selected
        }
        if case .methodCall? = kind {
            if session.analysisProfile.language == .python
                || session.analysisProfile.language == .typescript
            {
                if let receiver = located.call.flatMap({
                    receiverModuleImportCandidates(
                        call: $0,
                        from: file,
                        index: index,
                        context: context
                    )
                }) {
                    return receiver
                }
                return methodCandidates(
                    methodNameID: located.nameID,
                    from: file,
                    context: context
                )
            }
            if let call = located.call,
               let candidates = receiverMethodCandidates(
                   call: call,
                   methodNameID: located.nameID,
                   from: file,
                   index: index,
                   context: context
               )
            {
                return candidates
            }
            return globalCandidates(
                nameID: located.nameID,
                from: file,
                certainty: .possible,
                dispatch: .dynamicDispatch,
                evidence: [.methodNameOnly(nameID: located.nameID)],
                context: context,
                kinds: [.rustMethod, .rustFn]
            )
        }
        if case .macroInvocation? = kind {
            return globalCandidates(
                nameID: located.nameID,
                from: file,
                certainty: .possible,
                dispatch: .macroGenerated,
                evidence: [.nameOnly(nameID: located.nameID)],
                context: context,
                space: .macro
            )
        }

        // A click on a binding's own declaration name resolves that binding
        // (a `let` is not yet in scope at its own name, so the lexical walk
        // below would miss it).
        if located.call == nil,
           let bindingIndex = index.bindings.firstIndex(where: {
               $0.declarationRange == located.range
           }),
           let localIndex = UInt32(exactly: bindingIndex)
        {
            return [candidate(
                pathID: file,
                localKind: .binding,
                localIndex: localIndex,
                certainty: .strong,
                dispatch: .direct,
                evidence: [.lexicalBinding(bindingIndex: localIndex)],
                context: context
            )]
        }

        let scopes = scopeChain(at: offset, in: index)
        if let lexical = lexicalBinding(
            named: located.nameID,
            at: offset,
            scopes: scopes,
            in: index
        ) {
            let dispatch: DispatchKind
            if isDirectCall(kind)
                && (lexical.binding.kind == .letBinding
                    || lexical.binding.kind == .patternBinding)
            {
                dispatch = .callback
            } else {
                dispatch = .direct
            }
            return [candidate(
                pathID: file,
                localKind: .binding,
                localIndex: lexical.index,
                certainty: capped(.strong, for: kind),
                dispatch: dispatch,
                evidence: [.lexicalBinding(bindingIndex: lexical.index)],
                context: context
            )]
        }

        if session.analysisProfile.language == .python,
           let members = memberAttributeCandidates(
               range: located.range,
               nameID: located.nameID,
               from: file,
               context: context
           )
        {
            return members
        }

        if isGo {
            // A declaration's own name is that declaration (a method is not
            // in the package's name space).
            if located.call == nil,
               let facetIndex = index.symbols.firstIndex(where: { $0.nameRange == located.range }),
               let localIndex = UInt32(exactly: facetIndex)
            {
                return [candidate(
                    pathID: file, localIndex: localIndex, certainty: .strong, dispatch: .direct,
                    evidence: [.sameFile(pathID: file)], context: context
                )]
            }
            // Every file of the package sees its package-level names.
            let found = goPackageLevel(named: located.nameID, in: session.moduleMap.goPackageFiles(containing: file))
            if !found.isEmpty {
                let certainty = found.count == 1 ? capped(.strong, for: kind) : .probable
                return sorted(found.map {
                    candidate(
                        pathID: $0.0, localIndex: $0.1, certainty: certainty, dispatch: dispatch(for: kind),
                        evidence: [.sameFile(pathID: $0.0)], context: context
                    )
                }, from: file)
            }
            let dotImported = index.imports.enumerated().flatMap { offset, binding -> [ResolutionCandidate] in
                guard binding.flags.contains(.wildcard), let importIndex = UInt32(exactly: offset),
                      let files = session.moduleMap.goPackageFiles(importPath: session.strings.resolve(binding.moduleSpecifier))
                else { return [] }
                return goPackageLevel(named: located.nameID, in: files).map {
                    candidate(
                        pathID: $0.0, localIndex: $0.1, certainty: .probable, dispatch: dispatch(for: kind),
                        evidence: [.uniqueImport(importBindingIndex: importIndex)], context: context
                    )
                }
            }
            if !dotImported.isEmpty { return sorted(dotImported, from: file) }
        }

        let sameFile = isGo ? [] : index.symbols.enumerated().compactMap {
            facetIndex, facet -> ResolutionCandidate? in
            guard facet.parentFacetIndex == nil,
                  facet.space != .macro,
                  facet.nameID == located.nameID,
                  let facetIndex = UInt32(exactly: facetIndex)
            else { return nil }
            return candidate(
                pathID: file,
                localIndex: facetIndex,
                certainty: capped(.strong, for: kind),
                dispatch: dispatch(for: kind),
                evidence: [.sameFile(pathID: file)],
                context: context
            )
        }
        if !sameFile.isEmpty && !located.identifierFallback {
            return sorted(sameFile, from: file)
        }

        let visibleScopes = Set(scopes.map(\.id))
        var imported: [ResolutionCandidate] = []
        var unresolved: [ResolutionCandidate] = []
        for (importIndex, binding) in index.imports.enumerated()
            where binding.localName == located.nameID
                && visibleScopes.contains(binding.scopeID)
        {
            guard let importIndex = UInt32(exactly: importIndex) else { continue }
            let resolved = importCandidates(
                index: importIndex,
                binding: binding,
                from: file,
                kind: kind,
                context: context
            )
            for candidate in resolved {
                if candidate.certainty == .unresolved {
                    unresolved.append(candidate)
                } else {
                    imported.append(candidate)
                }
            }
        }
        if !imported.isEmpty { return sorted(imported, from: file) }
        if !unresolved.isEmpty { return unresolved }

        if session.analysisProfile.language == .typescript {
            // No global name fallback in TypeScript, so a click on a member's
            // own declaration name (a method) resolves that declaration here.
            guard located.call == nil,
                  let facetIndex = index.symbols.firstIndex(where: {
                      $0.nameRange == located.range
                  }),
                  let localIndex = UInt32(exactly: facetIndex)
            else { return [] }
            return [candidate(
                pathID: file,
                localIndex: localIndex,
                certainty: .strong,
                dispatch: .direct,
                evidence: [.sameFile(pathID: file)],
                context: context
            )]
        }

        let admitted = fallbackDefinitions(
            session.definitionOccurrences(named: located.nameID),
            qualifier: pathQualifier(before: located.range, in: session.sourceBytes(at: file))
        ).filter {
            // A bare Go name is never a method or a field.
            !isGo || ($0.1.kind != .goMethod && $0.1.kind != .goField)
        }
        let definitions = admitted.filter {
            guard located.identifierFallback else { return true }
            switch $0.1.space {
            case .type, .value: return true
            default: return false
            }
        }
        let hasVisibleGlob = index.imports.contains {
            $0.flags.contains(.wildcard) && visibleScopes.contains($0.scopeID)
        }
        let hasVisibleNamedImport = index.imports.contains {
            $0.localName == located.nameID && visibleScopes.contains($0.scopeID)
        }
        let certainty: Certainty = definitions.count == 1
            && !hasVisibleGlob && !hasVisibleNamedImport
            ? .probable : .possible
        let spaces: [SymbolSpace?] = located.identifierFallback ? [.type, .value] : [nil]
        return spaces.flatMap { space in
            globalCandidates(
                nameID: located.nameID,
                from: file,
                certainty: certainty,
                dispatch: dispatch(for: kind),
                evidence: [.nameOnly(nameID: located.nameID)],
                context: context,
                space: space,
                occurrences: admitted
            )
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
        _ occurrences: [(SymbolOccurrenceID, DeclarationFacet, PathID)],
        qualifier: String?
    ) -> [(SymbolOccurrenceID, DeclarationFacet, PathID)] {
        let general = occurrences.filter {
            $0.1.space != .macro && $0.1.kind != .pythonVariable && $0.1.kind != .rustEnumVariant
                && $0.1.kind != .typescriptEnumMember
        }
        guard let qualifier else { return general }
        let variants = occurrences.filter { occurrence, facet, pathID in
            guard facet.kind == .rustEnumVariant else { return false }
            if qualifier == "Self" { return true }
            guard let parent = facet.parentFacetIndex,
                  let (_, index) = session.content(at: pathID),
                  index.symbols.indices.contains(Int(parent))
            else { return false }
            return session.names.resolve(index.symbols[Int(parent)].nameID) == qualifier
        }
        return variants.isEmpty ? general : variants
    }

    /// `Shape` in `Shape::Circle` / `crate::Shape::Circle`: the identifier
    /// right before the `::` that precedes `range`.
    private func pathQualifier(before range: ByteRange, in bytes: [UInt8]?) -> String? {
        guard let bytes else { return nil }
        var end = Int(range.lowerBound)
        while end > 0, bytes[end - 1] == UInt8(ascii: " ") { end -= 1 }
        guard end >= 2, bytes[end - 1] == UInt8(ascii: ":"), bytes[end - 2] == UInt8(ascii: ":") else { return nil }
        end -= 2
        while end > 0, bytes[end - 1] == UInt8(ascii: " ") { end -= 1 }
        var start = end
        while start > 0, isIdentifierByte(bytes[start - 1]) { start -= 1 }
        guard start < end else { return nil }
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }

    private func locatedName(
        at offset: UInt32,
        in index: ContentIndex,
        bytes: [UInt8]?
    ) -> (
        range: ByteRange,
        nameID: NameID,
        call: UnresolvedCall?,
        importIndex: UInt32?,
        identifierFallback: Bool
    )? {
        var matches: [(range: ByteRange, nameID: NameID, call: UnresolvedCall?)] = []
        // A click resolves the token under it (2026-10-03, superseding the
        // M7-S0A receiver rule): only the method name names the call. A
        // receiver (`ps` in `ps.get()`, `repo` in `self.repo.open()`) falls
        // through to the binding / member / identifier lookup below, so it
        // resolves as itself; `receiverRange` still drives method dispatch.
        matches += index.calls.compactMap { call in
            call.nameRange.contains(offset) ? (call.nameRange, call.nameID, call) : nil
        }
        matches += index.bindings.compactMap { binding in
            binding.declarationRange.contains(offset)
                ? (binding.declarationRange, binding.localNameID, nil) : nil
        }
        matches += index.symbols.compactMap { facet in
            facet.nameRange.contains(offset) ? (facet.nameRange, facet.nameID, nil) : nil
        }
        if let match = matches.min(by: { $0.range.length < $1.range.length }) {
            return (match.range, match.nameID, match.call, nil, false)
        }
        let qualifierMatch = index.calls.compactMap {
            call -> (ByteRange, NameID, UnresolvedCall)? in
            guard let range = call.qualifierRange, range.contains(offset) else {
                return nil
            }
            return (range, call.nameID, call)
        }.min(by: { $0.0.length < $1.0.length })

        // M0 identifier fallback is ASCII-only.
        guard let bytes, Int(offset) < bytes.count,
              isIdentifierByte(bytes[Int(offset)])
        else {
            guard let qualifierMatch else { return nil }
            return (
                qualifierMatch.0,
                qualifierMatch.1,
                qualifierMatch.2,
                nil,
                false
            )
        }
        var lower = Int(offset)
        var upper = Int(offset) + 1
        while lower > 0 && isIdentifierByte(bytes[lower - 1]) { lower -= 1 }
        while upper < bytes.count && isIdentifierByte(bytes[upper]) { upper += 1 }
        let nameID = session.names.intern(
            String(decoding: bytes[lower..<upper], as: UTF8.self)
        )
        let range = ByteRange(
            lowerBound: UInt32(lower),
            upperBound: UInt32(upper)
        )
        if let item = index.imports.enumerated().first(where: {
            $0.element.range.contains(offset)
                && ($0.element.localName == nameID
                    || $0.element.importedName == nameID)
        }), let importIndex = UInt32(exactly: item.offset) {
            return (range, nameID, nil, importIndex, false)
        }
        let hasLocalBinding = index.bindings.contains {
            $0.localNameID == nameID
        }
        let hasGlobalDefinition = session.definitionOccurrences(named: nameID).contains {
            switch $0.1.space {
            case .type, .value: return true
            default: return false
            }
        }
        // Python attribute access (`h.repo`): the name may be declared only
        // in another file's class body — let it reach the member lookup.
        let isPythonAttribute = session.analysisProfile.language == .python
            && precededByDot(lower, in: bytes)
        guard hasLocalBinding || hasGlobalDefinition || isPythonAttribute else {
            guard let qualifierMatch else { return nil }
            return (
                qualifierMatch.0,
                qualifierMatch.1,
                qualifierMatch.2,
                nil,
                false
            )
        }
        return (range, nameID, nil, nil, !hasLocalBinding)
    }

    /// What the imports binding `nameID` in `file` bring in, for a name the
    /// lexical walk stops at (a TypeScript import is also a binding).
    func importTargets(
        named nameID: NameID,
        in file: PathID,
        context: QueryContext
    ) -> [ResolutionCandidate] {
        guard let (_, index) = session.content(at: file) else { return [] }
        return index.imports.enumerated().flatMap { offset, binding -> [ResolutionCandidate] in
            guard binding.localName == nameID, let importIndex = UInt32(exactly: offset) else { return [] }
            return importCandidates(index: importIndex, binding: binding, from: file, kind: nil, context: context)
        }
    }

    private func importCandidates(
        index importIndex: UInt32,
        binding: ImportBinding,
        from source: PathID,
        kind: CallKind?,
        context: QueryContext
    ) -> [ResolutionCandidate] {
        let isTs = session.analysisProfile.language == .typescript
        // A Go import names a package, not a declaration; `pkg.F` resolves
        // through `goSelectorCandidates`.
        if session.analysisProfile.language == .go || isTs && (binding.flags.contains(.typeOnly)
            || binding.kind == .default
            || (binding.kind == .namespace
                && !binding.flags.contains(.reexport)))
        {
            return [candidate(
                pathID: source,
                localKind: .importBinding,
                localIndex: importIndex,
                certainty: .unresolved,
                dispatch: dispatch(for: kind),
                evidence: [.uniqueImport(importBindingIndex: importIndex)],
                context: context
            )]
        }
        var visited: Set<SymbolOccurrenceID> = []
        if let resolved = importCandidate(
            index: importIndex,
            binding: binding,
            from: source,
            kind: kind,
            context: context,
            evidenceIndex: importIndex,
            reexportHops: 0,
            visited: &visited
        ) {
            return [resolved]
        }
        if isTs {
            return [candidate(
                pathID: source,
                localKind: .importBinding,
                localIndex: importIndex,
                certainty: .unresolved,
                dispatch: dispatch(for: kind),
                evidence: [.uniqueImport(importBindingIndex: importIndex)],
                context: context
            )]
        }
        guard let importedName = binding.importedName else {
            return []
        }
        return globalCandidates(
            nameID: importedName,
            from: source,
            certainty: .possible,
            dispatch: dispatch(for: kind),
            evidence: [.nameOnly(nameID: importedName)],
            context: context
        )
    }

    private func importCandidate(
        index importIndex: UInt32,
        binding: ImportBinding,
        from source: PathID,
        kind: CallKind?,
        context: QueryContext,
        evidenceIndex: UInt32,
        reexportHops: Int,
        requestedName: NameID? = nil,
        visited: inout Set<SymbolOccurrenceID>
    ) -> ResolutionCandidate? {
        let isTs = session.analysisProfile.language == .typescript
        if isTs && (binding.flags.contains(.typeOnly)
            || binding.kind == .default
            || (binding.kind == .namespace
                && !binding.flags.contains(.reexport)))
        {
            return candidate(
                pathID: source,
                localKind: .importBinding,
                localIndex: importIndex,
                certainty: .unresolved,
                dispatch: dispatch(for: kind),
                evidence: [.uniqueImport(importBindingIndex: evidenceIndex)],
                context: context
            )
        }
        let occurrence = SymbolOccurrenceID(
            snapshotID: context.snapshotID,
            pathID: source,
            localKind: .importBinding,
            localIndex: importIndex
        )
        guard visited.insert(occurrence).inserted else { return nil }
        guard let targetFile = session.moduleMap.targetFile(
            for: binding,
            from: source,
            names: session.names,
            strings: session.strings
        ) else {
            // External crates are deliberately not resolved by the M0 engine.
            return candidate(
                pathID: source,
                localKind: .importBinding,
                localIndex: importIndex,
                certainty: .unresolved,
                dispatch: dispatch(for: kind),
                evidence: [.uniqueImport(importBindingIndex: evidenceIndex)],
                context: context
            )
        }
        guard let importedName = requestedName ?? binding.importedName,
              let (_, targetIndex) = session.content(at: targetFile)
        else { return nil }
        let matches = targetIndex.symbols.enumerated().filter {
            $0.element.parentFacetIndex == nil
                && $0.element.nameID == importedName
                && $0.element.kind != .rustImpl
        }
        if session.analysisProfile.language == .typescript,
           !matches.isEmpty,
           !targetIndex.exports.contains(where: {
               $0.exportedName == importedName
           })
        {
            return nil
        }
        if matches.count == 1,
           let facetIndex = UInt32(exactly: matches[0].offset)
        {
            return candidate(
                pathID: targetFile,
                localIndex: facetIndex,
                certainty: session.analysisProfile.language == .typescript
                    ? min(.probable, capped(.strong, for: kind))
                    : capped(.strong, for: kind),
                dispatch: dispatch(for: kind),
                evidence: [.uniqueImport(importBindingIndex: evidenceIndex)],
                completeness: session.analysisProfile.language == .typescript
                    ? .partial : .complete,
                context: context
            )
        }

        guard matches.isEmpty,
              reexportHops < 4
        else { return nil }

        var reexports: [(UInt32, ImportBinding, NameID?)] = []
        for export in targetIndex.exports where export.exportedName == importedName {
            guard let index = export.sourceBindingIndex,
                  targetIndex.imports.indices.contains(Int(index))
            else { continue }
            reexports.append((index, targetIndex.imports[Int(index)], nil))
        }
        for (index, binding) in targetIndex.imports.enumerated()
            where binding.flags.contains(.reexport)
                && binding.flags.contains(.wildcard)
        {
            guard let index = UInt32(exactly: index) else { continue }
            reexports.append((index, binding, importedName))
        }

        let resolved = reexports.compactMap { index, binding, requestedName in
            var branchVisited = visited
            return importCandidate(
                index: index,
                binding: binding,
                from: targetFile,
                kind: kind,
                context: context,
                evidenceIndex: evidenceIndex,
                reexportHops: reexportHops + 1,
                requestedName: requestedName,
                visited: &branchVisited
            )
        }
        return resolved.count == 1 ? resolved[0] : nil
    }

    /// Python attribute access `<receiver>.<name>`: the receiver's type
    /// (through the type hop) is a project class whose body declares
    /// `name` (`repo: Repository`). Certainty follows the receiver's hop;
    /// nil when the name is not an attribute access or nothing matches.
    private func memberAttributeCandidates(
        range: ByteRange,
        nameID: NameID,
        from file: PathID,
        context: QueryContext
    ) -> [ResolutionCandidate]? {
        guard let bytes = session.sourceBytes(at: file) else { return nil }
        func isSpace(_ byte: UInt8) -> Bool {
            byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t")
        }
        var cursor = Int(range.lowerBound)
        while cursor > 0, isSpace(bytes[cursor - 1]) { cursor -= 1 }
        guard cursor > 0, bytes[cursor - 1] == UInt8(ascii: ".") else { return nil }
        cursor -= 1
        while cursor > 0, isSpace(bytes[cursor - 1]) { cursor -= 1 }
        guard cursor > 0, isIdentifierByte(bytes[cursor - 1]) else { return nil }
        let receiverOffset = UInt32(cursor - 1)
        // ponytail: a fixed depth also bounds legitimate `a.b.c…` chains;
        // eight attribute hops is deeper than any real annotation chain.
        guard memberHops < 8,
              case let .targets(classes, certainty) = try? session.typeHop(
                  file: file, offset: receiverOffset, context: context,
                  memberHops: memberHops + 1
              )
        else { return nil }

        var result: [ResolutionCandidate] = []
        for classCandidate in classes {
            guard classCandidate.target.localKind == .declarationFacet,
                  let (_, classIndex) = session.content(at: classCandidate.target.pathID),
                  classIndex.symbols.indices.contains(Int(classCandidate.target.localIndex))
            else { continue }
            let facet = classIndex.symbols[Int(classCandidate.target.localIndex)]
            guard facet.kind == .pythonClass,
                  let body = classIndex.scopes.filter({
                      $0.kind == .class
                          && facet.range.lowerBound <= $0.range.lowerBound
                          && $0.range.upperBound <= facet.range.upperBound
                  }).max(by: { $0.range.length < $1.range.length })
            else { continue }
            for (bindingIndex, binding) in classIndex.bindings.enumerated()
                where binding.scopeID == body.id && binding.localNameID == nameID
            {
                guard let bindingIndex = UInt32(exactly: bindingIndex) else { continue }
                result.append(candidate(
                    pathID: classCandidate.target.pathID,
                    localKind: .binding,
                    localIndex: bindingIndex,
                    certainty: certainty,
                    dispatch: .direct,
                    evidence: [.memberBinding(bindingIndex: bindingIndex)],
                    context: context
                ))
            }
        }
        return result.isEmpty ? nil : result
    }

    // MARK: Go

    /// Go selectors: `pkg.F` through the imported package, `x.M` through
    /// the receiver's type when its binding spells one, else by member
    /// name. Nil leaves a name that is not a selector to the lexical and
    /// package lookup in `resolve`.
    private func goSelectorCandidates(
        located: (range: ByteRange, nameID: NameID, call: UnresolvedCall?),
        file: PathID,
        index: ContentIndex,
        context: QueryContext
    ) -> [ResolutionCandidate]? {
        guard let bytes = session.sourceBytes(at: file) else { return nil }
        let kind = located.call?.syntacticKind
        let operand: ByteRange?
        switch kind {
        case .qualifiedCall?: operand = located.call?.qualifierRange
        case .methodCall?: operand = located.call?.receiverRange
        case nil: operand = selectorOperand(before: located.range, in: bytes)
        default: return nil
        }
        guard let operand else {
            return kind == .methodCall ? goMembers(named: located.nameID, from: file, context: context) : nil
        }
        let operandText = Int(operand.upperBound) <= bytes.count
            ? Array(bytes[Int(operand.lowerBound)..<Int(operand.upperBound)]) : []
        if !operandText.isEmpty, operandText.allSatisfy(isIdentifierByte) {
            let operandName = session.names.intern(String(decoding: operandText, as: UTF8.self))
            let lexical = lexicalBinding(
                named: operandName, at: operand.lowerBound,
                scopes: scopeChain(at: operand.lowerBound, in: index), in: index
            )
            if lexical == nil || lexical?.binding.kind == .importBinding,
               let (offset, binding) = index.imports.enumerated().first(where: { $0.element.localName == operandName }),
               let importIndex = UInt32(exactly: offset)
            {
                return goPackageMember(
                    named: located.nameID, binding: binding, importIndex: importIndex,
                    from: file, kind: kind, context: context
                )
            }
            if let hint = lexical?.binding.targetHint,
               let typed = goMembers(named: located.nameID, ofType: hint, from: file, context: context)
            {
                return typed
            }
        }
        return goMembers(named: located.nameID, from: file, context: context)
    }

    /// `F` in the package an import names; an import outside the unit's
    /// modules, or a name its package does not declare, stays unresolved.
    private func goPackageMember(
        named nameID: NameID,
        binding: ImportBinding,
        importIndex: UInt32,
        from file: PathID,
        kind: CallKind?,
        context: QueryContext
    ) -> [ResolutionCandidate] {
        let found = session.moduleMap.goPackageFiles(importPath: session.strings.resolve(binding.moduleSpecifier))
            .map { goPackageLevel(named: nameID, in: $0) } ?? []
        guard !found.isEmpty else {
            return [candidate(
                pathID: file, localKind: .importBinding, localIndex: importIndex, certainty: .unresolved,
                dispatch: dispatch(for: kind), evidence: [.uniqueImport(importBindingIndex: importIndex)],
                context: context
            )]
        }
        // Build-tag variants declare the name once per file.
        let certainty: Certainty = found.count == 1 ? .strong : .probable
        return sorted(found.map {
            candidate(
                pathID: $0.0, localIndex: $0.1, certainty: certainty, dispatch: dispatch(for: kind),
                evidence: [.uniqueImport(importBindingIndex: importIndex)], context: context
            )
        }, from: file)
    }

    /// Package-level declarations named `nameID` in `files`. Methods have
    /// no parent facet but are not package-level names.
    private func goPackageLevel(named nameID: NameID, in files: [PathID]) -> [(PathID, UInt32)] {
        files.flatMap { file -> [(PathID, UInt32)] in
            guard let (_, index) = session.content(at: file) else { return [] }
            return index.symbols.enumerated().compactMap { offset, facet in
                facet.parentFacetIndex == nil && facet.kind != .goMethod && facet.nameID == nameID
                    ? UInt32(exactly: offset).map { (file, $0) } : nil
            }
        }
    }

    /// Methods and fields named `nameID`: those of the receiver's type
    /// (`ofType`; nil when the type has none), else all of them at
    /// `.possible`.
    private func goMembers(
        named nameID: NameID,
        ofType hint: UnresolvedSymbolRef? = nil,
        from file: PathID,
        context: QueryContext
    ) -> [ResolutionCandidate]? {
        var interfaceMembers = Set<SymbolOccurrenceID>()
        let members = session.definitionOccurrences(named: nameID).filter { occurrence, facet, pathID in
            guard facet.kind == .goMethod || facet.kind == .goField,
                  let (_, target) = session.content(at: pathID)
            else { return false }
            if let parent = facet.parentFacetIndex, target.symbols.indices.contains(Int(parent)) {
                if target.symbols[Int(parent)].kind == .goInterface { interfaceMembers.insert(occurrence) }
                return hint.map { target.symbols[Int(parent)].nameID == $0.nameID } ?? true
            }
            return hint.map { hint in
                target.implRelations.contains {
                    $0.implFacetIndex == occurrence.localIndex && $0.typeNameID == hint.nameID
                }
            } ?? true
        }
        guard !members.isEmpty else { return hint == nil ? [] : nil }
        let certainty: Certainty
        let evidence: [ResolutionEvidence]
        if let hint {
            certainty = hint.hintKind == .unqualified && members.count == 1 ? .strong : .probable
            evidence = [.receiverType(nameID: hint.nameID)]
        } else {
            certainty = .possible
            evidence = [.methodNameOnly(nameID: nameID)]
        }
        return sorted(members.map { occurrence, _, pathID in
            candidate(
                pathID: pathID, localIndex: occurrence.localIndex, certainty: certainty,
                dispatch: hint == nil || interfaceMembers.contains(occurrence) ? .dynamicDispatch : .direct,
                evidence: evidence, context: context
            )
        }, from: file)
    }

    /// `x` in `x.name` (spaces allowed around the dot) ending right before
    /// `range`; nil when no identifier-ended operand precedes it.
    private func selectorOperand(before range: ByteRange, in bytes: [UInt8]) -> ByteRange? {
        var cursor = Int(range.lowerBound)
        guard cursor <= bytes.count else { return nil }
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }
        while cursor > 0, isSpace(bytes[cursor - 1]) { cursor -= 1 }
        guard cursor > 0, bytes[cursor - 1] == UInt8(ascii: ".") else { return nil }
        cursor -= 1
        while cursor > 0, isSpace(bytes[cursor - 1]) { cursor -= 1 }
        let end = cursor
        while cursor > 0, isIdentifierByte(bytes[cursor - 1]) { cursor -= 1 }
        guard cursor < end else { return nil }
        return ByteRange(lowerBound: UInt32(cursor), upperBound: UInt32(end))
    }


    /// Whether `.` (spaces allowed) comes right before byte `start`.
    private func precededByDot(_ start: Int, in bytes: [UInt8]) -> Bool {
        var cursor = start
        while cursor > 0,
              bytes[cursor - 1] == UInt8(ascii: " ") || bytes[cursor - 1] == UInt8(ascii: "\t")
        { cursor -= 1 }
        return cursor > 0 && bytes[cursor - 1] == UInt8(ascii: ".")
    }

    private func isIdentifierByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
            || byte == 0x5F
    }

    private func scopeChain(
        at offset: UInt32,
        in index: ContentIndex
    ) -> [ScopeRecord] {
        guard let innermost = index.scopes.filter({ $0.range.contains(offset) })
            .min(by: { $0.range.length < $1.range.length })
        else { return [] }
        let scopesByID = Dictionary(uniqueKeysWithValues: index.scopes.map { ($0.id, $0) })
        var result: [ScopeRecord] = []
        var current: ScopeRecord? = innermost
        while let scope = current {
            result.append(scope)
            current = scope.parent.flatMap { scopesByID[$0] }
        }
        return result
    }

    private func lexicalBinding(
        named nameID: NameID,
        at offset: UInt32,
        scopes: [ScopeRecord],
        in index: ContentIndex
    ) -> (index: UInt32, binding: BindingRecord)? {
        for scope in scopes {
            let matches = index.bindings.enumerated().filter { _, binding in
                guard binding.scopeID == scope.id,
                      binding.localNameID == nameID
                else { return false }
                return binding.kind == .param
                    || binding.declarationRange.lowerBound < offset
            }.sorted {
                $0.element.declarationRange.lowerBound
                    > $1.element.declarationRange.lowerBound
            }
            if let match = matches.first,
               let bindingIndex = UInt32(exactly: match.offset)
            {
                return (bindingIndex, match.element)
            }
        }
        return nil
    }

    private func receiverMethodCandidates(
        call: UnresolvedCall,
        methodNameID: NameID,
        from source: PathID,
        index: ContentIndex,
        context: QueryContext
    ) -> [ResolutionCandidate]? {
        guard let receiverRange = call.receiverRange,
              let bytes = session.sourceBytes(at: source),
              Int(receiverRange.upperBound) <= bytes.count
        else { return nil }
        let receiverBytes = bytes[
            Int(receiverRange.lowerBound)..<Int(receiverRange.upperBound)
        ]
        guard !receiverBytes.isEmpty,
              receiverBytes.allSatisfy(isIdentifierByte)
        else { return nil }
        let receiverNameID = session.names.intern(
            String(decoding: receiverBytes, as: UTF8.self)
        )
        let scopes = scopeChain(at: receiverRange.lowerBound, in: index)
        guard let binding = lexicalBinding(
            named: receiverNameID,
            at: receiverRange.lowerBound,
            scopes: scopes,
            in: index
        ), let targetHint = binding.binding.targetHint,
           targetHint.hintKind == .unqualified
            || targetHint.hintKind == .member
        else { return nil }

        let certainty: Certainty = targetHint.hintKind == .unqualified
            ? .strong : .probable
        var candidates: [ResolutionCandidate] = []
        for (key, implFacetIndex) in session.byTypeName[targetHint.nameID] ?? [] {
            guard let targetIndex = session.contentIndexes[key],
                  let relation = targetIndex.implRelations.first(where: {
                      $0.implFacetIndex == implFacetIndex
                  })
            else { continue }
            let dispatch: DispatchKind = relation.traitNameID == nil
                ? .direct : .traitDispatch
            for (facetIndex, facet) in targetIndex.symbols.enumerated()
                where facet.kind == .rustMethod
                    && facet.parentFacetIndex == implFacetIndex
                    && facet.nameID == methodNameID
            {
                guard let facetIndex = UInt32(exactly: facetIndex) else { continue }
                for file in session.occurrences(of: key) {
                    candidates.append(candidate(
                        pathID: file.pathID,
                        localIndex: facetIndex,
                        certainty: certainty,
                        dispatch: dispatch,
                        evidence: [.receiverType(nameID: targetHint.nameID)],
                        context: context
                    ))
                }
            }
        }
        return sorted(candidates, from: source)
    }

    private func receiverModuleImportCandidates(
        call: UnresolvedCall,
        from source: PathID,
        index: ContentIndex,
        context: QueryContext
    ) -> [ResolutionCandidate]? {
        guard let receiverRange = call.receiverRange,
              let bytes = session.sourceBytes(at: source),
              Int(receiverRange.upperBound) <= bytes.count,
              receiverRange.lowerBound < receiverRange.upperBound
        else { return nil }
        let receiverBytes = bytes[
            Int(receiverRange.lowerBound)..<Int(receiverRange.upperBound)
        ]
        guard receiverBytes.allSatisfy(isIdentifierByte) else { return nil }
        let receiverNameID = session.names.intern(
            String(decoding: receiverBytes, as: UTF8.self)
        )
        let visibleScopes = Set(scopeChain(
            at: receiverRange.lowerBound,
            in: index
        ).map(\.id))
        let moduleImport = index.imports.enumerated().first { item in
            item.element.localName == receiverNameID
                && (session.analysisProfile.language == .typescript
                    ? item.element.kind == .namespace
                    : item.element.kind == .module)
                && visibleScopes.contains(item.element.scopeID)
        }
        guard let moduleImport,
              let importIndex = UInt32(exactly: moduleImport.offset)
        else { return nil }
        return [candidate(
            pathID: source,
            localKind: .importBinding,
            localIndex: importIndex,
            certainty: .unresolved,
            dispatch: .dynamicDispatch,
            evidence: [.uniqueImport(importBindingIndex: importIndex)],
            context: context
        )]
    }

    private func methodCandidates(
        methodNameID: NameID,
        from source: PathID,
        context: QueryContext
    ) -> [ResolutionCandidate] {
        let results = session.definitionOccurrences(named: methodNameID).compactMap {
            occurrence, facet, _ -> ResolutionCandidate? in
            let methodKind: DeclarationKind
            let parentKind: DeclarationKind
            if session.analysisProfile.language == .typescript {
                methodKind = .typescriptFunction
                parentKind = .typescriptClass
            } else {
                methodKind = .pythonFunction
                parentKind = .pythonClass
            }
            guard facet.kind == methodKind,
                  let parent = facet.parentFacetIndex,
                  let (_, targetIndex) = session.content(at: occurrence.pathID),
                  targetIndex.symbols.indices.contains(Int(parent)),
                  targetIndex.symbols[Int(parent)].kind == parentKind
            else { return nil }
            return candidate(
                pathID: occurrence.pathID,
                localIndex: occurrence.localIndex,
                certainty: .possible,
                dispatch: .dynamicDispatch,
                evidence: [.methodNameOnly(nameID: methodNameID)],
                context: context
            )
        }
        return sorted(results, from: source)
    }

    private func globalCandidates(
        nameID: NameID,
        from source: PathID,
        certainty: Certainty,
        dispatch: DispatchKind,
        evidence: [ResolutionEvidence],
        context: QueryContext,
        kinds: Set<DeclarationKind>? = nil,
        space: SymbolSpace? = nil,
        occurrences: [(SymbolOccurrenceID, DeclarationFacet, PathID)]? = nil
    ) -> [ResolutionCandidate] {
        let results = (occurrences ?? session.definitionOccurrences(named: nameID)).compactMap {
            occurrence, facet, _ -> ResolutionCandidate? in
            if let kinds, !kinds.contains(facet.kind) { return nil }
            if let space, facet.space != space { return nil }
            return candidate(
                pathID: occurrence.pathID,
                localIndex: occurrence.localIndex,
                certainty: certainty,
                dispatch: dispatch,
                evidence: evidence,
                context: context
            )
        }
        return sorted(results, from: source)
    }

    private func candidate(
        pathID: PathID,
        localKind: LocalOccurrenceKind = .declarationFacet,
        localIndex: UInt32,
        certainty: Certainty,
        dispatch: DispatchKind,
        evidence: [ResolutionEvidence],
        completeness: Completeness = .complete,
        context: QueryContext
    ) -> ResolutionCandidate {
        // Design red line: this heuristic engine may emit Strong, never Exact.
        ResolutionCandidate(
            target: SymbolOccurrenceID(
                snapshotID: context.snapshotID,
                pathID: pathID,
                localKind: localKind,
                localIndex: localIndex
            ),
            certainty: min(certainty, .strong),
            dispatch: dispatch,
            provenance: .fuzzyResolver,
            completeness: completeness,
            evidence: evidence
        )
    }

    private func capped(_ certainty: Certainty, for kind: CallKind?) -> Certainty {
        if case .macroInvocation? = kind { return min(certainty, .possible) }
        return min(certainty, .strong)
    }

    private func dispatch(for kind: CallKind?) -> DispatchKind {
        switch kind {
        case .methodCall?: .dynamicDispatch
        case .macroInvocation?: .macroGenerated
        default: .direct
        }
    }

    private func isDirectCall(_ kind: CallKind?) -> Bool {
        if case .directCall? = kind { return true }
        return false
    }

    private func sorted(
        _ candidates: [ResolutionCandidate],
        from source: PathID
    ) -> [ResolutionCandidate] {
        let sourceDirectory = session.directory(of: source)
        return candidates.sorted {
            if $0.certainty != $1.certainty { return $0.certainty > $1.certainty }
            let lhsNearby = session.directory(of: $0.target.pathID) == sourceDirectory
            let rhsNearby = session.directory(of: $1.target.pathID) == sourceDirectory
            if lhsNearby != rhsNearby { return lhsNearby }
            let lhsPath = session.paths.resolve($0.target.pathID)
            let rhsPath = session.paths.resolve($1.target.pathID)
            if lhsPath != rhsPath { return lhsPath < rhsPath }
            return $0.target.localIndex < $1.target.localIndex
        }
    }
}
