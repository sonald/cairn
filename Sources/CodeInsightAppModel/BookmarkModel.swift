import CodeInsightCore
import CodeInsightReaderCore
import Foundation
import Observation

/// Single-process authority for bookmark records and their persistence
/// state (§8.1): one instance shared by every window's BookmarkModel.
/// Jump/attempt state stays per-window in BookmarkModel.
@MainActor
@Observable
package final class SharedBookmarkStore {
    package private(set) var records: [BookmarkRecord] = []
    package private(set) var storageError: BookmarkStoreError?
    package private(set) var rescueBytes: Data?
    package private(set) var isDirty = false

    @ObservationIgnored private let store: BookmarkStore?
    /// Set when the launch load failed for any reason (corrupt, unreadable,
    /// newer schema…): the file on disk may hold records memory lacks, so
    /// it must never be overwritten in this process (§8.1).
    @ObservationIgnored package private(set) var loadFailed = false
    @ObservationIgnored private var observers: [@MainActor () -> Void] = []

    package convenience init(fileURL: URL) {
        self.init(store: BookmarkStore(fileURL: fileURL))
    }

    /// Without a store the records stay in memory, for tests that never touch disk.
    /// Loads from disk exactly once, here. A later reload would clobber a
    /// dirty in-memory table with stale disk contents (§8.1).
    package init(store: BookmarkStore? = nil) {
        self.store = store
        guard let store else { return }
        do {
            records = try store.load()
        } catch {
            storageError = error as? BookmarkStoreError ?? .unreadable
            rescueBytes = try? store.rawBytes()
            loadFailed = true
        }
    }

    /// Read-modify-write boundary: computes the next table from the latest
    /// shared records and persists it in one MainActor operation. Callers
    /// must not `await` between reading `records` and committing.
    @discardableResult
    package func commit(_ candidate: [BookmarkRecord]) -> Bool {
        defer { for observer in observers { observer() } }
        guard !loadFailed else { return false }
        do {
            try store?.replace(candidate)
            storageError = nil
        } catch {
            let failure = error as? BookmarkStoreError ?? .writeFailed
            storageError = failure
            guard failure == .writeFailed else { return false }
        }
        // After a failed write the newest in-memory table stays authoritative
        // and dirty; the next commit retries from it (§8.1).
        records = candidate
        isDirty = storageError != nil
        return true
    }

    /// Registers a per-window change callback.
    package func addObserver(_ observer: @escaping @MainActor () -> Void) { observers.append(observer) }
}

package enum BookmarkStatus: Hashable, Sendable {
    case exactContent
    case drifted
    case revisionUnavailable
    case fileAbsent
    case offsetInvalid
    case notEvaluated

    package var attemptMessage: String? {
        switch self {
        case .exactContent: nil
        case .drifted: localized("model.bookmark.driftMessage")
        case .revisionUnavailable: localized("model.bookmark.revisionMessage")
        case .fileAbsent: localized("model.bookmark.absentMessage")
        case .offsetInvalid: localized("model.bookmark.offsetMessage")
        case .notEvaluated: nil
        }
    }

    package var displayText: String {
        switch self {
        case .exactContent: localized("model.bookmark.exact")
        case .drifted: localized("model.bookmark.drift")
        case .revisionUnavailable: localized("model.bookmark.revision")
        case .fileAbsent: localized("model.bookmark.absent")
        case .offsetInvalid: localized("model.bookmark.offset")
        case .notEvaluated: localized("model.bookmark.unevaluated")
        }
    }

    package static func evaluate(
        record: BookmarkRecord,
        snapshot: BookmarkRecord.SnapshotAnchor?,
        revisionAvailable: Bool,
        capturedSource: (contentID: ContentID, bytes: [UInt8])?
    ) -> BookmarkStatus {
        guard snapshot == record.snapshot else {
            if case .commit = record.snapshot, !revisionAvailable {
                return .revisionUnavailable
            }
            return .notEvaluated
        }
        if case .commit = record.snapshot, !revisionAvailable {
            return .revisionUnavailable
        }
        guard let capturedSource else { return .fileAbsent }
        guard capturedSource.contentID == record.contentID else {
            if case .worktree = record.snapshot { return .drifted }
            return .fileAbsent
        }
        guard let byteOffset = record.resolvedOffset(in: capturedSource.bytes),
              ByteUTF16Map(validUTF8: capturedSource.bytes)
                .utf16Offset(forByte: Int(byteOffset)) != nil
        else {
            return .offsetInvalid
        }
        return .exactContent
    }
}

package enum BookmarkEligibility: Equatable, Sendable {
    case eligible
    case unavailable(Reason)

    package enum Reason: Error, Equatable, Sendable {
        case empty
        case readingSet
        case dependency
        case unanalyzed
        case comparison
        case miniReader
        case readerNotReady
        case noSelection
        case capturedSourceMismatch

        package var accessibilityHelp: String {
            switch self {
            case .empty: localized("model.bookmark.empty")
            case .readingSet: localized("model.bookmark.readingSet")
            case .dependency: localized("model.bookmark.dependency")
            case .unanalyzed: localized("model.bookmark.unanalyzed")
            case .comparison: localized("model.bookmark.compare")
            case .miniReader: localized("model.bookmark.mini")
            case .readerNotReady: localized("model.bookmark.notReady")
            case .noSelection: localized("model.bookmark.selection")
            case .capturedSourceMismatch: localized("model.bookmark.mismatch")
            }
        }
    }

    package var accessibilityHelp: String? {
        guard case let .unavailable(reason) = self else { return nil }
        return reason.accessibilityHelp
    }
}

package enum BookmarkToggleResult: Equatable, Sendable {
    case added
    case deleted
    case confirmationRequired(UUID)
    case rejected
}

package enum BookmarkReanchorResult: Equatable, Sendable {
    case updated
    case unchanged
    case conflict(UUID)
    case unsupportedSnapshot
    case rejected
}

@MainActor
@Observable
package final class BookmarkModel {
    package struct AttemptMessage: Equatable, Sendable {
        package let id: UUID
        package let message: String
    }

    package private(set) var lastAttemptMessage: AttemptMessage?
    package var records: [BookmarkRecord] { sharedStore.records }
    package var storageError: BookmarkStoreError? { sharedStore.storageError }
    package var loadFailed: Bool { sharedStore.loadFailed }
    package var rescueBytes: Data? { sharedStore.rescueBytes }
    package var isDirty: Bool { sharedStore.isDirty }

    /// Why bookmarks could not be read or saved, for the panel and the command.
    package var storageMessage: String? {
        guard let storageError else { return nil }
        if loadFailed { return localized("model.bookmark.readFailure") }
        return switch storageError {
        case .tooManyRecords:
            localizedFormat("model.bookmark.full", Int64(BookmarkStore.maximumRecordCount))
        default: localized("model.bookmark.saveFailure")
        }
    }

    /// Fired when the shared records changed (any window, including this
    /// one) so owning surfaces re-render (§8.1).
    package var onSharedRecordsChanged: (@MainActor () -> Void)?

    package private(set) var workspaceGeneration: UInt64 = 0
    package private(set) var bookmarkAttemptGeneration: UInt64 = 0
    @ObservationIgnored private var bookmarkJumpTask: Task<Void, Never>?
    @ObservationIgnored private var activeAttempt: (
        id: UUID,
        generation: UInt64,
        workspaceGeneration: UInt64
    )?
    @ObservationIgnored private let sharedStore: SharedBookmarkStore

    package convenience init(store: BookmarkStore? = nil) {
        self.init(sharedStore: SharedBookmarkStore(store: store))
    }

    package init(sharedStore: SharedBookmarkStore) {
        self.sharedStore = sharedStore
        // Weak, so a deallocated window's entry is inert without removal.
        sharedStore.addObserver { [weak self] in self?.onSharedRecordsChanged?() }
    }

    package func filteredRecords(projectPath: String, query: String = "") -> [BookmarkRecord] {
        let projectPath = URL(fileURLWithPath: projectPath).standardizedFileURL.path
        return records.filter { record in
            guard record.projectPath == projectPath else { return false }
            guard !query.isEmpty else { return true }
            return [title(for: record), record.path, record.note]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    package func title(for record: BookmarkRecord) -> String {
        record.symbolName ?? "\(record.path):\(record.line)"
    }

    package func statusCounts(
        projectPath: String,
        status: (BookmarkRecord) -> BookmarkStatus
    ) -> [BookmarkStatus: Int] {
        var counts: [BookmarkStatus: Int] = [:]
        for record in filteredRecords(projectPath: projectPath) {
            counts[status(record), default: 0] += 1
        }
        return counts
    }

    package func markdown(
        projectPath: String,
        status: (BookmarkRecord) -> BookmarkStatus
    ) -> String {
        filteredRecords(projectPath: projectPath).map { record in
            var lines = [
                "## \(markdownEscape(title(for: record)))",
                localizedFormat("model.bookmark.export.path", markdownEscape(record.path)),
                localizedFormat("model.bookmark.export.snapshot", markdownEscape(snapshotText(record))),
                localizedFormat("model.bookmark.export.line", record.line),
                localizedFormat("model.bookmark.export.status", status(record).displayText),
            ]
            if !record.note.isEmpty {
                lines.append(localized("model.bookmark.export.note"))
                lines.append(markdownEscape(record.note))
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private func snapshotText(_ record: BookmarkRecord) -> String {
        switch record.snapshot {
        case .worktree: localized("model.bookmark.worktree")
        case let .commit(fullOID): localizedFormat("model.bookmark.saved", fullOID)
        }
    }

    private func markdownEscape(_ text: String) -> String {
        text.map { ##"\`*_[]#>|{}()+-.!"##.contains($0) ? "\\\($0)" : String($0) }.joined()
    }

    package func attemptMessage(for id: UUID) -> String? {
        lastAttemptMessage?.id == id ? lastAttemptMessage?.message : nil
    }

    package func lineTarget(
        in document: ReaderDocument,
        requestedLine: UInt32
    ) -> (line: UInt32, byteOffset: UInt32)? {
        guard !document.lineTable.lineStarts.isEmpty else { return nil }
        let last = UInt32(document.lineTable.lineStarts.count)
        let line = min(max(requestedLine, 1), last)
        return (line, document.lineTable.lineStarts[Int(line - 1)])
    }

    package func reanchorWorktree(
        id: UUID,
        document: ReaderDocument,
        line: UInt32,
        updatedAt: Date = .now
    ) -> BookmarkReanchorResult {
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            return .unsupportedSnapshot
        }
        let existing = records[index]
        guard existing.snapshot == .worktree,
              let target = lineTarget(in: document, requestedLine: line)
        else { return .unsupportedSnapshot }
        let facet = BookmarkRecord.symbol(in: document, line: target.line)
        var replacement = existing
        replacement.contentID = document.contentID
        replacement.byteOffset = target.byteOffset
        replacement.line = target.line
        replacement.symbolName = facet?.name
        replacement.symbolKind = facet?.kind.rawValue
        replacement.context = BookmarkRecord.context(in: document, line: target.line)
        replacement.updatedAt = updatedAt
        if replacement.toggleKey == existing.toggleKey { return .unchanged }
        if let conflict = conflict(with: replacement) { return .conflict(conflict.id) }
        var candidate = records
        candidate[index] = replacement
        guard sharedStore.commit(candidate) else { return .rejected }
        clearAttempt(for: id)
        return .updated
    }

    private func conflict(with record: BookmarkRecord) -> BookmarkRecord? {
        records.first { $0.id != record.id && $0.toggleKey == record.toggleKey }
    }

    private func edit(_ id: UUID, _ change: (inout BookmarkRecord) -> Void) -> Bool {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return false }
        var candidate = records
        change(&candidate[index])
        return sharedStore.commit(candidate)
    }

    @discardableResult
    package func update(_ record: BookmarkRecord) -> Bool {
        conflict(with: record) == nil && edit(record.id) { $0 = record }
    }

    @discardableResult
    package func updateNote(id: UUID, text: String) -> Bool { edit(id) { $0.note = text } }

    @discardableResult
    package func finalizeNote(id: UUID, updatedAt: Date = .now) -> Bool { edit(id) { $0.updatedAt = updatedAt } }

    package func toggle(_ record: BookmarkRecord) -> BookmarkToggleResult {
        guard let existing = records.first(where: { $0.toggleKey == record.toggleKey }) else {
            return sharedStore.commit(records + [record]) ? .added : .rejected
        }
        guard existing.note.isEmpty else { return .confirmationRequired(existing.id) }
        return delete(id: existing.id) ? .deleted : .rejected
    }

    @discardableResult
    package func delete(id: UUID) -> Bool {
        guard records.contains(where: { $0.id == id }),
              sharedStore.commit(records.filter { $0.id != id })
        else { return false }
        clearAttempt(for: id)
        return true
    }

    @discardableResult
    package func importBookmarks(_ merged: [BookmarkRecord]) -> Bool {
        (merged == records || sharedStore.commit(merged)) && !isDirty
    }

    package func workspaceDidChange(to generation: UInt64) {
        workspaceGeneration = generation
        clearAttempt()
    }

    package func beginAttempt(
        for record: BookmarkRecord,
        workspaceGeneration: UInt64,
        evaluate: @escaping @Sendable () async -> BookmarkStatus
    ) {
        beginStrictJump(for: record, workspaceGeneration: workspaceGeneration) { _ in
            (await evaluate()).attemptMessage
        }
    }

    package func beginAttempt(
        for record: BookmarkRecord,
        workspaceGeneration: UInt64,
        message: String
    ) {
        beginStrictJump(for: record, workspaceGeneration: workspaceGeneration) { _ in message }
    }

    package func clearAttempt(for id: UUID? = nil) {
        guard id == nil || activeAttempt?.id == id || lastAttemptMessage?.id == id else {
            return
        }
        bookmarkJumpTask?.cancel()
        bookmarkJumpTask = nil
        activeAttempt = nil
        bookmarkAttemptGeneration &+= 1
        lastAttemptMessage = nil
    }

    package func beginStrictJump(
        for record: BookmarkRecord,
        workspaceGeneration: UInt64,
        perform: @escaping @MainActor @Sendable (UInt64) async -> String?
    ) {
        bookmarkJumpTask?.cancel()
        bookmarkAttemptGeneration &+= 1
        let attemptGeneration = bookmarkAttemptGeneration
        activeAttempt = (record.id, attemptGeneration, workspaceGeneration)
        lastAttemptMessage = nil
        bookmarkJumpTask = Task { [weak self] in
            let message = await perform(attemptGeneration)
            guard !Task.isCancelled,
                  let self,
                  let active = self.activeAttempt,
                  active.id == record.id,
                  active.generation == attemptGeneration
            else { return }
            if let message {
                self.lastAttemptMessage = AttemptMessage(id: record.id, message: message)
            }
            self.bookmarkJumpTask = nil
            self.activeAttempt = nil
        }
    }

    package func advanceWorkspace(
        to workspaceGeneration: UInt64,
        attemptGeneration: UInt64
    ) -> Bool {
        guard activeAttempt?.generation == attemptGeneration else { return false }
        self.workspaceGeneration = workspaceGeneration
        activeAttempt?.workspaceGeneration = workspaceGeneration
        return true
    }

    package func isCurrentJump(
        _ attemptGeneration: UInt64,
        workspaceGeneration: UInt64
    ) -> Bool {
        !Task.isCancelled
            && self.workspaceGeneration == workspaceGeneration
            && activeAttempt?.generation == attemptGeneration
            && activeAttempt?.workspaceGeneration == workspaceGeneration
    }
}

extension BookmarkRecord {
    // Keep the selected line in the middle even at either edge of a file.
    private static func excerpt(in document: ReaderDocument, index: Int) -> String {
        let starts = document.lineTable.lineStarts
        guard starts.indices.contains(index) else { return "" }
        let start = Int(starts[index])
        let end = index + 1 < starts.count ? Int(starts[index + 1]) : document.bytes.count
        return String(decoding: document.bytes[start..<min(end, start + 160)], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    package static func context(in document: ReaderDocument, line: UInt32) -> [String] {
        (Int(line) - 2 ... Int(line)).map { excerpt(in: document, index: $0) }
    }

    package static func symbol(in document: ReaderDocument, line: UInt32) -> OutlineFacet? {
        var offset = Int(document.lineTable.lineStarts[Int(line - 1)])
        while offset < document.bytes.count && (document.bytes[offset] == 32 || document.bytes[offset] == 9) {
            offset += 1
        }
        return document.outlineFacets.filter { $0.range.contains(UInt32(offset)) }
            .min { $0.range.length < $1.range.length }
    }

    package func candidateLines(in document: ReaderDocument) -> [UInt32] {
        guard snapshot == .worktree else { return [] }
        let starts = document.lineTable.lineStarts
        let symbols = document.outlineFacets.filter {
            $0.name == symbolName && (symbolKind == nil || $0.kind.rawValue == symbolKind)
        }
        var scores: [UInt32: Int] = [:]
        for facet in symbols {
            if let declaration = document.lineTable.lineColumn(at: facet.nameRange.lowerBound)?.line {
                scores[declaration] = 1
            }
        }
        if let context, context.count == 3 {
            for index in starts.indices {
                guard Self.excerpt(in: document, index: index) == context[1] else { continue }
                let neighbors = [-1, 1].filter { delta in
                    !context[delta + 1].isEmpty &&
                        Self.excerpt(in: document, index: index + delta) == context[delta + 1]
                }.count
                guard neighbors > 0 || !context[1].isEmpty else { continue }
                let line = UInt32(index + 1)
                let inSymbol = scores[line] != nil || symbols.contains { $0.range.contains(starts[index]) }
                // A changed or deleted function must not leave a lone brace as evidence.
                guard inSymbol || neighbors > 0 || (symbolName == nil && context[1].count >= 4) else { continue }
                scores[line] = 2 + neighbors + (inSymbol ? 3 : 0)
            }
        }
        return scores.keys.sorted { a, b in
            let lhs = scores[a, default: 0], rhs = scores[b, default: 0]
            return lhs == rhs ? a < b : lhs > rhs
        }
    }
}
