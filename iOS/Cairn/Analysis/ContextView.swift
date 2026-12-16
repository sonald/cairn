import CodeInsightCore
import CodeInsightEngine
import CodeInsightReaderCore
import SwiftUI

struct ContextView: View {
    let session: EngineSession
    let path: String
    let text: String
    let line: Int
    let column: Int
    let open: (String, Int) -> Void
    let freeze: ([(String, Int)]) -> Void
    var exact: RemoteAnalysis? = nil
    var openDependency: ((URL, Int, [UInt8]) -> Void)? = nil
    @State private var opening = false
    @State private var navigation: Task<Void, Never>?
    @State private var openError: String?

    @SceneStorage("Cairn.context.pin") private var pin: Data?
    @SceneStorage("Cairn.context.enclosing") private var enclosing = false
    @State private var showDocumentation = false
    @State private var documentation: SymbolDoc?
    @State private var readingDocumentation = false
    @State private var references = false
    @State private var groups: [(String, [Relation])] = []
    @State private var failure: String?
    @State private var loading = true

    private var pinned: Relation? {
        guard let pin, let row = try? JSONDecoder().decode(Relation.self, from: pin),
              row.snapshot == session.snapshotID.rawValue else { return nil }
        return row
    }

    var body: some View {
        List {
            if let pinned {
                Section(analysisLabel("Pinned")) { row(pinned) }
            }
            if opening { ProgressView() }
            if let openError { Text(openError).font(.footnote).foregroundStyle(.secondary) }
            if !enclosing, let exact, exact.snapshot.snapshotID == session.snapshotID {
                RemoteExactSection(service: exact, engine: session, path: path, line: line, column: column,
                                   row: row, freeze: freeze, missingHover: { showDocumentation = true })
                    .id([session.snapshotID.rawValue.uuidString, path, String(line), String(column)])
            }
            Picker(analysisLabel("Context"), selection: $enclosing) {
                Text(analysisLabel("Symbol")).tag(false)
                Text(analysisLabel("Enclosing declaration")).tag(true)
            }.pickerStyle(.segmented)
            sourceDocumentation
            Toggle(analysisLabel("Find references"), isOn: $references)
            if loading {
                ProgressView().frame(maxWidth: .infinity)
            } else if let failure {
                Text(failure).foregroundStyle(.secondary)
            } else if groups.isEmpty {
                ContentUnavailableView(analysisLabel("No indexed declaration"), systemImage: "scope")
            } else {
                ForEach(groups, id: \.0) { title, items in
                    Section {
                        if items.isEmpty { Text(analysisLabel("No matches")).foregroundStyle(.secondary) }
                        ForEach(items, id: \.self) { row($0) }
                    } header: {
                        HStack {
                            Text(analysisLabel(title) + " · \(items.count)")
                            Spacer()
                            Button(analysisLabel("Freeze reading set"), systemImage: "books.vertical") {
                                freeze(items.map { ($0.path, $0.line) })
                            }.labelStyle(.iconOnly).disabled(items.isEmpty)
                        }
                    }
                }
                Text(analysisLabel("Based on syntax in this analysis unit. Name matches can be ambiguous."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .onDisappear { navigation?.cancel() }
        .navigationTitle(analysisLabel("Context"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: [session.snapshotID.rawValue.uuidString, path, String(line), String(column), String(enclosing), String(references)]) {
            loading = true
            failure = nil
            do {
                let result = try await relations(session: session, path: path, text: text,
                                                 line: line, column: column, enclosing: enclosing, references: references)
                if !Task.isCancelled { groups = result }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
            if !Task.isCancelled { loading = false }
        }
    }

    private var sourceDocumentation: some View {
        DisclosureGroup(analysisLabel("Source documentation"), isExpanded: $showDocumentation) {
            if readingDocumentation {
                ProgressView()
            } else if let documentation, !documentation.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if let location = documentation.location {
                        Text(location).font(.caption).foregroundStyle(.secondary)
                    }
                    if let signature = documentation.signature {
                        Text(verbatim: signature).font(.subheadline.monospaced())
                    }
                    if !documentation.markdown.isEmpty {
                        Text(verbatim: documentation.markdown).font(.subheadline)
                    }
                }.textSelection(.enabled)
            } else {
                Text(analysisLabel("No source documentation found.")).foregroundStyle(.secondary)
            }
        }
        .task(id: [path, String(line), String(column), String(enclosing), String(showDocumentation)]) {
            guard showDocumentation else { return }
            readingDocumentation = true
            let doc = await lookupDocumentation(session: session, path: path, line: line, column: column, enclosing: enclosing)
            if !Task.isCancelled {
                documentation = doc
                readingDocumentation = false
            }
        }
    }

    private func navigate(_ item: Relation) {
        guard !opening else { return }
        opening = true
        openError = nil
        navigation = Task {
            defer { opening = false; navigation = nil }
            do {
                if item.dependency {
                    guard let exact, exact.enabled, let openDependency else { return }
                    let url = URL(fileURLWithPath: item.path)
                    let bytes = try await exact.dependency(url, for: path)
                    try Task.checkCancellation()
                    openDependency(url, item.line, bytes)
                } else {
                    if let exact {
                        let source = exact.snapshot
                        let valid = try await Task.detached {
                            try source.readFile(item.path) == source.readBytes(path: item.path)
                        }.value
                        guard valid else {
                            openError = analysisLabel("Source changed. Reload the project first.")
                            return
                        }
                    }
                    try Task.checkCancellation()
                    open(item.path, item.line)
                }
            } catch { if !Task.isCancelled { openError = error.localizedDescription } }
        }
    }

    private func row(_ item: Relation) -> some View {
        let isPinned = pinned == item
        let displayPath: String
        if item.dependency, let exact, item.path.hasPrefix(exact.projectRoot.path + "/") {
            displayPath = exact.snapshot.remoteRoot + item.path.dropFirst(exact.projectRoot.path.count)
        } else { displayPath = item.path }
        return HStack {
            Button {
                navigate(item)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.name).font(.headline.monospaced())
                    Text("\(displayPath):\(item.line):\(item.column)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    if !item.detail.isEmpty {
                        Text(item.detail).font(.caption).foregroundStyle(.tint)
                    }
                    if !item.excerpt.isEmpty {
                        Text(item.excerpt).font(.system(.footnote, design: .monospaced))
                            .lineLimit(6).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
                .disabled(opening || (item.dependency && exact?.enabled != true))
                .contextMenu {
                    Button(analysisLabel("Copy location"), systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = "\(displayPath):\(item.line):\(item.column)"
                    }
                    if !item.dependency {
                        Button(analysisLabel("Freeze reading set"), systemImage: "books.vertical") {
                            freeze([(item.path, item.line)])
                        }
                    }
                }
            Button {
                pin = isPinned ? nil : try? JSONEncoder().encode(item)
            } label: {
                Label(analysisLabel(isPinned ? "Unpin" : "Pin"), systemImage: isPinned ? "pin.slash" : "pin")
                    .labelStyle(.iconOnly).frame(width: 44, height: 44)
            }.buttonStyle(.borderless)
        }
    }
}

struct Relation: Sendable, Codable, Hashable {
    let snapshot: UUID
    let name: String
    let path: String
    let line: Int
    let detail: String
    let excerpt: String
    var column = 1
    var dependency: Bool { path.hasPrefix("/") }
}

private func evidence(_ certainty: Certainty, _ reasons: [ResolutionEvidence]) -> String {
    let labels: [String] = reasons.map { reason in
        switch reason {
        case .lexicalBinding: "Local binding"
        case .uniqueImport: "Unique import"
        case .sameFile: "Same file"
        case .nameOnly: "Name only"
        case .methodNameOnly: "Method name only"
        case .receiverType: "Receiver type"
        case .memberBinding: "Member binding"
        }
    }
    return ([String(describing: certainty).capitalized] + labels).map(analysisLabel).joined(separator: " · ")
}

private func relations(session: EngineSession, path: String, text: String, line: Int,
                       column: Int, enclosing: Bool, references: Bool) async throws -> [(String, [Relation])] {
    guard !text.isEmpty else { return [] }
    let pid = session.paths.intern(path)
    let context = session.analysisContext
    guard let index = session.searchIndex(for: pid),
          let row = UInt32(exactly: line), let col = UInt32(exactly: column),
          let offset = index.lineTable.byteOffset(line: row, column: col) else { return [] }
    var groups: [(String, [Relation])] = []
    func add(_ title: String, _ items: [Relation]) {
        var seen = Set<Relation>()
        if !items.isEmpty { groups.append((title, items.filter { seen.insert($0).inserted })) }
    }

    func location(_ id: SymbolOccurrenceID, detail: String = "", title: String? = nil,
                  preview: Bool = false) -> Relation? {
        guard let file = session.searchIndex(for: id.pathID) else { return nil }
        let i = Int(id.localIndex)
        let name: String
        let start: UInt32
        switch id.localKind {
        case .declarationFacet:
            let facet = file.symbols[i]
            name = session.names.resolve(facet.nameID)
            start = facet.nameRange.lowerBound
        case .binding:
            let binding = file.bindings[i]
            name = session.names.resolve(binding.localNameID)
            start = binding.declarationRange.lowerBound
        case .importBinding:
            let item = file.imports[i]
            name = (item.localName ?? item.importedName).map(session.names.resolve)
                ?? session.strings.resolve(item.moduleSpecifier)
            start = item.range.lowerBound
        case .callSite:
            let call = file.calls[i]
            name = session.names.resolve(call.nameID)
            start = call.nameRange.lowerBound
        }
        guard let position = file.lineTable.lineColumn(at: start) else { return nil }
        let line = position.line
        var excerpt = ""
        if preview, let bytes = session.bytes(for: file.key.contentID) {
            let starts = file.lineTable.lineStarts
            let lower = Int(starts[Int(line) - 1])
            let endLine = Int(line) + 4
            let end = endLine < starts.count ? Int(starts[endLine]) : bytes.count
            let declarationEnd = id.localKind == .declarationFacet ? Int(file.symbols[i].range.upperBound) : end
            let upper = min(lower + 900, end, max(lower, declarationEnd))
            excerpt = String(decoding: bytes[lower..<upper], as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        return Relation(snapshot: session.snapshotID.rawValue, name: title ?? name,
                        path: session.paths.resolve(id.pathID), line: Int(line), detail: detail, excerpt: excerpt, column: Int(position.column))
    }
    func candidate(_ value: ResolutionCandidate) -> Relation? {
        location(value.target, detail: evidence(value.certainty, value.evidence), preview: true)
    }

    var target: SymbolOccurrenceID?
    if !enclosing {
        let resolved = try session.resolve(file: pid, offset: offset, context: context)
        add("Definition", resolved.compactMap(candidate))
        target = resolved.first?.target
        switch try session.typeHop(file: pid, offset: offset, context: context) {
        case .targets(let targets, _):
            let spelling = try session.bindingSpelling(file: pid, offset: offset, context: context)
            let rows = targets.compactMap(candidate).map { item in
                guard let spelling else { return item }
                return Relation(snapshot: item.snapshot, name: spelling.text + " → " + item.name,
                                path: item.path, line: item.line, detail: item.detail, excerpt: item.excerpt,
                                column: item.column)
            }
            var seen = Set<Relation>()
            if !rows.isEmpty { groups.insert(("Type", rows.filter { seen.insert($0).inserted }), at: 0) }
        case .primitive(let name), .genericUnbounded(let name):
            add("Type", [Relation(snapshot: session.snapshotID.rawValue, name: name,
                                  path: path, line: line, detail: "", excerpt: "")])
        case .none: break
        }
    }
    if target == nil {
        if let local = enclosingDeclaration(index, offset: offset) {
            let id = SymbolOccurrenceID(snapshotID: session.snapshotID, pathID: pid,
                                        localKind: .declarationFacet, localIndex: UInt32(local))
            target = id
            if let item = location(id, preview: true) { add("Enclosing declaration", [item]) }
        }
    }
    guard let target, let file = session.searchIndex(for: target.pathID) else { return groups }
    if references {
        let name: String
        let range: ByteRange
        switch target.localKind {
        case .declarationFacet:
            let symbol = file.symbols[Int(target.localIndex)]
            name = session.names.resolve(symbol.nameID)
            range = symbol.nameRange
        case .binding:
            let binding = file.bindings[Int(target.localIndex)]
            name = session.names.resolve(binding.localNameID)
            range = binding.declarationRange
        default: return groups
        }
        guard !name.isEmpty else { return groups }
        var matches: [Relation] = []
        var partial = false
        let batches = try session.searchReferences(ContentSearchQuery(pattern: name, caseSensitive: true),
                                                    excludingPathID: target.pathID,
                                                    excludingRange: range, context: context)
        for try await batch in batches {
            try Task.checkCancellation()
            if batch.completeness != .complete { partial = true }
            for (id, hits) in batch.matchesByPath {
                if target.localKind == .binding && id != target.pathID { continue }
                for hit in hits {
                    let candidates = try session.resolve(file: id, offset: hit.byteRange.lowerBound, context: context)
                    let resolved = candidates.first { $0.target == target }
                    if resolved == nil && (!candidates.isEmpty || target.localKind == .binding) { continue }
                    matches.append(Relation(snapshot: session.snapshotID.rawValue, name: name,
                                            path: session.paths.resolve(id), line: Int(hit.line),
                                            detail: resolved.map { evidence($0.certainty, $0.evidence) } ?? analysisLabel("Name only"),
                                            excerpt: hit.lineText, column: Int(hit.column)))
                }
            }
        }
        var seen = Set<Relation>()
        groups.append((partial ? "References (partial)" : "References", matches.filter { seen.insert($0).inserted }))
        return groups
    }
    guard target.localKind == .declarationFacet else { return groups }
    let facet = file.symbols[Int(target.localIndex)]
    let name = session.names.resolve(facet.nameID)
    try Task.checkCancellation()
    let callers = try session.callers(of: target, context: context)
    add("Callers", callers.compactMap { caller in
        location(caller.callSite, detail: evidence(caller.certainty, caller.evidence),
                 title: caller.associatedFacet.map { session.names.resolve($0.nameID) })
    })
    let outgoing = try session.outgoingCalls(from: target, context: context)
    add(outgoing.completeness == .complete ? "Calls" : "Calls (partial)", outgoing.calls.flatMap { call -> [Relation] in
        if call.candidates.isEmpty {
            return [location(call.callSite, detail: analysisLabel("Unresolved"))].compactMap { $0 }
        }
        return call.candidates.compactMap { location($0.target, detail: evidence($0.certainty, $0.evidence)) }
    })
    try Task.checkCancellation()
    if facet.kind == .rustTrait {
        add("Implementations", try session.implementations(ofTrait: name, context: context).compactMap {
            location($0.implementation, detail: evidence($0.certainty, []), title: $0.typeName)
        })
    }
    add("Subtypes", try session.subtypes(of: target, context: context).compactMap(candidate))
    add("Overrides", try session.overrides(ofTraitMethod: target, context: context).compactMap(candidate))
    return groups
}


private func enclosingDeclaration(_ index: ContentIndex, offset: UInt32) -> Int? {
    let containing = index.symbols.enumerated().filter { $0.element.range.contains(offset) }
    let local = containing.filter { $0.element.kind.shape == .function }
        .min { $0.element.range.length < $1.element.range.length }
        ?? containing.filter { [.type, .trait, .container].contains($0.element.kind.shape.family) }
            .min { $0.element.range.length < $1.element.range.length }
    return local?.offset
}

// Resolve against captured bytes only, including when the definition is in another file.
private func lookupDocumentation(session: EngineSession, path: String, line: Int, column: Int,
                                 enclosing: Bool) async -> SymbolDoc? {
    let pid = session.paths.intern(path)
    guard let index = session.searchIndex(for: pid), let row = UInt32(exactly: line),
          let col = UInt32(exactly: column),
          let offset = index.lineTable.byteOffset(line: row, column: col) else { return nil }
    let local = enclosing ? enclosingDeclaration(index, offset: offset)
        : index.symbols.firstIndex { $0.kind != .rustImpl && $0.nameRange.contains(offset) }
    let source: ContentIndex
    let file: String
    let facet: DeclarationFacet
    if let local {
        source = index
        file = path
        facet = index.symbols[local]
    } else {
        guard !enclosing,
              let hits = try? session.resolve(file: pid, offset: offset, context: session.analysisContext),
              let target = hits.first(where: { $0.target.localKind == .declarationFacet && $0.certainty != .unresolved })?.target,
              let content = session.searchIndex(for: target.pathID) else { return nil }
        source = content
        file = session.paths.resolve(target.pathID)
        facet = content.symbols[Int(target.localIndex)]
    }
    guard !Task.isCancelled, let bytes = session.bytes(for: source.key.contentID),
          let loaded = try? DocumentLoader(source: { _ in bytes }).load(
              file: URL(fileURLWithPath: file), languageMode: source.key.languageMode
          ) else { return nil }
    let number = source.lineTable.lineColumn(at: facet.nameRange.lowerBound)?.line
    return syntacticSymbolDoc(forDeclarationAt: facet.range, in: loaded.document,
                              location: number.map { "\(file):\($0)" } ?? file)
}
