import CodeInsightCore
import CodeInsightGit
import SwiftUI
import UniformTypeIdentifiers

struct ProjectFiles: View {
    let project: Workspace
    let select: (Location) -> Void
    var side: ((Location) -> Void)? = nil
    @Environment(\.locale) private var locale
    private var zh: Bool { locale.language.languageCode == "zh" }
    @State private var expanded = Set<String>()
    @State private var filter = ""
    @State private var folders: [String: [String]] = [:]

    var body: some View {
        ScrollViewReader { proxy in
            files
                .onChange(of: project.current?.path, initial: true) { _, path in
                    if let path { reveal(path, proxy) }
                }
                .onChange(of: folders.count) { _, _ in
                    if let path = project.current?.path { reveal(path, proxy) }
                }
                .toolbar {
                    if project.current != nil {
                        Button {
                            if let path = project.current?.path { reveal(path, proxy) }
                        } label: {
                            Label(zh ? "定位当前文件" : "Reveal current file", systemImage: "scope")
                        }
                    }
                }
        }
    }

    private var files: some View {
        List {
            if project.indexing || project.busy {
                HStack {
                    ProgressView()
                    if project.busy { Text("Opening Project…") } else { Text("Indexing…") }
                }
            }
            if let snapshot = project.snapshot {
                if !snapshot.unreadablePaths.isEmpty {
                    DisclosureGroup(String(localized: "Unreadable Files") + " · \(snapshot.unreadablePaths.count)") {
                        ForEach(snapshot.unreadablePaths, id: \.self) { Text($0) }
                    }
                }
                if !snapshot.ruleExcludedPaths.isEmpty {
                    DisclosureGroup(String(localized: "Excluded Paths") + " · \(snapshot.ruleExcludedPaths.count)") {
                        ForEach(snapshot.ruleExcludedPaths, id: \.self) { Text($0) }
                    }
                }
            }
            if filter.isEmpty {
                if !project.state.tabs.isEmpty {
                    Section("Kept Open") {
                        ForEach(project.state.tabs) { item in
                            Button { switchTab(item) } label: { PlaceLabel(spot: item) }
                                .contextMenu {
                                    actions(item)
                                    Button(zh ? "关闭其他标签" : "Close other tabs") {
                                        project.state.tabs = [item]
                                        project.save()
                                    }
                                }
                        }
                        .onDelete { project.state.tabs.remove(atOffsets: $0); project.save() }
                        .onMove { project.state.tabs.move(fromOffsets: $0, toOffset: $1); project.save() }
                    }
                }
                Section {
                    ForEach(visible(""), id: \.self) { path in
                        let folder = folders[path] != nil
                        let active = project.current?.path == path
                        Button {
                            if folder {
                                if !expanded.insert(path).inserted { expanded.remove(path) }
                            } else { select(position(path)) }
                        } label: {
                            Label((path as NSString).lastPathComponent,
                                  systemImage: folder ? (expanded.contains(path) ? "folder.fill" : "folder") : "doc.text")
                                .foregroundStyle(active ? Color.accentColor : Color.primary)
                                .lineLimit(1).truncationMode(.middle)
                                .padding(.leading, CGFloat(min(7, path.filter { $0 == "/" }.count)) * 14)
                                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading).contentShape(Rectangle())
                        }
                        .id(path)
                        .contextMenu {
                            if folder {
                                Button(zh ? "展开子目录" : "Expand subfolders") {
                                    expanded.formUnion(folders.keys.filter { $0 == path || $0.hasPrefix(path + "/") })
                                }
                                Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = path }
                            } else {
                                actions(position(path))
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Files")
                        Text(String(project.files.count)).monospacedDigit()
                        Spacer()
                        if !expanded.isEmpty {
                            Button(zh ? "全部收起" : "Collapse all") { expanded.removeAll() }
                                .textCase(nil).frame(minHeight: 36)
                        }
                    }
                }
            } else {
                let matches = project.files.filter { $0.localizedCaseInsensitiveContains(filter) }
                if matches.isEmpty { ContentUnavailableView.search(text: filter) }
                ForEach(matches, id: \.self) { path in
                    Button(path) { select(position(path)) }
                        .contextMenu { actions(position(path)) }
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $filter, prompt: "Filter Files")
        .autocorrectionDisabled().textInputAutocapitalization(.never)
        .overlay {
            if !project.busy && project.snapshot != nil && project.files.isEmpty { ContentUnavailableView("No Files", systemImage: "folder") }
        }
        .task(id: project.snapshot?.snapshotID) {
            let paths = project.files
            let tree = await Task.detached {
                var children = [String: Set<String>]()
                for path in paths {
                    var parent = ""
                    for part in path.split(separator: "/") {
                        let child = parent.isEmpty ? String(part) : parent + "/" + part
                        children[parent, default: []].insert(child)
                        parent = child
                    }
                }
                return children.mapValues { items in items.sorted { a, b in
                    if (children[a] == nil) != (children[b] == nil) { return children[a] != nil }
                    return a.localizedStandardCompare(b) == .orderedAscending
                } }
            }.value
            if !Task.isCancelled { folders = tree }
        }
    }

    private func position(_ path: String) -> Location {
        let item = Location(path: path, revision: project.revision)
        if let current = project.current, current.sameFile(as: item) { return current }
        return project.state.tabs.first { $0.sameFile(as: item) } ?? item
    }

    private func switchTab(_ spot: Location) {
        // Reuse the tab's last visit rather than attaching it as a child of the previous tab.
        if project.revision == spot.revision, project.fileIDs[spot.path] != nil,
           let index = project.state.visits.lastIndex(where: { $0.location.sameFile(as: spot) }) {
            project.state.cursor = index
            project.state.position(spot.line)
        }
        select(spot)
    }

    @ViewBuilder private func actions(_ spot: Location) -> some View {
        let kept = project.state.tabs.contains { $0.sameFile(as: spot) }
        Button(kept ? "Unpin File" : "Keep Open", systemImage: kept ? "pin.slash" : "pin") {
            if kept { project.state.tabs.removeAll { $0.sameFile(as: spot) } }
            else { project.state.tabs.append(spot); select(spot) }
            project.save()
        }
        if let side, project.revision == spot.revision { Button("Open to Side", systemImage: "rectangle.split.2x1") { side(spot) } }
        Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = spot.path }
    }

    private func reveal(_ path: String, _ proxy: ScrollViewProxy) {
        filter = ""
        var parent = (path as NSString).deletingLastPathComponent
        while !parent.isEmpty && parent != "/" {
            expanded.insert(parent)
            parent = (parent as NSString).deletingLastPathComponent
        }
        Task { @MainActor in
            await Task.yield()
            proxy.scrollTo(path, anchor: .center)
        }
    }

    private func visible(_ directory: String) -> [String] {
        (folders[directory] ?? []).flatMap { [$0] + (expanded.contains($0) ? visible($0) : []) }
    }
}

struct PlaceLabel: View {
    let spot: Location
    var body: some View {
        VStack(alignment: .leading) {
            Text("\(spot.name):\(spot.line)").font(.body.monospaced()).lineLimit(1)
            Text([spot.revision.map { String($0.prefix(8)) }, spot.path].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
    }
}

struct ReadingLibrary: View {
    @Bindable var project: Workspace
    let select: (Location) -> Void
    let visit: (Int) -> Void
    @Environment(\.locale) private var locale
    @State private var freezing = false
    @State private var activeOnly = false
    @State private var editing: Location?
    @State private var error: String?
    private var zh: Bool { locale.language.languageCode == "zh" }

    var body: some View {
        List {
            Section("Reading Sets") {
                ForEach($project.state.collections) { $collection in
                    NavigationLink(collection.name) {
                        ReadingSetPage(project: project, collection: $collection, select: select)
                    }
                }
                .onDelete { project.state.collections.remove(atOffsets: $0); project.save() }
            }
            if !project.state.bookmarks.isEmpty {
                Section("Bookmarks") {
                    ForEach(project.state.bookmarks) { spot in
                        bookmark(spot)
                    }
                    .onDelete { offsets in
                        for index in offsets.reversed() { project.state.removeBookmark(at: index) }
                        project.save()
                    }
                }
            }
            ReadingExchange(project: project, zh: zh)
            trail
        }
        .navigationTitle("Reading")
        .sheet(item: $editing) { spot in
            BookmarkEditor(project: project, spot: spot)
        }
        .alert("Cairn", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
        .toolbar {
            if let current = project.current, LanguageMode.classify(path: current.path) != nil {
                Button {
                    if project.state.bookmarks.contains(current) { editing = current }
                    else {
                        project.bookmark(current.line)
                        if project.isAnchored(current) { editing = current }
                        else { error = project.issue; project.issue = nil }
                    }
                } label: {
                    Label(zh ? "当前位置的书签" : "Bookmark current position",
                          systemImage: project.isAnchored(current) ? "bookmark.fill" : "bookmark")
                }
            }
        }
    }

    private func bookmark(_ spot: Location) -> some View {
        let here = spot.revision == project.revision
        let valid = project.isAnchored(spot)
        return Button {
            if valid || (!here && spot.revision != nil && project.state.bookmarkIDs?[spot] != nil) {
                select(spot)
            } else if !here {
                error = zh ? "请先切换到该书签所在的版本。" : "Switch to this bookmark’s snapshot first."
            } else {
                editing = spot
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                PlaceLabel(spot: spot)
                if here && !valid {
                    Text(zh ? "文件已变化或不可用 · 重新定位" : "Changed or unavailable · Re-anchor")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let note = project.state.bookmarkNotes?[spot], !note.isEmpty {
                    Text(note).lineLimit(3).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .swipeActions(edge: .leading) {
            Button(zh ? "编辑" : "Edit", systemImage: "pencil") { editing = spot }.tint(.blue)
        }
        .contextMenu {
            Button(zh ? "编辑书签" : "Edit bookmark", systemImage: "pencil") { editing = spot }
            Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = spot.citation }
        }
    }

    private var trail: some View {
        let visits = project.state.visits
        let branch = project.state.branch(endingAt: project.state.cursor)
        let indices = activeOnly ? branch : Array(visits.indices)
        let children = Dictionary(grouping: visits.indices, by: { visits[$0].parent })
        return Section("Reading Trail") {
            Toggle(zh ? "只看当前路径" : "Only current path", isOn: $activeOnly)
            Button("Freeze Trail", systemImage: "snowflake") { freeze(project.state.cursor) }
                .disabled(freezing || branch.isEmpty)
            ForEach(indices.reversed(), id: \.self) { index in
                let step = visits[index]
                Button { visit(index) } label: {
                    HStack {
                        Image(systemName: index == project.state.cursor ? "location.fill" : "arrow.turn.down.right")
                        VStack(alignment: .leading) {
                            PlaceLabel(spot: step.location)
                            if let parent = step.parent, visits.indices.contains(parent) {
                                let from = visits[parent].location
                                Text("↳ \(from.name):\(from.line)").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        if let count = children[index]?.count, count > 1 {
                            Spacer()
                            Label(String(count), systemImage: "arrow.triangle.branch").font(.caption)
                        }
                    }
                }
                .contextMenu {
                    Button("Freeze Trail", systemImage: "snowflake") { freeze(index) }.disabled(freezing)
                    if let parent = step.parent, visits.indices.contains(parent) {
                        Button(zh ? "回到上一步" : "Go to parent", systemImage: "arrow.uturn.backward") { visit(parent) }
                    }
                    ForEach(children[index] ?? [], id: \.self) { next in
                        Button(visits[next].location.citation) { visit(next) }
                    }
                    Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = step.location.citation }
                }
            }
        }
    }

    private func freeze(_ index: Int?) {
        let path = project.state.branch(endingAt: index).map { project.state.visits[$0].destination }
        freezing = true
        Task {
            await project.freeze(path, evidence: String(localized: "Reading Trail"))
            error = project.issue
            project.issue = nil
            freezing = false
        }
    }
}

private struct BookmarkEditor: View {
    let project: Workspace
    let spot: Location
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var line = 1
    @State private var total = 0
    @State private var problem: String?
    private var zh: Bool { locale.language.languageCode == "zh" }

    var body: some View {
        NavigationStack {
            Form {
                PlaceLabel(spot: spot)
                Section {
                    TextField("Notes", text: $note, axis: .vertical).lineLimit(2...8)
                } footer: {
                    Text("\(note.utf8.count) / 2048 B")
                        .foregroundStyle(note.utf8.count > 2048 ? Color.red : .secondary)
                }
                if project.revision == spot.revision {
                    Section {
                        if !project.isAnchored(spot) {
                            Text(zh ? "此书签的原始内容已变化或不可用。" : "The bookmarked content changed or is unavailable.")
                        }
                        if let problem { Text(problem).foregroundStyle(.secondary) }
                        else if total > 0 {
                            Stepper(value: $line, in: 1...total) {
                                TextField(zh ? "行号" : "Line", value: $line, format: .number.grouping(.never))
                                    .keyboardType(.numberPad)
                            }
                            Button(zh ? "重新定位到此行" : "Re-anchor to this line") { save(move: true) }
                                .disabled(!(1...total).contains(line) || note.utf8.count > 2048)
                        } else { ProgressView() }
                    }
                }
            }
            .navigationTitle(zh ? "编辑书签" : "Edit bookmark")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(zh ? "取消" : "Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(zh ? "保存笔记" : "Save note") { save(move: false) }.disabled(note.utf8.count > 2048)
                }
            }
            .task {
                note = project.state.bookmarkNotes?[spot] ?? ""
                line = spot.line
                guard let snapshot = project.snapshot, project.revision == spot.revision else { return }
                do {
                    total = try await Task.detached { [spot] in
                        let bytes = try snapshot.readBytes(path: spot.path)
                        return 1 + bytes.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
                    }.value
                    line = min(total, max(1, line))
                } catch { problem = error.localizedDescription }
            }
        }
    }

    private func save(move: Bool) {
        guard let index = project.state.bookmarks.firstIndex(of: spot) else { return }
        var target = spot
        if move {
            guard let digest = project.fileIDs[spot.path], project.revision == spot.revision else { return }
            target.line = line
            guard target == spot || !project.state.bookmarks.contains(target) else {
                problem = zh ? "该行已有书签。" : "A bookmark already exists on that line."
                return
            }
            project.state.removeBookmark(at: index)
            project.state.anchor(target, to: digest)
        }
        if project.state.bookmarkNotes == nil { project.state.bookmarkNotes = [:] }
        project.state.bookmarkNotes?[target] = note.isEmpty ? nil : note
        project.save()
        dismiss()
    }
}

private struct ReadingSetPage: View {
    let project: Workspace
    @Binding var collection: ReadingState.Collection
    let select: (Location) -> Void
    @Environment(\.locale) private var locale
    @State private var exporting = false
    @State private var changed: Location?
    private var zh: Bool { locale.language.languageCode == "zh" }

    var body: some View {
        List {
            Section {
                TextField("Title", text: $collection.name)
                TextField("Notes", text: $collection.note, axis: .vertical)
                if let date = collection.captured { Text(date.formatted()).font(.caption).foregroundStyle(.secondary) }
                if let evidence = collection.evidence { Text(evidence).textSelection(.enabled) }
            }
            ForEach(Array(collection.transferItems.enumerated()), id: \.offset) { _, item in
                let spot = Location(path: item.path, line: item.line, revision: item.revision)
                Section {
                    if item.isAnswer {
                        Text(zh ? "AI 回答" : "AI answer").font(.headline)
                    } else {
                        Button {
                            if spot.revision != project.revision || project.fileIDs[spot.path] == nil ||
                                item.contentID != project.fileIDs[spot.path]?.transferHex {
                                changed = spot
                            } else { select(spot) }
                        } label: { PlaceLabel(spot: spot) }
                    }
                    Text(item.sourceText).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
        .navigationTitle(collection.name)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { project.save() }
        .toolbar {
            Button { exporting = true } label: {
                Label(zh ? "导出阅读集" : "Export reading set", systemImage: "square.and.arrow.up")
            }
        }
        .fileExporter(isPresented: $exporting, item: exporting ? markdown : nil,
                      contentTypes: [.plainText], defaultFilename: "Cairn.md") { _ in }
            onCancellation: {}
        .confirmationDialog(zh ? "此位置尚未核实。" : "This location has not been verified.",
                            isPresented: Binding(get: { changed != nil }, set: { if !$0 { changed = nil } }),
                            titleVisibility: .visible, presenting: changed) { spot in
            Button(zh ? "尝试打开该位置" : "Try opening this location") { select(spot) }
        }
    }

    private var markdown: String {
        var blocks = ["# " + collection.name, collection.note, collection.evidence ?? ""]
        if let date = collection.captured { blocks.append(date.ISO8601Format()) }
        for item in collection.transferItems {
            let spot = Location(path: item.path, line: item.line, revision: item.revision)
            blocks.append("## " + (item.isAnswer ? "AI" : spot.citation))
            if let hash = item.contentID { blocks.append("SHA-256 " + hash) }
            let source = item.sourceText
            blocks.append(source.components(separatedBy: "\n").map { "    " + $0 }.joined(separator: "\n"))
        }
        return blocks.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

private struct ReadingDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct ReadingExchange: View {
    let project: Workspace
    let zh: Bool
    @State private var importing = false
    @State private var exporting = false
    @State private var document: ReadingDocument?
    @State private var preview: ReadingTransfer?
    @State private var error: String?

    var body: some View {
        Section {
            Button(zh ? "导入阅读记录" : "Import reading data", systemImage: "square.and.arrow.down") {
                importing = true
            }
            Button(zh ? "导出阅读记录" : "Export reading data", systemImage: "square.and.arrow.up") {
                do {
                    let name = project.remote ? "Remote" : project.name
                    let transfer = project.state.transfer(project: name)
                    document = ReadingDocument(data: try transfer.encoded())
                    project.save()
                    exporting = true
                } catch { self.error = error.localizedDescription }
            }
        } footer: {
            Text(zh ? "交接文件包含书签、笔记和阅读集，可能含有源码及 AI 回答。" :
                    "Exports include bookmarks, notes and reading sets, which may contain source code and AI answers.")
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .json,
                      defaultFilename: "Cairn-reading.json") { result in
            if case .failure(let error) = result { self.error = error.localizedDescription }
            document = nil
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            Task {
                do {
                    let url = try result.get()
                    preview = try await Task.detached {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        let handle = try FileHandle(forReadingFrom: url)
                        defer { try? handle.close() }
                        let data = try handle.read(upToCount: ReadingTransfer.maxBytes + 1) ?? Data()
                        return try ReadingTransfer.decode(data)
                    }.value
                } catch { self.error = error.localizedDescription }
            }
        }
        .alert("Cairn", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
        .sheet(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
            if let preview { review(preview) }
        }
    }

    private func review(_ transfer: ReadingTransfer) -> some View {
        let spots = transfer.bookmarks.map { Location(path: $0.path, line: $0.line, revision: $0.revision) }
        let tooMany = Set(project.state.bookmarks + spots).count > 32
        return NavigationStack {
            List {
                Section {
                    Text(transfer.project + " → " + project.name)
                    Text(zh ? "同一位置的不同笔记将合并。阅读集有冲突时保留两份。" :
                            "Different notes at the same location are combined. Conflicting reading sets are kept separately.")
                    if tooMany {
                        Text(zh ? "合并后将超过 32 个书签，无法导入。" : "Import would exceed the 32-bookmark limit.")
                            .foregroundStyle(.orange)
                    }
                }
                Section("Bookmarks") {
                    ForEach(Array(spots.enumerated()), id: \.offset) { index, spot in
                        VStack(alignment: .leading) {
                            Text(spot.citation)
                            Text(transfer.bookmarks[index].note).lineLimit(3)
                            if spot.revision != project.revision || project.fileIDs[spot.path] == nil ||
                                project.fileIDs[spot.path]?.transferHex != transfer.bookmarks[index].contentID {
                                Text(zh ? "当前位置未核实" : "Location unverified").foregroundStyle(.orange)
                            }
                        }
                    }
                }
                Section("Reading Sets") {
                    ForEach(Array(transfer.collections.enumerated()), id: \.offset) { _, set in
                        Text(set.title + " (\(set.items.count))")
                    }
                }
            }
            .navigationTitle(zh ? "预览导入" : "Review Import")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { preview = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(zh ? "合并" : "Merge") {
                        project.state.merge(transfer)
                        project.save()
                        preview = nil
                    }.disabled(tooMany)
                }
            }
        }
    }
}
