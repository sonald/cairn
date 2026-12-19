import CodeInsightCore
import CodeInsightEngine
import CodeInsightGit
import SwiftUI

enum AnalysisMode: String {
    case outline = "Outline"
    case symbols = "Project Symbols"
    case search = "Search Project"
}

func analysisLabel(_ key: String) -> String {
    Bundle.main.localizedString(forKey: key, value: key, table: "Analysis")
}

func localizedFormat(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: analysisLabel(key), locale: Locale.current, arguments: arguments)
}

extension EngineSession {
    var analysisContext: QueryContext {
        QueryContext(snapshotID: snapshotID, analysisProfileID: analysisProfile.id, generation: 1)
    }
}

@MainActor @Observable
final class AnalysisResults {
    let search = SearchPanelModel()
    var isActive = false

    func clear() {
        isActive = false
        search.updateWorkspaceSessions([])
        search.clearSession()
        search.setTextSnapshot(nil)
    }

    func jump(_ open: (String, Int) -> Void) {
        guard let selection = search.openSelection(), let match = search.selectedMatch else { return }
        isActive = true
        open(selection.path, Int(match.line))
    }
}

struct AnalysisResultsBar: View {
    let results: AnalysisResults
    let open: (String, Int) -> Void

    var body: some View {
        let search = results.search
        HStack {
            Text(search.query).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text("\((search.selectedIndex ?? -1) + 1) / \(search.displayedMatchCount)").monospacedDigit()
            Button(analysisLabel("Previous Result"), systemImage: "chevron.up") {
                search.selectPrevious()
                results.jump(open)
            }.cairnShortcut(.previousProjectSearchResult)
            Button(analysisLabel("Next Result"), systemImage: "chevron.down") {
                search.selectNext()
                results.jump(open)
            }.cairnShortcut(.nextProjectSearchResult)
            Button(analysisLabel("Close results"), systemImage: "xmark") { results.isActive = false }
        }
        .buttonStyle(.bordered).labelStyle(.iconOnly)
        .font(.subheadline).padding(.horizontal).frame(minHeight: 48).background(.bar)
    }
}

struct AnalysisView: View {
    let sessions: [EngineSession]
    let snapshot: (any Snapshot)?
    let path: String?
    let projectID: String
    let mode: AnalysisMode
    let open: (String, Int) -> Void
    let freeze: ([(String, Int)]) -> Void
    let initialQuery: String
    let results: AnalysisResults
    var line = 1

    @State private var collapsed: Set<String> = []
    @State private var suggestions: [QuerySuggestion] = []
    @State private var showHelp = false
    @AppStorage("Cairn.search.suggestions") private var suggest = true
    private var historyKey: String { "Cairn.searchHistory." + projectID }
    private var search: SearchPanelModel { results.search }

    var body: some View {
        Group {
            if mode == .search {
                searchView
            } else {
                SymbolsView(sessions: sessions, path: path, line: line, mode: mode,
                            open: open, freeze: freeze, initialQuery: initialQuery)
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle(analysisLabel(mode.rawValue))
        .navigationBarTitleDisplayMode(.inline)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
    }

    private var searchView: some View {
        List {
            if search.isSearching { ProgressView().frame(maxWidth: .infinity) }
            if let error = search.syntaxError, let message = search.syntaxErrorMessage {
                Text("\(message) · \(error.range.lowerBound + 1)").foregroundStyle(.secondary)
            } else if let parsed = search.parsedQuery, !parsed.isEmpty, !parsed.isSimpleWord {
                SearchConditions(search: search, tokens: parsed.serializedConditions)
            }
            if search.query.isEmpty && !search.history.isEmpty {
                Section(analysisLabel("Recent searches")) {
                    ForEach(search.history, id: \.textAndOptions) { state in
                        Button { search.applyHistory(state) } label: {
                            HStack {
                                Text(state.text)
                                Spacer()
                                Text(state.options).foregroundStyle(.secondary).font(.caption.monospaced())
                            }
                        }
                    }
                    .onDelete { offsets in
                        var kept = search.history
                        kept.remove(atOffsets: offsets)
                        search.restoreHistory(kept, lastQuery: nil)
                        save()
                    }
                }
            }
            if !suggestions.isEmpty {
                Section(analysisLabel("Query suggestions")) {
                    ForEach(suggestions) { suggestion in
                        Button { search.applySuggestion(suggestion) } label: {
                            VStack(alignment: .leading) {
                                Text(suggestion.title).font(.body.monospaced())
                                Text(suggestion.explanation).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if !search.query.isEmpty && !search.isSearching && search.syntaxError == nil {
                summary
            }
            ForEach(search.groups, id: \.path) { group in
                Section {
                    if !collapsed.contains(group.path) {
                        ForEach(group.matches, id: \.value.byteRange) { match in
                            result(match, in: group)
                        }
                    }
                } header: {
                    Button {
                        if !collapsed.insert(group.path).inserted { collapsed.remove(group.path) }
                    } label: {
                        HStack {
                            Image(systemName: collapsed.contains(group.path) ? "chevron.right" : "chevron.down")
                            Text(group.path).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(String(group.matches.count))
                            if group.isTruncated { Text(analysisLabel("Partial")) }
                        }.textCase(nil)
                    }
                }.disabled(search.isStale || group.contentID == nil)
            }
        }
        .searchable(text: Binding(get: { search.query }, set: { search.setQuery($0) }),
                    placement: .navigationBarDrawer(displayMode: .always),
                    prompt: Text(analysisLabel(search.allProjectText ? "All project text" : "Search indexed source")))
        .onSubmit(of: .search) { search.commitQuery() }
        .safeAreaInset(edge: .top, spacing: 0) { options }
        .sheet(isPresented: $showHelp) { queryHelp }
        .onAppear {
            let stored = UserDefaults.standard
            let history = stored.data(forKey: historyKey).flatMap { try? JSONDecoder().decode([QueryState].self, from: $0) }
                ?? (stored.stringArray(forKey: historyKey) ?? []).map { QueryState(text: $0) }
            let last = results.isActive ? search.currentQueryState : nil
            search.restoreHistory(history, lastQuery: initialQuery.isEmpty ? last : QueryState(text: initialQuery))
        }
        .task(id: snapshot?.snapshotID) {
            search.setTextSnapshot(snapshot)
            if sessions.isEmpty { search.setAllProjectText(true) }
        }
        .task(id: sessions.map(ObjectIdentifier.init)) {
            search.updateWorkspaceSessions(sessions.map { ($0, $0.analysisContext) })
        }
        .onChange(of: search.requestID) {
            collapsed.removeAll()
            if search.query.isEmpty { results.isActive = false }
        }
        .task(id: [String(search.requestID), String(search.isSearching), String(suggest)]) {
            suggestions = []
            guard suggest, !search.isSearching else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { suggestions = search.suggestions }
        }
        .onDisappear {
            search.commitQuery()
            save()
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(search.history) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
    }

    private var options: some View {
        HStack {
            Menu {
                Toggle(analysisLabel("All project text"), isOn: Binding(get: { search.allProjectText }, set: search.setAllProjectText))
                    .disabled(sessions.isEmpty)
                Toggle(analysisLabel("Match case"), isOn: Binding(get: { search.isCaseSensitive }, set: search.setCaseSensitive))
                Toggle(analysisLabel("Whole words"), isOn: Binding(get: { search.isWholeWord }, set: search.setWholeWord))
                Toggle(analysisLabel("Regular expression"), isOn: Binding(get: { search.isRegex }, set: search.setRegex))
                Toggle(analysisLabel("Query suggestions"), isOn: $suggest)
                Menu(analysisLabel("Add condition")) {
                    ForEach(["lock", "lock OR acquire", "-test", "path:src/", "-path:tests/", "in:code",
                             "-in:comment", "near:5", "same:fn"], id: \.self) { token in
                        Button(token) { search.setQuery(search.query.isEmpty ? token : search.query + " " + token) }
                    }
                }
                Menu(analysisLabel("Recent searches")) {
                    ForEach(search.history, id: \.textAndOptions) { state in
                        Button(state.text + " " + state.options) { search.applyHistory(state) }
                    }
                }.disabled(search.history.isEmpty)
            } label: {
                Label(analysisLabel("Options"), systemImage: "line.3.horizontal.decrease.circle")
            }.accessibilityIdentifier("Options")
            Button(analysisLabel("Query syntax"), systemImage: "questionmark.circle") { showHelp = true }
                .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
            Spacer()
            Button {
                search.commitQuery()
                freeze(search.groups.flatMap { group in group.matches.map { (group.path, Int($0.value.line)) } })
            } label: {
                Label(analysisLabel("Freeze reading set"), systemImage: "books.vertical")
            }
            .accessibilityIdentifier("Freeze reading set")
            .disabled(search.isSearching || search.isStale || search.totalMatches == 0)
        }
        .font(.subheadline).padding(.horizontal).background(.bar)
    }

    private var summary: some View {
        let coverage: [(String, Int)] = [
            ("Files", search.fileCount), ("Searched", search.searchedFileCount), ("Filtered", search.excludedFileCount),
            ("Excluded by rules", search.projectExcludedPathCount ?? 0), ("Non-source", search.nonSourcePathCount),
            ("Skipped by regex", search.regexSkippedPathCount)
        ]
        let truncated = search.truncatedConditionIndices.sorted().map { String($0 + 1) }
        return VStack(alignment: .leading, spacing: 5) {
            Text("\(analysisLabel(search.isTruncated ? "Partial results" : "Results")) · \(search.totalMatches)").font(.headline)
            if !truncated.isEmpty {
                Text(analysisLabel("Partial conditions") + " " + truncated.joined(separator: ", "))
            }
            if let note = search.displayTruncationMessage { Text(note) }
            if search.totalMatches == 0 { Text(search.placeholder) }
            Text(search.searchedLanguages.map(\.analysisName).joined(separator: " · "))
            Text(coverage.filter { $0.1 > 0 }.map { "\(analysisLabel($0.0)) \($0.1)" }.joined(separator: " · "))
        }.font(.caption).foregroundStyle(.secondary)
    }

    private func result(_ item: SearchPanelModel.Match, in group: SearchPanelModel.Group) -> some View {
        let match = item.value
        return Button {
            let base = search.groups.prefix { $0 !== group }.reduce(0) { $0 + $1.matches.count }
            guard let index = group.matches.firstIndex(where: { $0 === item }) else { return }
            search.select(base + index)
            results.jump(open)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(match.highlightedLine).font(.system(.subheadline, design: .monospaced)).lineLimit(4)
                Text([match.symbolName, "\(group.path):\(match.line)"].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var queryHelp: some View {
        let examples = [
            ("lock await", "Match all words in one file"), ("lock OR mutex", "Match either term"),
            ("\"hello world\"", "Exact phrase"), ("/load[0-9]+/", "Regular expression"),
            ("lock -debug", "Exclude a term"), ("lock path:src/ -path:tests/", "Filter paths with globs"),
            ("TODO in:comment", "Use code, comment or string"), ("lock near:5 await", "Within five lines"),
            ("lock await same:fn", "Within one function")
        ]
        return NavigationStack {
            List {
                ForEach(examples, id: \.0) { example, note in
                    Button {
                        search.setQuery(example)
                        showHelp = false
                    } label: {
                        VStack(alignment: .leading) {
                            Text(example).font(.body.monospaced())
                            Text(analysisLabel(note)).foregroundStyle(.secondary).font(.caption)
                        }
                    }
                }
            }
            .navigationTitle(analysisLabel("Query syntax"))
            .toolbar { Button(analysisLabel("Close")) { showHelp = false } }
        }
    }
}

private struct SearchConditions: View {
    let search: SearchPanelModel
    let tokens: [String]
    @State private var original: String?
    @State private var edit = ""

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(tokens.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }, id: \.self) { token in
                    Button(token) {
                        edit = token
                        original = token
                    }.buttonStyle(.bordered).font(.footnote.monospaced())
                }
            }
        }
        .alert(analysisLabel("Edit condition"), isPresented: Binding(get: { original != nil }, set: { if !$0 { original = nil } }),
               presenting: original) { token in
            TextField(analysisLabel("Condition"), text: $edit)
            Button(analysisLabel("Apply")) { update(token, with: edit) }
            Button(analysisLabel("Delete"), role: .destructive) { update(token, with: "") }
            Button(analysisLabel("Cancel"), role: .cancel) {}
        }
    }

    private func update(_ token: String, with value: String) {
        let next = tokens.map { $0 == token ? value : $0 }.filter { !$0.isEmpty }
        search.setQuery(next.joined(separator: " "))
    }
}

private extension QueryState {
    var options: String { [caseSensitive ? "Aa" : "", wholeWord ? "W" : "", isRegex ? ".*" : ""].joined(separator: " ") }
    var textAndOptions: String { text + options }
}

extension LanguageID {
    var analysisName: String {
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

private extension SearchMatch {
    var highlightedLine: AttributedString {
        var result = AttributedString(lineText)
        let colors: [Color] = [.yellow, .mint, .orange, .purple]
        let grouped = conditionRanges.isEmpty ? [0: [byteRange]] : conditionRanges
        let base = Int(lineTextRange.lowerBound)
        for (condition, ranges) in grouped {
            for range in ranges where range.overlaps(lineTextRange) {
                let start = lineText.utf8.index(lineText.startIndex, offsetBy: max(0, Int(range.lowerBound) - base))
                let end = lineText.utf8.index(lineText.startIndex, offsetBy: min(lineText.utf8.count, Int(range.upperBound) - base))
                guard let lower = AttributedString.Index(start, within: result),
                      let upper = AttributedString.Index(end, within: result) else { continue }
                result[lower..<upper].backgroundColor = colors[condition % colors.count].opacity(0.38)
            }
        }
        return result
    }
}
