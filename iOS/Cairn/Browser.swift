import CodeInsightGit
import SwiftUI

private enum Panel: String, Identifiable, CaseIterable {
    case quick = "Quick Open"
    case outline = "Outline"
    case symbols = "Project Symbols"
    case search = "Search Project"
    case context = "Context"
    case git = "Git History"
    case chat = "Ask AI"
    case guide = "File Guide"
    case library = "Reading"
    case settings = "Settings"
    var id: Self { self }
    var title: String { NSLocalizedString(rawValue, comment: "") }
}

struct Browser: View {
    let project: Workspace
    let close: () -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var column: NavigationSplitViewColumn = .sidebar
    @State private var panel: Panel?
    @State private var selected = ""
    @State private var point = (1, 1)
    @State private var query = ""
    @State private var reference: (location: Location, source: String)?
    @State private var showReference = false
    @State private var data: Data?
    @State private var loadedKey = ""
    @State private var text: String?
    @State private var failure: String?
    @State private var results = AnalysisResults()
    @State private var anchor: (path: String, value: String)?
    @State private var dependency: (url: URL, line: Int, text: String)?
    @State private var jumpID = 0
    @State private var target = 1

    private var path: String? { project.current?.path }
    private var key: String { (project.snapshot?.snapshotID.rawValue.uuidString ?? "") + "/" + (path ?? "") }
    private var canAnalyze: Bool { !project.sessions.isEmpty }
    private var parent: Int? { project.state.cursor.flatMap { project.state.visits[$0].parent } }
    private var children: [Int] {
        guard let cursor = project.state.cursor else { return [] }
        return project.state.visits.indices.filter { project.state.visits[$0].parent == cursor }
    }

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $column) {
            ProjectFiles(project: project, select: select, side: openSide)
                .navigationTitle(project.name)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Projects", systemImage: "square.grid.2x2", action: close)
                    }
                    if sizeClass == .compact { ToolbarItem(placement: .topBarTrailing) { actions } }
                }
        } detail: {
            Group {
                if let path, let snapshot = project.snapshot {
                    content(path, snapshot)
                } else if project.busy {
                    ProgressView("Opening Project…")
                } else {
                    ContentUnavailableView {
                        Label("Select a File", systemImage: "doc.text.magnifyingglass")
                    } actions: {
                        Button("Quick Open") { show(.quick) }.buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle(project.current?.name ?? project.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { actions }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button("Back", systemImage: "chevron.backward") { if let parent { visit(parent) } }
                        .cairnShortcut(.goBack).disabled(parent == nil)
                    Button("Forward", systemImage: "chevron.forward") { if let next = children.last { visit(next) } }
                        .cairnShortcut(.goForward).disabled(children.isEmpty)
                        .contextMenu {
                            ForEach(children, id: \.self) { child in
                                let place = project.state.visits[child].location
                                Button("\(place.name):\(place.line)") { visit(child) }
                            }
                        }
                    Spacer()
                    Button("Outline", systemImage: "list.bullet.indent") { show(.outline) }
                        .disabled(project.session == nil).cairnShortcut(.viewPanelOutline)
                    Spacer()
                    Button("Reading", systemImage: "books.vertical") { show(.library) }.cairnShortcut(.viewShowBookmarks)
                    Spacer()
                    Button("Ask AI", systemImage: "bubble.left.and.text.bubble.right") { show(.chat) }
                        .disabled(text == nil).cairnShortcut(.viewPanelAI)
                }
            }
        }
        .inspector(isPresented: $showReference) {
            if let reference {
                VStack(spacing: 0) {
                    HStack {
                        Button {
                            select(reference.location)
                            showReference = false
                        } label: { PlaceLabel(spot: reference.location) }
                        Spacer()
                        Button("Close", systemImage: "xmark.circle.fill") { showReference = false }
                            .labelStyle(.iconOnly).frame(width: 44, height: 44)
                    }.padding(.leading)
                    SourceReader(path: reference.location.path, text: reference.source,
                                 line: reference.location.line, onSelect: { row, _ in
                        var location = reference.location
                        location.line = row
                        select(location)
                        showReference = false
                    }, onAsk: { snippet in
                        select(reference.location)
                        showReference = false
                        selected = snippet
                        panel = .chat
                    }, onBookmark: { line in
                        project.bookmark(line, at: reference.location)
                    }, bookmarks: marks(reference.location.path), projectID: project.id).id(reference.location)
                }
                .inspectorColumnWidth(min: 300, ideal: 440, max: 700)
                .presentationDetents([.medium, .large])
            }
        }
        .safeAreaInset(edge: .bottom) {
            if results.isActive { AnalysisResultsBar(results: results, open: open) }
            if let revision = project.revision {
                Button { project.load(nil) } label: {
                    Label("\(revision.prefix(8))  ·  " + String(localized: "Return to Working Tree"),
                          systemImage: "arrow.triangle.branch").font(.footnote).frame(maxWidth: .infinity, minHeight: 36)
                }.background(.thinMaterial)
            }
        }
        .onChange(of: project.sessions.map(\.analysisProfile.id)) { results.clear() }
        .onChange(of: project.snapshot?.snapshotID) {
            results.clear()
            anchor = nil
            showReference = false
            reference = nil
            if let spot = project.current { target = spot.line; column = .detail }
        }
        .task(id: key) {
            text = nil
            data = nil
            failure = nil
            loadedKey = key
            guard let path, let snapshot = project.snapshot else { return }
            do {
                let bytes = try await readFile(path, in: snapshot)
                guard !Task.isCancelled else { return }
                if DocumentPreview.supports(path) { data = bytes }
                else if !bytes.contains(0), let source = String(data: bytes, encoding: .utf8) { text = source }
                else { failure = String(localized: "This file is not UTF-8 text or a supported preview.") }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .sheet(item: $panel) { item in
            NavigationStack {
                sheet(item)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        if item != .settings {
                            ToolbarItem(placement: .cancellationAction) { Button("Close") { panel = nil } }
                        }
                    }
            }
            .presentationDetents(item == .context ? [.medium, .large] : [.large])
            .presentationDragIndicator(.visible)
        }
        .onChange(of: panel) { if panel != .context { dependency = nil } }
        .alert("Cairn", isPresented: Binding(get: { project.issue != nil }, set: { if !$0 { project.issue = nil } })) {
            Button("OK") { project.issue = nil }
            if project.snapshot == nil {
                Button("Working Tree") { project.load(nil) }
            }
        } message: { Text(project.issue ?? "") }
    }

    @ViewBuilder private func content(_ path: String, _ snapshot: any Snapshot) -> some View {
        if loadedKey != key { ProgressView() }
        else if let failure {
            ContentUnavailableView(failure, systemImage: "doc.badge.ellipsis")
        } else if let data {
            DocumentPreview(path: path, data: data, read: { try await readFile($0, in: snapshot) },
                            open: { open($0, 1) }, anchor: anchor?.path == path ? anchor?.value : nil,
                            openAnchor: { next, fragment in
                                open(next, 1)
                                anchor = (next, fragment)
                            }).id(key)
        } else if let text {
            SourceReader(path: path, text: text, line: target, onSelect: { row, column in
                point = (row, column)
                show(.context)
            }, onAsk: { snippet in
                selected = snippet
                panel = .chat
            }, onBookmark: { project.bookmark($0) }, onPosition: { row in
                if project.current?.path == path { project.state.position(row) }
            }, jumpID: jumpID, bookmarks: marks(path), projectID: project.id,
               onNavigate: { open(path, $0) }).id(key)
        } else { ProgressView() }
    }

    private var actions: some View {
        Menu {
            Button("Quick Open", systemImage: "magnifyingglass") { show(.quick) }.cairnShortcut(.fileQuickOpen)
            Button("Search Project", systemImage: "text.magnifyingglass") { show(.search) }
                .cairnShortcut(.findInProject).disabled(project.snapshot == nil)
            Button("Project Symbols", systemImage: "curlybraces") { show(.symbols) }
                .cairnShortcut(.viewPanelSymbols).disabled(!canAnalyze)
            if let spot = project.current {
                let kept = project.state.tabs.firstIndex { $0.path == spot.path && $0.revision == spot.revision }
                Section {
                    Button(kept == nil ? "Keep Open" : "Unpin File", systemImage: kept == nil ? "pin" : "pin.slash") {
                        if let kept { project.state.tabs.remove(at: kept) } else { project.state.tabs.append(spot) }
                        project.save()
                    }
                    if let text {
                        Button("Open to Side", systemImage: "rectangle.split.2x1") {
                            reference = (spot, text)
                            showReference = true
                        }
                    }
                    Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = spot.path }
                    Button("File Guide", systemImage: "map") { show(.guide) }.disabled(text == nil).cairnShortcut(.viewPanelGuide)
                }
            }
            Section {
                Button("Reading", systemImage: "books.vertical") { show(.library) }
                if !project.remote { Button("Git History", systemImage: "clock.arrow.circlepath") { show(.git) } }
                Button("Reload Project", systemImage: "arrow.clockwise") { project.load(project.revision) }
                    .cairnShortcut(.fileRefreshIndex)
            }
            if reference != nil && !showReference {
                Button("Show Reference", systemImage: "sidebar.right") { showReference = true }
            }
            Button("Settings", systemImage: "gearshape") { show(.settings) }.keyboardShortcut(",")
            Button("Projects", systemImage: "square.grid.2x2", action: close)
        } label: { Image(systemName: "ellipsis.circle") }
            .accessibilityLabel("Project Actions")
    }

    @ViewBuilder private func sheet(_ item: Panel) -> some View {
        switch item {
        case .quick: quick
        case .settings: Preferences(project: project)
        case .library: ReadingLibrary(project: project, select: select, visit: visit)
        case .search, .symbols, .outline:
            AnalysisView(sessions: project.sessions, snapshot: project.snapshot, path: path, projectID: project.id,
                         mode: item == .search ? .search : (item == .outline ? .outline : .symbols),
                         open: open, freeze: freeze, initialQuery: query, results: results, line: project.current?.line ?? 1)
        case .context:
            if let session = project.session, let path, let text {
                ContextView(session: session, path: path, text: text, line: point.0, column: point.1,
                            open: open, freeze: freeze, exact: project.exact, openDependency: { url, line, bytes in
                    dependency = (url, line, String(decoding: bytes, as: UTF8.self))
                })
                .navigationDestination(isPresented: Binding(get: { dependency != nil }, set: { if !$0 { dependency = nil } })) {
                    if let source = dependency {
                        SourceReader(path: source.url.lastPathComponent, text: source.text, line: source.line,
                                     onSelect: { _, _ in }, onAsk: { _ in }, onBookmark: { _ in }, dependency: true)
                            .navigationTitle(source.url.lastPathComponent)
                    }
                }
            } else if project.indexing { ProgressView("Indexing…") }
            else { ContentUnavailableView("No Symbol Index", systemImage: "curlybraces") }
        case .chat, .guide:
            if let path, let text, let snapshot = project.snapshot {
                AIView(path: path, text: text, selection: selected, guide: item == .guide,
                       projectID: project.id, files: project.files, source: snapshot, open: open,
                       sessions: project.sessions, root: project.remote ? nil : project.root, revision: project.revision,
                       exact: project.exact?.enabled == true ? project.exact : nil)
            }
        case .git:
            GitView(root: project.root, path: path, open: { path, sha, line in
                select(Location(path: path, line: line, revision: sha))
            }, switchSnapshot: { sha in
                panel = nil
                project.load(sha)
            }, snapshot: project.snapshot, rules: project.state.rules, currentText: text)
        }
    }

    private var quick: some View {
        List {
            let term = String(query.dropFirst())
            switch query.first {
            case ">":
                ForEach(Panel.allCases.filter { available($0) && (term.isEmpty || $0.title.localizedCaseInsensitiveContains(term)) }) { item in
                    Button(item.title) { show(item) }
                }
            case "@", "#":
                let mode: Panel = query.first == "@" ? .outline : .symbols
                Button(mode.title + " · " + term) { query = term; panel = mode }
                    .disabled(mode == .outline ? project.session == nil : !canAnalyze)
            case ":":
                if let path, let line = Int(term), line > 0, line <= (text?.utf8.filter { $0 == 10 }.count ?? 0) + 1 {
                    Button("\(path):\(line)") { open(path, line) }
                }
            default:
                ForEach(query.isEmpty ? project.files : project.files.filter { $0.localizedCaseInsensitiveContains(query) }, id: \.self) { file in
                    Button(file) { open(file, 1) }
                }
            }
        }
        .navigationTitle("Quick Open")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "File, > command, @ outline, # symbol, : line")
        .textInputAutocapitalization(.never).autocorrectionDisabled()
    }

    private func available(_ item: Panel) -> Bool {
        switch item {
        case .quick, .context: false
        case .git: !project.remote
        case .chat, .guide: text != nil
        case .search: project.snapshot != nil
        case .symbols: canAnalyze
        case .outline: project.session != nil
        default: true
        }
    }

    private func freeze(_ rows: [(String, Int)]) {
        let spots = rows.map { Location(path: $0.0, line: $0.1, revision: project.revision) }
        let evidence = panel == .search ? results.search.query : panel?.title
        panel = nil
        Task {
            await project.freeze(spots, evidence: evidence)
            if project.issue == nil { panel = .library }
        }
    }

    private func openSide(_ spot: Location) {
        guard let snapshot = project.snapshot else { return }
        Task {
            do {
                let bytes = try await readFile(spot.path, in: snapshot)
                guard snapshot.snapshotID == project.snapshot?.snapshotID else { return }
                guard !bytes.contains(0), let source = String(data: bytes, encoding: .utf8)
                else { throw CocoaError(.fileReadInapplicableStringEncoding) }
                reference = (spot, source)
                showReference = true
            } catch { project.issue = error.localizedDescription }
        }
    }

    private func marks(_ file: String) -> Set<Int> {
        Set(project.state.bookmarks.filter { $0.path == file && project.isAnchored($0) }.map(\.line))
    }

    private func show(_ item: Panel) {
        selected = ""
        query = ""
        panel = item
    }

    private func open(_ path: String, _ line: Int) {
        select(Location(path: path, line: line, revision: project.revision))
    }

    private func select(_ spot: Location) { navigate(spot, nil) }
    private func visit(_ index: Int) { navigate(project.state.visits[index].location, index) }

    private func navigate(_ spot: Location, _ cursor: Int?) {
        panel = nil
        anchor = nil
        project.go(spot, cursor: cursor)
        target = spot.line
        jumpID += 1
        column = .detail
    }
}
