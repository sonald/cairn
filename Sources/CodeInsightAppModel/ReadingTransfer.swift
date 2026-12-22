import CodeInsightCore
import Foundation

extension BookmarkRecord {
    // Imported line-only coordinates are resolved only after checking the source digest.
    func resolvedOffset(in bytes: [UInt8]) -> UInt32? {
        byteOffset == .max ? LineTable(bytes: bytes).byteOffset(line: line, column: 1) : byteOffset
    }
}

extension AppModel {
    package func readingTransfer(for root: URL) -> ReadingTransfer {
        let bookmarks = bookmarkModel.filteredRecords(projectPath: root.path).map { mark in
            let revision: String? = switch mark.snapshot {
            case .worktree: nil
            case .commit(let oid): oid
            }
            return ReadingTransfer.Bookmark(
                id: mark.id, path: mark.path, revision: revision, line: Int(mark.line),
                byteOffset: mark.byteOffset == .max ? -1 : Int(mark.byteOffset),
                contentID: mark.contentID == Self.unverifiedTransferID ? nil : mark.contentID.transferHex, note: mark.note, symbol: mark.symbolName,
                kind: mark.symbolKind, context: mark.context
            )
        }
        let collections = tabStrip.tabs.compactMap { tab -> ReadingTransfer.Collection? in
            guard case let .readingSet(title, excerpts) = tab.content else { return nil }
            let items = excerpts.compactMap { source -> ReadingTransfer.Item? in
                guard source.sourceKind != .dependencyCaptured else { return nil }
                let lineOnly = source.partialLine && source.byteRange.lowerBound == 0
                    && source.role.isEmpty && source.symbol.isEmpty
                return .init(
                    path: source.path, revision: source.revision, line: Int(source.line),
                    byteOffset: lineOnly ? -1 : Int(source.byteRange.lowerBound),
                    contentID: source.contentID == Self.unverifiedTransferID ? nil : source.contentID.transferHex,
                    sourceText: source.sourceText, symbol: lineOnly ? nil : source.symbol, isAnswer: source.sourceKind == .aiAnswer,
                    firstLine: Int(source.firstLine), column: lineOnly ? nil : Int(source.column), role: lineOnly ? nil : source.role
                )
            }
            return .init(id: tab.collectionID ?? UUID(), title: title, items: items, note: tab.collectionNote ?? "")
        }
        return ReadingTransfer(project: root.lastPathComponent, bookmarks: bookmarks, collections: collections)
    }

    package func mergeReading(_ transfer: ReadingTransfer, into root: URL) throws {
        guard root == projectRoot else { throw CocoaError(.fileReadNoSuchFile) }
        var known = bookmarkModel.records
        for mark in transfer.bookmarks {
            let record = BookmarkRecord(
                id: mark.id, projectPath: root.standardizedFileURL.path,
                snapshot: mark.revision.map { .commit(fullOID: $0) } ?? .worktree, path: mark.path,
                contentID: ContentID(transferHex: mark.contentID) ?? Self.unverifiedTransferID,
                byteOffset: UInt32(exactly: mark.byteOffset) ?? .max, line: UInt32(mark.line),
                symbolName: mark.symbol, symbolKind: mark.kind, context: mark.context,
                note: mark.note, updatedAt: .now
            )
            if let index = known.firstIndex(where: {
                $0.toggleKey == record.toggleKey ||
                    ($0.projectPath == record.projectPath && $0.path == record.path &&
                     $0.snapshot == record.snapshot && $0.line == record.line && $0.contentID == record.contentID &&
                     ($0.byteOffset == .max || record.byteOffset == .max))
            }) {
                let old = known[index]
                let divider = "\n\n——\n\n"
                var notes = old.note.components(separatedBy: divider).filter { !$0.isEmpty }
                for text in mark.note.components(separatedBy: divider) where !text.isEmpty && !notes.contains(text) {
                    notes.append(text)
                }
                let merged = notes.joined(separator: divider)
                guard merged != old.note, !mark.note.isEmpty else { continue }
                guard merged.utf8.count <= BookmarkStore.maximumNoteBytes else { throw CocoaError(.fileReadTooLarge) }
                known[index] = BookmarkRecord(
                    id: old.id, projectPath: old.projectPath, snapshot: old.snapshot, path: old.path,
                    contentID: old.contentID, byteOffset: old.byteOffset, line: old.line,
                    symbolName: old.symbolName, symbolKind: old.symbolKind, context: old.context,
                    note: merged, updatedAt: .now
                )
            } else if !known.contains(where: { $0.id == record.id }) {
                known.append(record)
            }
            guard known.count <= BookmarkStore.maximumRecordCount else { throw CocoaError(.fileWriteOutOfSpace) }
        }
        let local = readingTransfer(for: root)
        var existing = local.collections
        var imports: [(ReadingTransfer.Collection, [ReadingSetExcerpt])] = []
        for collection in transfer.collections {
            let excerpts = try collection.items.map { try Self.importedExcerpt($0) }
            guard !existing.contains(where: { old in
                old.title == collection.title && old.note == collection.note &&
                old.items.count == collection.items.count &&
                zip(old.items, collection.items).allSatisfy { a, b in
                    a.path == b.path && a.revision == b.revision && a.line == b.line &&
                    a.sourceText == b.sourceText && a.isAnswer == b.isAnswer &&
                    (a.symbol ?? "") == (b.symbol ?? "") && (a.contentID == b.contentID || b.contentID == nil)
                }
            }) else { continue }
            existing.append(collection)
            imports.append((collection, excerpts))
        }
        // Reject the whole batch instead of evicting an existing tab to make space.
        guard imports.isEmpty || (tabStrip.tabs.count + imports.count <= tabStrip.maximumCount
                  && tabStrip.readingSetCount + imports.count <= tabStrip.maximumReadingSetCount),
              known.count <= BookmarkStore.maximumRecordCount else { throw CocoaError(.fileWriteOutOfSpace) }
        guard bookmarkModel.importBookmarks(known) else { throw CocoaError(.fileWriteUnknown) }
        var ids = Set(local.collections.map(\.id))
        for (collection, excerpts) in imports {
            openReadingSet(title: collection.title, excerpts: excerpts,
                           collectionID: ids.insert(collection.id).inserted ? collection.id : UUID(),
                           collectionNote: collection.note.isEmpty ? nil : collection.note)
        }
    }

    // Legacy mobile notes can lack a digest. Keep them readable but never presume a match.
    private static let unverifiedTransferID = ContentID(algorithm: 1, bytes: Array(repeating: 0, count: 32))

    private static func importedExcerpt(_ item: ReadingTransfer.Item) throws -> ReadingSetExcerpt {
        if item.isAnswer {
            guard let answer = ReadingSetExcerpt.aiAnswer(
                question: item.symbol ?? "", answer: item.sourceText, capturedAt: .now
            ) else { throw CocoaError(.fileReadCorruptFile) }
            return answer
        }
        let start = UInt32(max(item.byteOffset, 0))
        return ReadingSetExcerpt(
            role: item.role ?? "", symbol: item.symbol ?? "", path: item.path, line: UInt32(item.line),
            column: UInt32(item.column ?? 1), firstLine: UInt32(item.firstLine ?? item.line),
            byteRange: ByteRange(lowerBound: start, upperBound: start + UInt32(item.sourceText.utf8.count)),
            sourceText: item.sourceText, contentID: ContentID(transferHex: item.contentID) ?? unverifiedTransferID,
            revision: item.revision, capturedAt: .now,
            sourceKind: item.revision == nil ? .worktreeCaptured : .projectCommit,
            inspector: .manual(capturedAt: .now), partialLine: item.byteOffset < 0
        )
    }
}
