import CodeInsightCore
import CodeInsightEngine
import SwiftUI

struct SymbolsView: View {
    let sessions: [EngineSession]
    let path: String?
    let line: Int
    let mode: AnalysisMode
    let open: (String, Int) -> Void
    let freeze: ([(String, Int)]) -> Void
    let initialQuery: String

    @State private var model = ProjectSymbolsPanelModel()
    @State private var query = ""
    @State private var note = ""
    @State private var outline: [ProjectSymbol] = []
    @State private var expanded = Set<String>()
    @State private var collapsed = Set<String>()

    var body: some View {
        ScrollViewReader { proxy in
            List {
                if mode == .outline {
                    ForEach(outline, id: \.occurrence) { symbol in
                        if let path {
                            symbolRow(symbol, path: path, title: symbol.name)
                                .padding(.leading, symbol.parentFacetIndex == nil ? 0 : 16)
                        }
                    }
                } else if model.status == .indexing {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    let summary = model.summary
                    Text("\(summary.shown) / \(summary.total) · \(summary.files) \(analysisLabel("Files")) · \(summary.languages.map(\.analysisName).joined(separator: ", "))")
                        .foregroundStyle(.secondary).font(.caption)
                    if !note.isEmpty { Text(note).foregroundStyle(.secondary) }
                    ForEach(nodes(), id: \.key) { item in
                        branch(item)
                            .padding(.leading, CGFloat(min(7, item.level)) * 14)
                            .disabled(model.isStale)
                            .id(item.key)
                    }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                HStack {
                    if mode == .symbols {
                        filters
                        Picker(analysisLabel("Group by"), selection: Binding(get: { model.organization }, set: model.setOrganization)) {
                            Text(analysisLabel("Kind")).tag(ProjectSymbolOrganization.kind)
                            Text(analysisLabel("Module")).tag(ProjectSymbolOrganization.module)
                        }.pickerStyle(.segmented)
                        Button(analysisLabel("Locate symbol"), systemImage: "scope") { locate(proxy) }
                            .disabled(path == nil)
                    } else { Spacer() }
                    Button(analysisLabel("Freeze reading set"), systemImage: "books.vertical") { freezeSelection() }
                        .disabled(mode == .outline ? outline.isEmpty : model.isStale || model.summary.shown == 0)
                }
                .labelStyle(.iconOnly).buttonStyle(.bordered)
                .frame(minHeight: 48).padding(.horizontal).background(.bar)
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: Text(analysisLabel("Filter symbols")))
        .onAppear { query = initialQuery }
        .task(id: sessions.map(ObjectIdentifier.init)) {
            guard mode == .symbols else { return }
            model.setCurrentFile(path)
            model.update(sessions: sessions.map { ($0, $0.analysisContext) }, indexing: false)
        }
        .task(id: query) {
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return }
            note = ""
            collapsed.removeAll()
            if mode == .outline, let path,
               let session = sessions.first(where: { $0.searchIncludes(pathID: $0.paths.intern(path)) }) {
                let items = await outlineRows(session: session, path: path, query: query)
                if !Task.isCancelled { outline = items }
            } else {
                model.setFilterText(query)
            }
        }
    }

    private var filters: some View {
        Menu {
            Toggle(analysisLabel("Public only"), isOn: Binding(get: { model.publicOnly }, set: model.setPublicOnly))
            Picker(analysisLabel("Scope"), selection: Binding(get: { model.scope }, set: model.setScope)) {
                Text(analysisLabel("Whole project")).tag(ProjectSymbolScope.project)
                Text(analysisLabel("Current folder")).tag(ProjectSymbolScope.currentDirectory)
            }
            Menu(analysisLabel("Kind")) {
                ForEach(ProjectSymbolGroup.allCases, id: \.self) { group in
                    Toggle(group.title, isOn: Binding(get: { model.enabledGroups.contains(group) },
                                                      set: { model.setGroup(group, enabled: $0) }))
                }
            }
        } label: { Label(analysisLabel("Options"), systemImage: "line.3.horizontal.decrease.circle") }
    }

    // The AppModel tree uses integer handles within one load. The view keeps
    // identities across filtering and reloads by the model's expansion keys.
    private typealias Item = (key: String, node: Int, level: Int, expanded: Bool)

    private func key(_ node: Int) -> String {
        let group = model.key(of: node)
        // Several methods or impl blocks can share a name and a source path.
        guard case let .symbol(row, _) = model.node(node)?.content,
              let symbol = model.row(row)?.symbol else { return group }
        return group + "#" + String(symbol.facetIndex)
    }

    private func nodes(all: Bool = false) -> [Item] {
        _ = model.revision
        var visible: [Item] = []
        func appendChildren(_ parent: Int, level: Int) {
            let children = model.visibleChildren(of: parent)
            for node in children {
                let key = key(node)
                let autoExpand = !model.filterText.isEmpty || (level == 0 && children.count == 1)
                let showing = expanded.contains(key) || (autoExpand && !collapsed.contains(key))
                visible.append((key, node, level, showing))
                if all || showing { appendChildren(node, level: level + 1) }
            }
        }
        appendChildren(model.rootNode, level: 0)
        return visible
    }

    @ViewBuilder private func branch(_ item: Item) -> some View {
        if let node = model.node(item.node) {
            HStack(spacing: 3) {
                if !model.visibleChildren(of: item.node).isEmpty {
                    Button {
                        if item.expanded { expanded.remove(item.key); collapsed.insert(item.key) }
                        else { expanded.insert(item.key); collapsed.remove(item.key) }
                    } label: {
                        HStack {
                            Image(systemName: item.expanded ? "chevron.down" : "chevron.right")
                                .frame(width: 32, height: 44)
                            if let title = title(node.content) {
                                Text(title).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(String(model.count(of: item.node))).foregroundStyle(.secondary)
                            }
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(title(node.content) ?? analysisLabel(item.expanded ? "Collapse" : "Expand"))
                }
                if case let .symbol(id, merged) = node.content, let row = model.row(id) {
                    let name = model.qualifiedName(ofRow: id) ?? row.name
                    VStack(alignment: .leading) {
                        symbolRow(row.symbol, path: row.path, title: name)
                            .opacity(model.isDimmed(item.node) ? 0.55 : 1)
                        if merged { Text(analysisLabel("Merged by name")).font(.caption2) }
                    }
                }
            }
        }
    }

    private func title(_ content: ProjectSymbolNode.Content) -> String? {
        switch content {
        case .group(let kind): return kind.title
        case .unit(let id):
            guard let listing = model.listing(id) else { return nil }
            return listing.language.analysisName + " · " + listing.unitRoot
        case .crate(let name), .module(let name), .file(let name): return name
        case .unmounted: return analysisLabel("Unmounted files")
        default: return nil
        }
    }

    private func symbolRow(_ symbol: ProjectSymbol, path: String, title: String) -> some View {
        Button {
            open(path, Int(symbol.line))
        } label: {
            HStack {
                if let visibility = symbol.visibility {
                    Image(systemName: visibility == .public ? "circle.fill" : visibility == .private ? "circle" : "circle.lefthalf.filled")
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityLabel(analysisLabel(String(describing: visibility)))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.body.monospaced()).lineLimit(2).truncationMode(.head)
                    Text("\(symbol.kind.language.analysisName) · \(path):\(symbol.line)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(analysisLabel("Copy qualified name"), systemImage: "doc.on.doc") { UIPasteboard.general.string = title }
            Button(analysisLabel("Freeze reading set"), systemImage: "books.vertical") { freeze([(path, Int(symbol.line))]) }
        }
    }

    private func freezeSelection() {
        if mode == .outline, let path {
            freeze(outline.map { (path, Int($0.line)) })
        } else {
            var seen = Set<Int>()
            freeze(nodes(all: true).compactMap { item in
                guard !model.isDimmed(item.node), case let .symbol(index, _) = model.node(item.node)?.content,
                      seen.insert(index).inserted, let row = model.row(index) else { return nil }
                return (row.path, Int(row.symbol.line))
            })
        }
    }

    private func locate(_ proxy: ScrollViewProxy) {
        guard let path, let session = sessions.first(where: { $0.searchIncludes(pathID: $0.paths.intern(path)) }),
              let file = session.searchIndex(for: session.paths.intern(path)),
              let number = UInt32(exactly: line),
              let offset = file.lineTable.byteOffset(line: number, column: 1) else { return }
        let name = file.symbols.first { file.lineTable.lineColumn(at: $0.nameRange.lowerBound)?.line == number }
        switch model.locate(path: path, offset: name?.nameRange.lowerBound ?? offset) {
        case .found(let id):
            note = ""
            var parent = model.node(id)?.parent
            while let node = parent {
                expanded.insert(key(node))
                parent = model.node(node)?.parent
            }
            Task { @MainActor in
                await Task.yield()
                withAnimation { proxy.scrollTo(key(id), anchor: .center) }
            }
        case .hiddenByFilter: note = analysisLabel("Hidden by filters")
        case .notFound: note = analysisLabel("No indexed declaration")
        }
    }
}

private extension ProjectSymbolGroup {
    var title: String { analysisLabel("group." + rawValue) }
}

private func outlineRows(session: EngineSession, path: String, query: String) async -> [ProjectSymbol] {
    let pid = session.paths.intern(path)
    guard let file = session.searchIndex(for: pid) else { return [] }
    let names = file.symbols.map { session.names.resolve($0.nameID) }
    let match = query.isEmpty ? nil : SymbolNameMatcher(names: names).matches(query)
    return file.symbols.enumerated().compactMap { i, item -> ProjectSymbol? in
        if let match, match[names[i]] == nil { return nil }
        let occurrence = SymbolOccurrenceID(snapshotID: session.snapshotID, pathID: pid, localKind: .declarationFacet,
                                            localIndex: UInt32(i))
        return ProjectSymbol(occurrence: occurrence, fileIndex: 0, name: names[i], kind: item.kind,
                             visibility: item.visibility, nameRange: item.nameRange, range: item.range,
                             line: file.lineTable.lineColumn(at: item.nameRange.lowerBound)?.line ?? 1,
                             parentFacetIndex: item.parentFacetIndex, implTraitName: nil)
    }.sorted { $0.nameRange < $1.nameRange }
}
