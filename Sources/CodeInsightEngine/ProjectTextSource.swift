import CodeInsightCore
import CodeInsightGit
import Foundation

/// The whole captured tree, independent of language units. Keep only metadata
/// between reads so a search does not load a second copy of the project.
package final class ProjectTextSource: SnapshotContentSource {
    package let manifest: SnapshotManifest
    private let snapshot: any Snapshot
    private let paths = Interner<PathID>()
    private let representatives: [ContentID: String]
    package var searchProjectExcludedPathCount: Int? { manifest.ruleExcludedPathCount }

    /// `excluding`: paths another source already searches.
    package init(snapshot: any Snapshot, excluding: Set<String> = []) async throws {
        self.snapshot = snapshot
        var files: [FileOccurrence] = []
        var representatives: [ContentID: String] = [:]
        for item in snapshot.listFiles() where item.fileMode.isRegularFile && !excluding.contains(item.path) {
            try Task.checkCancellation()
            let size = (try? snapshot.fileSize(path: item.path)) ?? UInt64.max
            files.append(FileOccurrence(
                occurrenceID: FileOccurrenceID(rawValue: UInt32(files.count)),
                pathID: paths.intern(item.path), contentID: item.contentID,
                detectedLanguage: nil, sourceKind: snapshot.sourceKind,
                fileMode: item.fileMode, size: size
            ))
            // Report oversize and unreadable files through normal truncation.
            if size <= 16 * 1024 * 1024 {
                representatives[item.contentID] = item.path
            }
        }
        self.representatives = representatives
        manifest = SnapshotManifest(snapshotID: snapshot.snapshotID, files: files,
            ruleExcludedPathCount: snapshot.ruleExcludedPaths.count, nonSourcePathCount: 0)
    }

    package func path(for pathID: PathID) -> String? { paths.resolve(pathID) }

    package func bytes(for contentID: ContentID) -> [UInt8]? {
        guard !Task.isCancelled, let path = representatives[contentID] else { return nil }
        #if os(macOS)
        let cached = (snapshot as? RemoteSnapshot)?.capturedBytes(path: path)
        #else
        let cached: [UInt8]? = nil
        #endif
        guard let bytes = cached ?? (try? snapshot.readBytes(path: path)) else { return nil }
        // Binary data is outside the text corpus, unlike a failed read.
        guard !bytes.contains(0), String(bytes: bytes, encoding: .utf8) != nil else { return [] }
        return bytes
    }
}
