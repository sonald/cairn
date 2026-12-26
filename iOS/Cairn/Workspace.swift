import CodeInsightCore
import CodeInsightEngine
import CodeInsightGit
import SwiftUI

struct Location: Codable, Hashable, Identifiable {
    var path: String
    var line = 1
    var revision: String?
    var name: String { (path as NSString).lastPathComponent }
    var id: Self { self }
    var citation: String { "\(path):\(line)" + (revision.map { " @ " + $0 } ?? "") }

    func sameFile(as other: Location) -> Bool {
        path == other.path && revision == other.revision
    }
}

struct ReadingState: Codable {
    struct Visit: Codable {
        var location: Location
        var parent: Int?
        // Scrolling changes the resume position, not the target of a past jump.
        var entryLine: Int?

        var destination: Location {
            var result = location
            result.line = entryLine ?? location.line
            return result
        }
    }

    struct Collection: Codable, Identifiable {
        var id = UUID()
        var name: String
        var excerpts: [Location: String]
        var note = ""
        var order: [Location]?
        var evidence: String?
        var captured: Date?
        var identities: [Location: ContentID]?
        var importedItems: [ReadingTransfer.Item]?

        var locations: [Location] {
            order ?? excerpts.keys.sorted { ($0.path, $0.line) < ($1.path, $1.line) }
        }
    }

    var schemaVersion: Int?
    var visits: [Visit] = []
    var cursor: Int?
    var tabs: [Location] = []
    var bookmarks: [Location] = []
    var bookmarkIDs: [Location: ContentID]?
    var bookmarkMetadata: [Location: ReadingTransfer.Bookmark]?
    var bookmarkNotes: [Location: String]?
    var collections: [Collection] = []
    var rustFeatures: [String: String]?
    var rules = ""
    var current: Location? {
        guard let cursor, visits.indices.contains(cursor) else { return nil }
        return visits[cursor].location
    }

    func branch(endingAt index: Int?) -> [Int] {
        var result: [Int] = []
        var next = index
        while let i = next, visits.indices.contains(i) {
            result.append(i)
            guard let parent = visits[i].parent, parent < i else { break }
            next = parent
        }
        return result.reversed()
    }

    mutating func removeBookmark(at index: Int) {
        let spot = bookmarks.remove(at: index)
        bookmarkIDs?[spot] = nil
        bookmarkNotes?[spot] = nil
        bookmarkMetadata?[spot] = nil
    }

    mutating func anchor(_ spot: Location, to digest: ContentID) {
        if bookmarkIDs == nil { bookmarkIDs = [:] }
        bookmarkIDs?[spot] = digest
        if !bookmarks.contains(spot) { bookmarks.insert(spot, at: 0) }
    }

    mutating func visit(_ destination: Location) {
        guard current != destination else { return }
        visits.append(Visit(location: destination, parent: cursor, entryLine: destination.line))
        cursor = visits.count - 1
        if let tab = tabs.firstIndex(where: { $0.sameFile(as: destination) }) { tabs[tab] = destination }
    }

    mutating func position(_ line: Int) {
        guard let cursor, visits.indices.contains(cursor), line > 0 else { return }
        if visits[cursor].entryLine == nil { visits[cursor].entryLine = visits[cursor].location.line }
        visits[cursor].location.line = line
        if let tab = tabs.firstIndex(where: { $0.path == current?.path && $0.revision == current?.revision }) {
            tabs[tab].line = line
        }
    }
}

@MainActor @Observable
final class Workspace {
    let root: URL
    let id: String
    let name: String
    private let storage: URL
    private let scoped: Bool
    private var loading: Task<Void, Never>?
    private(set) var exact: RemoteAnalysis?
    private(set) var snapshot: (any Snapshot)?
    private(set) var files: [String] = []
    private(set) var fileIDs: [String: ContentID] = [:]
    private(set) var sessions: [EngineSession] = []
    private(set) var busy = false
    private(set) var indexing = false
    var issue: String?
    var state = ReadingState()
    private(set) var readingProblem: String?
    private(set) var canRestore = false
    private var backup: URL { storage.appendingPathExtension("backup") }
    var remote: Bool { snapshot is SFTPSnapshot }
    var revision: String? { (snapshot as? CommitSnapshot)?.commitOID.hex }
    var current: Location? { state.current }
    var session: EngineSession? {
        guard let path = current?.path else { return nil }
        return sessions.first { $0.searchIncludes(pathID: $0.paths.intern(path)) }
    }

    init(root: URL, id: String, name: String, scoped: Bool) {
        self.root = root
        self.id = id
        self.name = name
        self.scoped = scoped
        storage = URL.applicationSupportDirectory.appending(path: "Reading/\(id).json")
        readSession()
    }

    private enum SessionError: LocalizedError {
        case unsupportedVersion
        var errorDescription: String? {
            String(localized: "This reading session requires another version of Cairn.")
        }
    }

    private func decodeSession(_ data: Data) throws -> ReadingState {
        let version = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let value = version?["schemaVersion"], (value as? Int) != 1 {
            throw SessionError.unsupportedVersion
        }
        return try JSONDecoder().decode(ReadingState.self, from: data)
    }

    func readSession(restore: Bool = false) {
        let firstOpen = readingProblem == nil
        guard !restore || canRestore else { return }
        canRestore = false
        do {
            let original: Data?
            do {
                original = try Data(contentsOf: storage)
            } catch CocoaError.fileReadNoSuchFile {
                original = nil
            }
            if let original {
                do {
                    state = try decodeSession(original)
                    readingProblem = nil
                    return
                } catch let error as SessionError {
                    throw error
                } catch {
                    readingProblem = String(localized: "The reading session is damaged. The original has been preserved.")
                }
            } else {
                readingProblem = String(localized: "The reading session is missing.")
            }
            let data: Data
            let recovered: ReadingState
            do {
                data = try Data(contentsOf: backup)
                recovered = try decodeSession(data)
            } catch CocoaError.fileReadNoSuchFile {
                if original == nil && firstOpen { readingProblem = nil }
                return
            } catch { return }
            canRestore = true
            guard restore else { return }
            if let original {
                let archive = storage.appendingPathExtension(UUID().uuidString + ".corrupt")
                try original.write(to: archive, options: [.atomic, .completeFileProtection])
            }
            try data.write(to: storage, options: [.atomic, .completeFileProtection])
            state = recovered
            readingProblem = nil
            canRestore = false
        } catch { readingProblem = error.localizedDescription }
    }

    isolated deinit {
        loading?.cancel()
        exact?.stop()
        if scoped { root.stopAccessingSecurityScopedResource() }
    }

    func close() {
        exact?.stop()
        loading?.cancel()
        save()
    }

    func save() {
        guard readingProblem == nil else { return }
        do {
            try FileManager.default.createDirectory(at: storage.deletingLastPathComponent(), withIntermediateDirectories: true)
            state.schemaVersion = 1
            let data = try JSONEncoder().encode(state)
            try data.write(to: storage, options: [.atomic, .completeFileProtection])
            try data.write(to: backup, options: [.atomic, .completeFileProtection])
            if let remote = snapshot as? SFTPSnapshot {
                RemoteView.updateRules(for: remote.projectRootName, rules: state.rules)
            }
        } catch { issue = error.localizedDescription }
    }

    func load(_ revision: String?, destination: Location? = nil, cursor: Int? = nil, remoteSource: SFTPSnapshot? = nil) {
        guard readingProblem == nil else {
            snapshot = remoteSource
            return
        }
        loading?.cancel()
        busy = true
        indexing = false
        let previous = snapshot as? SFTPSnapshot
        if let remoteSource { state.rules = remoteSource.pathRules.lines.joined(separator: "\n") }
        let rules = ProjectPathRules(lines: state.rules.components(separatedBy: .newlines))
        loading = Task { [weak self, root] in
            do {
                let captureTask = Task.detached(priority: .userInitiated) { () -> (any Snapshot, [String], [String: ContentID]) in
                    let source: any Snapshot
                    if let remoteSource { source = remoteSource }
                    else if let previous { source = try previous.reload(pathRules: rules) }
                    else if let revision {
                        source = try CommitSnapshot(repositoryURL: root, revision: revision, pathRules: rules)
                    } else {
                        source = try WorktreeSnapshot(repositoryURL: root, pathRules: rules)
                    }
                    let files = source.listFiles().filter { $0.fileMode.isRegularFile }
                    return (source, files.map(\.path).sorted(), Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.contentID) }))
                }
                let capture = try await withTaskCancellationHandler {
                    try await captureTask.value
                } onCancel: { captureTask.cancel() }
                guard !Task.isCancelled, let self else { return }
                self.files = capture.1
                self.fileIDs = capture.2
                let resumeExact = exact?.enabled == true
                exact?.stop()
                exact = nil
                self.snapshot = capture.0
                self.sessions = []
                self.busy = false
                if let destination, !files.contains(destination.path) {
                    issue = GitError.missingPath(destination.path).localizedDescription
                }
                if let destination, files.contains(destination.path) {
                    if let cursor { state.cursor = cursor } else { state.visit(destination) }
                } else if let previous = current, files.contains(previous.path) {
                    state.visit(Location(path: previous.path, line: previous.line, revision: self.revision))
                } else {
                    state.cursor = nil
                }
                save()
                indexing = true
                let work = Task.detached(priority: .utility) {
                    let indexer = capture.0 is SFTPSnapshot ? ProjectIndexer() : ProjectIndexer(persistingProjectAt: root)
                    let store = ProjectIndexStore(sourceBytes: SourceByteCache(budgetBytes: 48 << 20))
                    let prepared = try indexer.prepareSnapshots(capture.0, into: store, languages: capture.0.languages)
                    return try prepared.flatMap(indexer.completeSnapshot)
                }
                let result = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: { work.cancel() }
                guard !Task.isCancelled else { return }
                sessions = result.map { session in
                    guard session.analysisProfile.language == .rust,
                          let raw = self.state.rustFeatures?[session.paths.resolve(session.analysisProfile.projectRoot)],
                          let choice = FeatureSelection(rawValue: raw)
                    else { return session }
                    return session.reprofiled(featureSelection: choice)
                }
                if let remote = capture.0 as? SFTPSnapshot {
                    exact = RemoteAnalysis(snapshot: remote, sessions: sessions)
                    if resumeExact { exact?.enable() }
                }
                indexing = false
            } catch {
                guard !Task.isCancelled else { return }
                self?.busy = false
                self?.indexing = false
                self?.issue = error.localizedDescription
            }
        }
    }

    func selectFeatures(_ choice: FeatureSelection) {
        guard let current = session, current.analysisProfile.language == .rust,
              let index = sessions.firstIndex(where: { $0 === current }),
              current.analysisProfile.featureSelection != choice else { return }
        let prefix = current.paths.resolve(current.analysisProfile.projectRoot)
        if state.rustFeatures == nil { state.rustFeatures = [:] }
        state.rustFeatures?[prefix] = choice.rawValue
        sessions[index] = current.reprofiled(featureSelection: choice)
        exact?.updateUnits(sessions)
        save()
    }

    func go(_ location: Location, cursor: Int? = nil) {
        if remote && location.revision != nil {
            warn("远端不支持历史提交。", "Remote history is unavailable.")
            return
        }
        if location.revision != revision {
            load(location.revision, destination: location, cursor: cursor)
        } else if files.contains(location.path) {
            if let cursor { state.cursor = cursor } else { state.visit(location) }
            save()
        } else {
            issue = GitError.missingPath(location.path).localizedDescription
        }
    }

    private func warn(_ zh: String, _ en: String) {
        issue = Locale.current.language.languageCode == "zh" ? zh : en
    }

    func bookmark(_ line: Int, at location: Location? = nil) {
        guard var spot = location ?? current else { return }
        spot.line = line
        if let i = state.bookmarks.firstIndex(of: spot) {
            guard isAnchored(spot) else {
                warn("请在书签列表中重新定位此书签。", "Re-anchor this bookmark in Reading.")
                return
            }
            state.removeBookmark(at: i)
        } else {
            guard state.bookmarks.count < 32 else {
                warn("最多保存 32 个书签。", "You can save up to 32 bookmarks.")
                return
            }
            guard line > 0, spot.revision == revision, let id = fileIDs[spot.path],
                  LanguageMode.classify(path: spot.path) != nil else {
                warn("仅支持已分析的源码文件。", "Bookmarks require an analyzed source file.")
                return
            }
            state.anchor(spot, to: id)
        }
        save()
    }

    func isAnchored(_ spot: Location) -> Bool {
        guard spot.revision == revision, let digest = state.bookmarkIDs?[spot] else { return false }
        return fileIDs[spot.path] == digest
    }

    /// Whether `spot` is in the open revision and its file still has these contents.
    func holds(_ spot: Location, contentID: String?) -> Bool {
        guard spot.revision == revision, let digest = fileIDs[spot.path] else { return false }
        return digest.transferHex == contentID
    }

    func freeze(_ locations: [Location], evidence: String? = nil) async {
        guard let snapshot, !locations.isEmpty else { return }
        let rules = ProjectPathRules(lines: state.rules.components(separatedBy: .newlines))
        do {
            let (excerpts, identities) = try await Task.detached { [root] in
                var result: [Location: String] = [:]
                var identities: [Location: ContentID] = [:]
                for (revision, spots) in Dictionary(grouping: locations, by: \.revision) {
                    let source: any Snapshot
                    if revision == (snapshot as? CommitSnapshot)?.commitOID.hex { source = snapshot }
                    else if let revision { source = try CommitSnapshot(repositoryURL: root, revision: revision, pathRules: rules) }
                    else { source = try WorktreeSnapshot(repositoryURL: root, pathRules: rules) }
                    for (path, group) in Dictionary(grouping: spots, by: \.path) {
                        let bytes = try source.readBytes(path: path)
                        guard !bytes.contains(0), let text = String(bytes: bytes, encoding: .utf8)
                        else { throw CocoaError(.fileReadInapplicableStringEncoding, userInfo: [NSFilePathErrorKey: path]) }
                        let digest = ContentID.sha256(of: bytes)
                        let lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
                        for spot in group {
                            guard (1...lines.count).contains(spot.line) else { throw GitError.missingPath(spot.citation) }
                            result[spot] = lines.dropFirst(max(0, spot.line - 3)).prefix(6).joined(separator: "\n")
                            identities[spot] = digest
                        }
                    }
                }
                return (result, identities)
            }.value
            state.collections.insert(.init(name: Date.now.formatted(), excerpts: excerpts, order: locations,
                                           evidence: evidence, captured: .now, identities: identities), at: 0)
            save()
        } catch { issue = error.localizedDescription }
    }
}

func readFile(_ path: String, in snapshot: any Snapshot) async throws -> Data {
    try await Task.detached(priority: .userInitiated) {
        return Data(try snapshot.readBytes(path: path))
    }.value
}

extension ReadingState.Collection {
    var transferItems: [ReadingTransfer.Item] {
        importedItems ?? locations.map { spot in
            ReadingTransfer.Item(path: spot.path, revision: spot.revision, line: spot.line,
                                 byteOffset: -1, contentID: identities?[spot]?.transferHex,
                                 sourceText: excerpts[spot] ?? "", symbol: nil, isAnswer: false,
                                 firstLine: max(1, spot.line - 2))
        }
    }
}

extension ReadingState {
    mutating func transfer(project: String) -> ReadingTransfer {
        if bookmarkMetadata == nil { bookmarkMetadata = [:] }
        var marks: [ReadingTransfer.Bookmark] = []
        for spot in bookmarks {
            let previous = bookmarkMetadata?[spot]
            let mark = ReadingTransfer.Bookmark(
                id: previous?.id ?? UUID(), path: spot.path, revision: spot.revision,
                line: spot.line, byteOffset: previous?.byteOffset ?? -1,
                contentID: bookmarkIDs?[spot]?.transferHex, note: bookmarkNotes?[spot] ?? "",
                symbol: previous?.symbol, kind: previous?.kind, context: previous?.context)
            bookmarkMetadata?[spot] = mark
            marks.append(mark)
        }
        let sets = collections.map {
            ReadingTransfer.Collection(id: $0.id, title: $0.name, items: $0.transferItems, note: $0.note)
        }
        return ReadingTransfer(project: project, bookmarks: marks, collections: sets)
    }

    mutating func merge(_ transfer: ReadingTransfer) {
        if bookmarkMetadata == nil { bookmarkMetadata = [:] }
        if bookmarkNotes == nil { bookmarkNotes = [:] }
        if bookmarkIDs == nil { bookmarkIDs = [:] }
        var ids = Set(bookmarkMetadata?.values.map(\.id) ?? [])
        for mark in transfer.bookmarks {
            let spot = Location(path: mark.path, line: mark.line, revision: mark.revision)
            if bookmarks.contains(spot) {
                let old = bookmarkNotes?[spot] ?? ""
                let divider = "\n\n——\n\n"
                var notes = old.components(separatedBy: divider).filter { !$0.isEmpty }
                for text in mark.note.components(separatedBy: divider) where !text.isEmpty && !notes.contains(text) {
                    notes.append(text)
                }
                if !mark.note.isEmpty { bookmarkNotes?[spot] = notes.joined(separator: divider) }
                continue
            }
            bookmarks.append(spot)
            if ids.insert(mark.id).inserted { bookmarkMetadata?[spot] = mark }
            bookmarkIDs?[spot] = ContentID(transferHex: mark.contentID)
            if !mark.note.isEmpty { bookmarkNotes?[spot] = mark.note }
        }
        for set in transfer.collections {
            if collections.contains(where: {
                $0.name == set.title && $0.note == set.note && $0.transferItems == set.items
            }) { continue }
            let id = collections.contains { $0.id == set.id } ? UUID() : set.id
            collections.append(.init(id: id, name: set.title, excerpts: [:], note: set.note,
                                     importedItems: set.items))
        }
    }
}
