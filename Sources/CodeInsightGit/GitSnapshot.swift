import CLibGit2
import CodeInsightCore
import Foundation

public struct GitOID: Hashable, Sendable, CustomStringConvertible {
    public let hex: String

    public init(hex: String) {
        self.hex = hex
    }

    public var description: String { hex }
}

public enum GitObjectFormat: String, Hashable, Sendable, Codable {
    case sha1
    case sha256
}

public enum GitError: Error, LocalizedError {
    case git(operation: String, code: Int32, message: String)
    case missingPath(String)
    /// A worktree file is gone or no longer has the content it was
    /// captured with.
    case changedSinceCapture(String)
    case notAWorktree(String)
    case unsupportedObjectFormat(Int32)

    public var errorDescription: String? {
        switch self {
        case let .git(operation, code, message):
            return "\(operation) failed (\(code)): \(message)"
        case let .missingPath(path):
            return "snapshot path not found: \(path)"
        case let .changedSinceCapture(path):
            return "file changed since capture: \(path)"
        case let .notAWorktree(path):
            return "repository has no worktree: \(path)"
        case let .unsupportedObjectFormat(rawValue):
            return "unsupported Git object format: \(rawValue)"
        }
    }
}

public protocol Snapshot: Sendable {
    var snapshotID: SnapshotID { get }
    var objectFormat: GitObjectFormat { get }
    var sourceKind: SourceKind { get }
    var projectRootName: String { get }

    func listFiles() -> [(path: String, contentID: ContentID, fileMode: FileMode)]
    func readBytes(path: String) throws -> [UInt8]
    /// The file's byte count, without reading it where the snapshot knows it.
    func fileSize(path: String) throws -> UInt64

    var configurationPaths: [String] { get }
    /// Paths the project's own exclusion rules removed: the topmost excluded
    /// directory or file of each pruned branch, sorted. Built-in skips are
    /// not listed.
    var ruleExcludedPaths: [String] { get }
    /// Worktree files that could not be read and were left out, sorted.
    var unreadablePaths: [String] { get }
    /// Supported languages with at least one source file in this snapshot,
    /// sorted by `rawValue`.
    var languages: [LanguageID] { get }
}

public extension Snapshot {
    var projectRootName: String { "." }
    var configurationPaths: [String] { [] }
    var ruleExcludedPaths: [String] { [] }
    var unreadablePaths: [String] { [] }
    var languages: [LanguageID] { detectedLanguages(in: listFiles()) }
    func fileSize(path: String) throws -> UInt64 { UInt64(try readBytes(path: path).count) }
}

/// What a file's bytes say about it, kept after the bytes are dropped.
package struct FileFacts: Sendable {
    package let contentID: ContentID
    package let size: UInt64
    package var fileMode = FileMode.regular

    package init(contentID: ContentID, size: UInt64, fileMode: FileMode) {
        self.contentID = contentID
        self.size = size
        self.fileMode = fileMode
    }

    package init(_ bytes: [UInt8]) {
        self.init(contentID: .sha256(of: bytes), size: UInt64(bytes.count), fileMode: .holding(bytes))
    }
}

package extension FileMode {
    /// The mode of a file on disk whose bytes start with `prefix`.
    static func holding(_ prefix: some Sequence<UInt8>) -> FileMode {
        prefix.starts(with: lfsPointerPrefix) ? .lfsPointer : .regular
    }
}

package let lfsPointerPrefix = Array("version https://git-lfs.github.com/spec".utf8)

/// A capture's files by relative path. `Stamp` is what finds the same version
/// of a file again, such as its Git object ID.
package struct FileManifest<Stamp: Sendable>: Sendable {
    package var files: [String: (facts: FileFacts, stamp: Stamp)] = [:]

    package init() {}

    package func list() -> [(path: String, contentID: ContentID, fileMode: FileMode)] {
        files.map { ($0.key, $0.value.facts.contentID, $0.value.facts.fileMode) }.sorted { $0.0 < $1.0 }
    }

    package func file(at path: String) throws -> (facts: FileFacts, stamp: Stamp) {
        guard let file = files[path] else { throw GitError.missingPath(path) }
        return file
    }

    package var configurationPaths: [String] {
        files.filter { $0.value.facts.fileMode.isRegularFile && configurationLanguage(for: fileName(of: $0.key)) != nil }
            .keys.sorted()
    }

    /// Symlinks and gitlinks are not sources: the worktree walk never captures
    /// them, so a commit must not count them either.
    package var languages: [LanguageID] { detectedLanguages(in: list()) }
}

package func detectedLanguages(
    in files: [(path: String, contentID: ContentID, fileMode: FileMode)]
) -> [LanguageID] {
    let found = Set(files.lazy.filter(\.fileMode.isRegularFile).compactMap { LanguageMode.classify(path: $0.path)?.language })
    return LanguageMode.supported.filter(found.contains)
}

/// Every use of `raw` goes through `LibGit2Executor`, so a snapshot may
/// keep the repository open and read from it on any thread.
public final class GitRepository: @unchecked Sendable {
    let raw: OpaquePointer

    public let objectFormat: GitObjectFormat

    public init(url: URL) throws {
        (raw, objectFormat) = try LibGit2Executor.sync {
            let repository = try LibGit2.open(url)
            switch codeinsight_repository_oid_type(repository) {
            case codeinsight_oid_sha1(): return (repository, .sha1)
            case codeinsight_oid_sha256(): return (repository, .sha256)
            case let oidType:
                git_repository_free(repository)
                throw GitError.unsupportedObjectFormat(oidType)
            }
        }
    }

    deinit {
        let raw = raw
        try? LibGit2Executor.sync { git_repository_free(raw) }
    }

    /// Identifies this repository's object store for blob reuse: object IDs
    /// are only shared between captures of the same repository.
    var reuseKey: String { "\(objectFormat.rawValue):\(LibGit2.string(git_repository_path(raw)))" }

    func readBlob(oid: git_oid) throws -> [UInt8] {
        try LibGit2Executor.sync { try LibGit2.blob(oid, in: raw) }
    }
}

public final class CommitSnapshot: Snapshot, Sendable {
    /// A manifest, not the content: each file's bytes are read from the
    /// object database by object ID when asked for.
    private let manifest: FileManifest<git_oid>
    private let repository: GitRepository
    /// Blobs whose content ID was already known from an earlier capture of
    /// the same repository, so they were not read; diagnostic.
    package let reusedBlobCount: Int
    /// As in a worktree walk, the topmost directory a rule excludes stands
    /// for everything below it, so the count means the same in both.
    public let ruleExcludedPaths: [String]

    public let snapshotID = SnapshotID(rawValue: UUID())
    public let objectFormat: GitObjectFormat
    public let sourceKind: SourceKind = .tracked
    public let revision: String
    public let commitOID: GitOID
    public let projectRootName: String
    public let configurationPaths: [String]
    public let languages: [LanguageID]

    /// Built-in skipped directories never hide tracked files here; only the
    /// user's rules do, and excluded blobs are never read. A blob seen by an
    /// earlier capture of this repository in this process is not read again:
    /// an object ID names one content, so its content ID is the same. A new
    /// blob is read and hashed once, and its bytes are dropped.
    public init(
        repositoryURL: URL,
        revision: String = "HEAD",
        pathRules: ProjectPathRules = ProjectPathRules()
    ) throws {
        let repository = try GitRepository(url: repositoryURL)
        // The tree walk holds the serial libgit2 queue once; each blob read
        // below takes it on its own, so other readers interleave.
        let (entries, commitOID) = try LibGit2Executor.sync {
            let commit = try LibGit2.commit(revision, in: repository.raw)
            defer { git_commit_free(commit) }
            return (try LibGit2.files(of: commit), oidString(git_commit_id(commit)))
        }

        let reuseKey = repository.reuseKey
        var known = knownBlobs.facts(for: reuseKey)
        var learned: [GitOID: FileFacts] = [:]
        var manifest = FileManifest<git_oid>()
        var reused = 0
        var excluded = Set<String>()
        var excludedDirectory: [String: Bool] = [:]
        // As in the worktree walk, a file under an excluded directory
        // stays out even if a `!` rule matches the file itself.
        func exclusion(of path: String) -> String? {
            var directory = ""
            for component in path.split(separator: "/").dropLast() {
                directory += directory.isEmpty ? String(component) : "/" + component
                let verdict = excludedDirectory[directory] ?? pathRules.verdict(
                    for: directory, isDirectory: true, appliesDefaults: false
                ).isExcluded
                excludedDirectory[directory] = verdict
                if verdict { return directory }
            }
            return pathRules.verdict(for: path, isDirectory: false, appliesDefaults: false).isExcluded ? path : nil
        }
        for entry in entries {
            if let top = exclusion(of: entry.path) {
                excluded.insert(top)
                continue
            }
            var oid = entry.oid
            let name = oidString(&oid)
            var facts: FileFacts
            if entry.mode == .gitlink {
                // A gitlink names a commit, not a blob; its bytes are the
                // object ID itself.
                facts = FileFacts(Array(name.hex.utf8))
            } else if let seen = known[name] {
                facts = seen
                if learned.updateValue(seen, forKey: name) == nil { reused += 1 }
            } else {
                facts = FileFacts(try repository.readBlob(oid: oid))
                known[name] = facts
                learned[name] = facts
            }
            // The mode is this entry's own: one blob can be a file in one
            // place and a symlink target in another.
            if entry.mode != .regular { facts.fileMode = entry.mode }
            manifest.files[entry.path] = (facts, oid)
        }
        knownBlobs.record(learned, for: reuseKey)

        self.manifest = manifest
        self.repository = repository
        reusedBlobCount = reused
        objectFormat = repository.objectFormat
        self.revision = revision
        self.commitOID = commitOID
        ruleExcludedPaths = excluded.sorted()
        projectRootName = repositoryURL.standardizedFileURL.lastPathComponent
        configurationPaths = manifest.configurationPaths
        languages = manifest.languages
    }

    public func listFiles() -> [(path: String, contentID: ContentID, fileMode: FileMode)] { manifest.list() }

    /// Reads the blob again; throws when the object database no longer
    /// has it. The bytes are not checked against the content ID here.
    public func readBytes(path: String) throws -> [UInt8] {
        var file = try manifest.file(at: path)
        if file.facts.fileMode == .gitlink { return Array(oidString(&file.stamp).hex.utf8) }
        return try repository.readBlob(oid: file.stamp)
    }

    public func fileSize(path: String) throws -> UInt64 { try manifest.file(at: path).facts.size }

    /// Forgets the blobs this process has seen in the repository, so the
    /// next capture reads every blob; for tests.
    package static func forgetKnownBlobs(repositoryURL: URL) throws {
        knownBlobs.forget(try GitRepository(url: repositoryURL).reuseKey)
    }
}

public final class WorktreeSnapshot: Snapshot, Sendable {
    /// A manifest, not the content: each file is read again from disk when
    /// asked for and must still have the content it was captured with.
    private let manifest: FileManifest<Void>
    private let root: URL
    public let ruleExcludedPaths: [String]
    public let unreadablePaths: [String]

    public let snapshotID = SnapshotID(rawValue: UUID())
    public let objectFormat: GitObjectFormat
    public let projectRootName: String
    public let configurationPaths: [String]
    public let languages: [LanguageID]
    // A directory import has no per-file Git status in the M1 model, so all
    // captured worktree files retain the existing .untracked convention.
    public let sourceKind: SourceKind = .untracked

    /// A directory that is not itself a Git repository (including a
    /// repository subdirectory: `git_repository_open` does not search
    /// upward) is captured as a plain directory; other Git errors throw.
    /// Every file is read once, one at a time, to hash it; no bytes are
    /// kept.
    public init(
        repositoryURL: URL,
        pathRules: ProjectPathRules = ProjectPathRules()
    ) throws {
        (root, objectFormat) = try LibGit2Executor.sync {
            let repository: GitRepository
            do {
                repository = try GitRepository(url: repositoryURL)
            } catch GitError.git("git_repository_open", GIT_ENOTFOUND.rawValue, _) {
                return (repositoryURL.standardizedFileURL, .sha1)
            }
            guard let workdir = git_repository_workdir(repository.raw) else {
                throw GitError.notAWorktree(repositoryURL.path)
            }
            return (
                URL(fileURLWithPath: String(cString: workdir), isDirectory: true).standardizedFileURL,
                repository.objectFormat
            )
        }

        var manifest = FileManifest<Void>()
        let walked = try ProjectTreeWalk.regularFiles(under: root, rules: pathRules)
        var unreadable = walked.unreadableDirectories
        for file in walked.files {
            let relative = ProjectTreeWalk.relativePath(of: file, under: root)
            // One unreadable file (permissions, a vanished file) must not
            // stop the open; it is left out and reported instead.
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
                unreadable.append(relative)
                continue
            }
            manifest.files[relative] = (
                FileFacts(contentID: .sha256(of: data), size: UInt64(data.count), fileMode: .holding(data)), ()
            )
        }

        self.manifest = manifest
        projectRootName = root.lastPathComponent
        ruleExcludedPaths = walked.ruleExcluded
        unreadablePaths = unreadable.sorted()
        configurationPaths = manifest.configurationPaths
        languages = manifest.languages
    }

    public func listFiles() -> [(path: String, contentID: ContentID, fileMode: FileMode)] { manifest.list() }

    /// Reads the file again; throws `changedSinceCapture` when it is gone
    /// or its bytes no longer hash to the captured content ID, so a caller
    /// never gets other content under the captured identity.
    public func readBytes(path: String) throws -> [UInt8] {
        let file = try manifest.file(at: path)
        guard let data = try? Data(contentsOf: root.appendingPathComponent(path), options: .mappedIfSafe),
              ContentID.sha256(of: data) == file.facts.contentID
        else { throw GitError.changedSinceCapture(path) }
        return [UInt8](data)
    }

    public func fileSize(path: String) throws -> UInt64 { try manifest.file(at: path).facts.size }
}

/// The one worktree walk shared by snapshot capture, directory indexing and
/// the file tree: regular non-symlink files, pruned by `ProjectPathRules`.
/// A directory with the name of build output, such as `internal/target`, is
/// walked as far down as Git tracks files, without the files Git ignores.
public enum ProjectTreeWalk {
    public static func regularFiles(
        under root: URL,
        rules: ProjectPathRules
    ) throws -> (files: [URL], ruleExcluded: [String], unreadableDirectories: [String]) {
        var walk = Walk(root: root, rules: rules)
        try walk.visit(root)
        return (walk.files.sorted { $0.path < $1.path }, walk.excluded.sorted(), walk.unreadable.sorted())
    }

    public static func relativePath(of file: URL, under root: URL) -> String {
        file.standardizedFileURL.pathComponents
            .dropFirst(root.standardizedFileURL.pathComponents.count)
            .joined(separator: "/")
    }

    private struct Walk {
        let root: URL
        let rules: ProjectPathRules
        /// Read once, and only for a project that has such a directory.
        lazy var output = OutputDirectories(root: root)
        var files: [URL] = []
        var excluded: [String] = []
        var unreadable: [String] = []

        init(root: URL, rules: ProjectPathRules) {
            self.root = root
            self.rules = rules
        }

        mutating func visit(_ directory: URL) throws {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
            // Only an unreadable root fails the walk; an unreadable subfolder
            // (permissions, privacy protection) or a vanished entry is skipped.
            let entries: [URL]
            do {
                entries = try FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: Array(keys)
                )
            } catch where directory != root {
                unreadable.append(relativePath(of: directory, under: root))
                return
            }
            for url in entries where url.lastPathComponent != ".DS_Store" {
                guard let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink != true else { continue }
                let isDirectory = values.isDirectory == true
                guard isDirectory || values.isRegularFile == true else { continue }
                let relative = relativePath(of: url, under: root)
                var verdict = rules.verdict(for: relative, isDirectory: isDirectory)
                if case .skippedByDefault(let name) = verdict, ProjectPathRules.outputDirectories.contains(name),
                   output.holdsSource(at: relative, isDirectory: isDirectory) {
                    verdict = rules.verdict(for: relative, isDirectory: isDirectory, isTracked: true)
                }
                switch verdict {
                case .included where isDirectory: try visit(url)
                case .included: files.append(url)
                case .excludedByRule: excluded.append(relative)
                case .skippedByDefault, .alwaysSkipped: continue
                }
            }
        }
    }
}

/// What Git knows of the directories named like build output. Nothing when
/// `root` is not a repository itself or its index cannot be read: the names
/// alone then decide.
private struct OutputDirectories {
    private var repository: GitRepository?
    /// The tracked files in them, and the directories those are in, from the
    /// one with such a name on.
    private var tracked: Set<String> = []

    init(root: URL) {
        try? LibGit2Executor.sync {
            let repository = try GitRepository(url: root)
            let index = try LibGit2.made("git_repository_index") { git_repository_index(&$0, repository.raw) }
            defer { git_index_free(index) }
            for position in 0..<git_index_entrycount(index) {
                guard let path = git_index_get_byindex(index, position)?.pointee.path else { continue }
                let components = String(cString: path).split(separator: "/")
                guard let first = components.dropLast()
                    .firstIndex(where: { ProjectPathRules.outputDirectories.contains(String($0)) })
                else { continue }
                for last in first..<components.endIndex {
                    tracked.insert(components[...last].joined(separator: "/"))
                }
            }
            self.repository = repository
        }
    }

    /// Whether Git tracks `path`, or it is a file beside tracked ones that Git
    /// does not ignore, such as one just written.
    func holdsSource(at path: String, isDirectory: Bool) -> Bool {
        if tracked.contains(path) { return true }
        guard !isDirectory, let repository,
              tracked.contains(path.split(separator: "/").dropLast().joined(separator: "/"))
        else { return false }
        let ignored = try? LibGit2Executor.sync {
            var ignored: Int32 = 0
            try check(git_ignore_path_is_ignored(&ignored, repository.raw, path), "git_ignore_path_is_ignored")
            return ignored != 0
        }
        return ignored == false
    }
}

/// The last component of a snapshot-relative path. Plain string work: a
/// relative file URL would ask the system for the working directory on
/// every one of thousands of paths.
package func fileName(of path: String) -> String {
    path.split(separator: "/").last.map(String.init) ?? path
}

package func configurationLanguage(for name: String) -> LanguageID? {
    switch name {
    case "Cargo.toml", "Cargo.lock": .rust
    case "pyrightconfig.json", "pyproject.toml", "uv.lock": .python
    case "tsconfig.json", "package.json", "bun.lockb": .typescript
    case "go.mod", "go.sum", "go.work", "go.work.sum": .go
    default: nil
    }
}

/// Blob facts by object ID for each repository this process captured from
/// (keyed like `GitRepository.reuseKey`). It holds no bytes and is never
/// trimmed: about a hundred bytes per distinct blob seen.
private final class KnownBlobs: @unchecked Sendable {
    private let lock = NSLock()
    private var tables: [String: [GitOID: FileFacts]] = [:]

    func facts(for key: String) -> [GitOID: FileFacts] {
        lock.withLock { tables[key] ?? [:] }
    }

    func record(_ facts: [GitOID: FileFacts], for key: String) {
        guard !facts.isEmpty else { return }
        lock.withLock { tables[key, default: [:]].merge(facts) { current, _ in current } }
    }

    func forget(_ key: String) {
        lock.withLock { tables[key] = nil }
    }
}

private let knownBlobs = KnownBlobs()
