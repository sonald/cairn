import CodeInsightCore
import CodeInsightGit
import CodeInsightReaderCore
import Foundation
import Observation

@MainActor
@Observable
public final class CompareModel {
    public private(set) var rightRevision: String?
    public private(set) var rightSnapshotID: SnapshotID?
    public private(set) var rightBytes: [UInt8]?
    public private(set) var diff: DiffCore.Result?
    public private(set) var functionChanges: [DiffCore.FunctionChange] = []
    public private(set) var selectedHunkIndex: Int?
    public private(set) var isLoading = false
    public private(set) var errorMessage: String?
    @ObservationIgnored public private(set) var rightSource: DocumentLoader.ContentSource?

    @ObservationIgnored private var root: URL?
    @ObservationIgnored private var rightSnapshot: (any Snapshot)?
    @ObservationIgnored private var diffTask: Task<Void, Never>?
    @ObservationIgnored private var snapshotGeneration: UInt64 = 0
    @ObservationIgnored private var diffGeneration: UInt64 = 0
    @ObservationIgnored private var diffLanguageMode: LanguageMode?

    public init() {}

    public var currentHunk: DiffCore.Hunk? {
        guard let selectedHunkIndex,
              let diff,
              diff.hunks.indices.contains(selectedHunkIndex)
        else { return nil }
        return diff.hunks[selectedHunkIndex]
    }

    @discardableResult
    package func beginLoading(revision: String) -> UInt64 {
        clear()
        rightRevision = revision
        isLoading = true
        return snapshotGeneration
    }

    @discardableResult
    func install(
        snapshot: any Snapshot,
        root: URL,
        revision: String,
        generation expectedGeneration: UInt64
    ) -> Bool {
        guard snapshotGeneration == expectedGeneration, rightRevision == revision else {
            return false
        }
        self.root = root
        rightSnapshot = snapshot
        rightSnapshotID = snapshot.snapshotID
        rightSource = { file in
            guard let path = Self.relativePath(of: file, under: root) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            do {
                return try snapshot.readBytes(path: path)
            } catch GitError.missingPath {
                throw CocoaError(.fileReadNoSuchFile)
            }
        }
        isLoading = false
        errorMessage = nil
        return true
    }

    func update(
        file: URL?,
        leftSource: DocumentLoader.ContentSource?,
        languageMode: LanguageMode?
    ) {
        diffTask?.cancel()
        diffGeneration &+= 1
        let updateGeneration = diffGeneration
        diffLanguageMode = languageMode
        diff = nil
        functionChanges = []
        selectedHunkIndex = nil
        rightBytes = nil
        // Until the right snapshot installs, loading and failure are its own.
        guard let rightSource else { return }
        isLoading = false
        errorMessage = nil
        guard let file, let languageMode else { return }

        do {
            let left = try (leftSource ?? Self.readFile)(file)
            let right: [UInt8]
            do {
                right = try rightSource(file)
            } catch {
                // A moved file can be absent entirely in the other revision.
                // Never turn a failed read of an existing blob into a deletion.
                guard let root, let path = Self.relativePath(of: file, under: root),
                      let rightSnapshot, !rightSnapshot.listFiles().contains(where: { $0.path == path })
                else { throw error }
                right = []
            }
            rightBytes = right
            isLoading = true
            diffTask = Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated) { () -> (
                    diff: DiffCore.Result?,
                    functionChanges: [DiffCore.FunctionChange],
                    errorMessage: String?
                ) in
                    let core = DiffCore()
                    do {
                        return try (
                            core.compare(
                                left: left,
                                right: right,
                                languageMode: languageMode
                            ),
                            core.functionChanges(
                                left: left,
                                right: right,
                                languageMode: languageMode
                            ),
                            nil
                        )
                    } catch {
                        return (nil, [], error.localizedDescription)
                    }
                }.value
                guard let self,
                      !Task.isCancelled,
                      diffGeneration == updateGeneration,
                      diffLanguageMode == languageMode
                else { return }
                diff = result.diff
                functionChanges = result.functionChanges
                errorMessage = result.errorMessage
                isLoading = false
            }
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    package struct Candidate: Sendable {
        package let path: String
        package let line: Int
        package let name: String
        package let excerpt: String
        package let sameSignature: Bool
        package let sameBody: Bool
    }

    /// Scan only on request. Keep the file diff intact and discard results
    /// if navigation or a revision switch invalidated the original chip.
    package func candidates(for change: DiffCore.FunctionChange) async
        -> (matches: [Candidate], partial: Bool)?
    {
        guard let snapshot = rightSnapshot, let mode = diffLanguageMode,
              change.kind == .removed, functionChanges.contains(change)
        else { return nil }
        let generation = diffGeneration
        let work = Task.detached(priority: .userInitiated) {
            var matches: [Candidate] = []
            var partial = false
            let core = DiffCore()
            for file in snapshot.listFiles() where file.fileMode == .regular {
                if Task.isCancelled { break }
                let language: LanguageMode
                if mode.language == .javascript {
                    guard ["js", "jsx", "mjs", "cjs"].contains((file.path as NSString).pathExtension)
                    else { continue }
                    language = mode
                } else {
                    guard let classified = LanguageMode.classify(path: file.path, language: mode.language)
                    else { continue }
                    language = classified
                }
                do {
                    guard try snapshot.fileSize(path: file.path) <= 2 * 1024 * 1024 else {
                        partial = true
                        continue
                    }
                    let bytes = try snapshot.readBytes(path: file.path)
                    for hit in try core.candidates(for: change, in: bytes, languageMode: language) {
                        guard let range = hit.rightRange else { continue }
                        guard matches.count < 50 else { return (matches, true) }
                        let start = Int(range.lowerBound)
                        let end = min(Int(range.upperBound), start + 4096)
                        let excerpt = String(decoding: bytes[start..<end], as: UTF8.self)
                        matches.append(Candidate(
                            path: file.path,
                            line: 1 + bytes[..<start].count(where: { $0 == 10 }),
                            name: hit.displayName,
                            excerpt: excerpt + (end < Int(range.upperBound) ? "…" : ""),
                            sameSignature: hit.signatureFingerprint != nil
                                && hit.signatureFingerprint == change.signatureFingerprint,
                            sameBody: hit.bodyFingerprint != nil && hit.bodyFingerprint == change.bodyFingerprint
                        ))
                    }
                } catch {
                    partial = true
                }
            }
            return (matches, partial)
        }
        let result = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard generation == diffGeneration, !Task.isCancelled else { return nil }
        return result
    }

    func fail(generation expectedGeneration: UInt64, error: any Error) {
        guard snapshotGeneration == expectedGeneration else { return }
        isLoading = false
        errorMessage = error.localizedDescription
    }

    public func selectNextHunk() -> DiffCore.Hunk? {
        selectHunk(delta: 1)
    }

    public func selectPreviousHunk() -> DiffCore.Hunk? {
        selectHunk(delta: -1)
    }

    public func clear() {
        diffTask?.cancel()
        diffTask = nil
        snapshotGeneration &+= 1
        diffGeneration &+= 1
        diffLanguageMode = nil
        rightRevision = nil
        rightSnapshotID = nil
        rightBytes = nil
        diff = nil
        functionChanges = []
        selectedHunkIndex = nil
        isLoading = false
        errorMessage = nil
        rightSource = nil
        root = nil
        rightSnapshot = nil
    }

    private func selectHunk(delta: Int) -> DiffCore.Hunk? {
        guard let diff, !diff.hunks.isEmpty else { return nil }
        let current = selectedHunkIndex ?? (delta > 0 ? -1 : 0)
        selectedHunkIndex = (current + delta + diff.hunks.count) % diff.hunks.count
        return currentHunk
    }

    nonisolated private static func relativePath(
        of file: URL,
        under root: URL
    ) -> String? {
        let root = root.standardizedFileURL
        let file = file.standardizedFileURL
        guard file.pathComponents.starts(with: root.pathComponents),
              file.pathComponents.count > root.pathComponents.count
        else { return nil }
        return file.pathComponents.dropFirst(root.pathComponents.count)
            .joined(separator: "/")
    }

    nonisolated private static func readFile(_ file: URL) throws -> [UInt8] {
        Array(try Data(contentsOf: file, options: .mappedIfSafe))
    }
}
