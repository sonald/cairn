// TLA+ spec: specs/tla/CheckoutStore.tla
import CLibGit2
import CodeInsightCore
import Foundation

private func checkoutPOSIXError(_ code: Int32, path: String) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path])
}

/// False only for a confirmed conflict on a nonblocking lock.
private func lockCheckoutFile(_ fd: Int32, path: String, wait: Bool) throws -> Bool {
    while flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
        let code = errno
        if code == EINTR { continue }
        if !wait && code == EWOULDBLOCK { return false }
        throw checkoutPOSIXError(code, path: path)
    }
    return true
}

/// Locks `item` (the checkout parent, or a file replaced as a whole) against other
/// processes until the returned descriptor is closed. The lock is a file beside
/// `item`, so it survives clearing or replacing it.
package func siblingFileLock(for item: URL, wait: Bool = true) throws -> Int32 {
    let container = item.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    let path = container.appendingPathComponent(".\(item.lastPathComponent).lock").path
    let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw checkoutPOSIXError(errno, path: path) }
    do {
        guard try lockCheckoutFile(fd, path: path, wait: wait) else {
            throw checkoutPOSIXError(EWOULDBLOCK, path: path)
        }
        return fd
    } catch {
        close(fd)
        throw error
    }
}

private func removeCheckoutIfPresent(_ url: URL) throws {
    var info = stat()
    if lstat(url.path, &info) != 0 {
        let code = errno
        if code == ENOENT { return }
        throw checkoutPOSIXError(code, path: url.path)
    }
    try FileManager.default.removeItem(at: url)
}

public enum CheckoutError: Error, Equatable, LocalizedError {
    /// The user repository's object store that the checkout reads through
    /// its alternates is gone (the repository was moved or deleted).
    case sourceObjectsUnavailable(String)
    /// Clearing was refused because checkout directories still belong to
    /// live Exact sessions.
    case directoriesInUse([String])
    /// Claiming a checkout directory was refused while cache-clear maintenance
    /// is active.
    case underMaintenance

    public var errorDescription: String? {
        switch self {
        case let .sourceObjectsUnavailable(path):
            return "repository objects not found: \(path)"
        case let .directoriesInUse(paths):
            return "checkout directories in use: \(paths.joined(separator: ", "))"
        case .underMaintenance:
            return "checkout store is under maintenance"
        }
    }
}

/// Cairn's own working directory for one window: a repository whose
/// `objects/info/alternates` points at the user's object store, so any
/// commit can be checked out here without writing anything into the user's
/// repository. Only regular files (100644/100755) stay on disk; symlinks
/// and gitlinks are removed after every checkout, and no filter (eol, ident,
/// smudge) ever runs, so the bytes match the Git objects the reader shows.
public final class CheckoutRoot: @unchecked Sendable {
    /// The directory language servers see as the project root.
    public let url: URL
    public let sourceRepositoryURL: URL
    private let sourceObjectsPath: String
    private let repository: GitRepository
    // A checkout may still be finishing when the directory is being released.
    // Wait for it before acquiring the cross-process management lock.
    fileprivate let operationLock = NSLock()
    /// Held (flock) for the life of this object so another Cairn process
    /// — a packaged self-test beside the running app — never mistakes the
    /// directory for a leftover and deletes it.
    private var lockDescriptor: Int32 = -1

    /// Place the directory in a dedicated checkout parent beside which the caller
    /// can create a lock file. Both locations must be outside the source repository.
    public convenience init(directory: URL, source: URL) throws {
        let url = directory.standardizedFileURL
        let fd = try siblingFileLock(for: url.deletingLastPathComponent())
        defer { close(fd) }
        if try Self.isHeld(url) { throw CheckoutError.directoriesInUse([url.path]) }
        try removeCheckoutIfPresent(url)
        try self.init(lockedDirectory: url, source: source)
    }

    fileprivate init(lockedDirectory directory: URL, source: URL) throws {
        let url = directory.standardizedFileURL
        self.url = url
        sourceRepositoryURL = source.standardizedFileURL
        let objectsPath = try LibGit2Executor.sync {
            let repository = try LibGit2.open(source)
            defer { git_repository_free(repository) }
            return URL(fileURLWithPath: LibGit2.string(git_repository_commondir(repository)), isDirectory: true)
                .appendingPathComponent("objects", isDirectory: true)
                .standardizedFileURL.path
        }
        sourceObjectsPath = objectsPath
        guard FileManager.default.fileExists(atPath: objectsPath) else {
            throw CheckoutError.sourceObjectsUnavailable(objectsPath)
        }

        let gitDirectory = try LibGit2Executor.sync {
            let repository = try url.withUnsafeFileSystemRepresentation { path in
                try LibGit2.made("git_repository_init") { git_repository_init(&$0, path, 0) }
            }
            defer { git_repository_free(repository) }
            let config = try LibGit2.made("git_repository_config") { git_repository_config(&$0, repository) }
            defer { git_config_free(config) }
            for key in ["core.autocrlf", "core.symlinks"] {
                try check(git_config_set_bool(config, key, 0), "git_config_set_bool")
            }
            return URL(fileURLWithPath: LibGit2.string(git_repository_path(repository)), isDirectory: true)
        }

        // Alternates and attributes are plain files; libgit2 reads both on
        // the next open, so the repository is reopened afterwards.
        for (file, text) in [("objects/info/alternates", objectsPath), ("info/attributes", "* -text -eol -filter -ident")] {
            let file = gitDirectory.appendingPathComponent(file)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((text + "\n").utf8).write(to: file)
        }
        repository = try GitRepository(url: url)
        let path = Self.lockPath(for: url)
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw checkoutPOSIXError(errno, path: path) }
        do {
            guard try lockCheckoutFile(fd, path: path, wait: false) else {
                throw CheckoutError.directoriesInUse([url.path])
            }
            lockDescriptor = fd
        } catch {
            close(fd)
            throw error
        }
    }

    deinit {
        if lockDescriptor >= 0 { close(lockDescriptor) }
    }

    static func lockPath(for directory: URL) -> String {
        directory.appendingPathComponent(".git/cairn.lock").path
    }

    /// True while a live `CheckoutRoot` (this process or another) holds the
    /// directory's lock.
    fileprivate static func isHeld(_ directory: URL) throws -> Bool {
        let path = lockPath(for: directory)
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            let code = errno
            // A partial checkout without a lock file, or a loose file under the parent.
            if code == ENOENT || code == ENOTDIR { return false }
            throw checkoutPOSIXError(code, path: path)
        }
        defer { close(descriptor) }
        return try !lockCheckoutFile(descriptor, path: path, wait: false)
    }

    private var installedLinks: [String: URL] = [:]

    /// Symlinks this checkout holds into the user's workspace, borrowing
    /// ignored dependency directories (`node_modules`, a configured venv),
    /// by checkout-relative path → workspace directory.
    public var borrowedLinks: [String: URL] { operationLock.withLock { installedLinks } }

    /// Makes the directory hold exactly `commit`'s regular files. The
    /// current HEAD is the baseline, so only changed paths are rewritten;
    /// untracked files that are not in the way are left alone.
    ///
    /// `links` is the borrowed-link set wanted for this commit. Links no
    /// longer wanted, pointing elsewhere, or sitting on a path the commit
    /// tracks are removed *before* the checkout, so it never writes through
    /// a link into the workspace; the rest are created afterwards where the
    /// parent directory exists and nothing occupies the path (tracked
    /// content wins).
    public func checkout(commit: GitOID, links: [String: URL] = [:]) throws {
        operationLock.lock()
        defer { operationLock.unlock() }
        guard holdsDirectory else { throw checkoutPOSIXError(ESTALE, path: url.path) }
        guard FileManager.default.fileExists(atPath: sourceObjectsPath) else {
            throw CheckoutError.sourceObjectsUnavailable(sourceObjectsPath)
        }
        var wanted: [String: URL] = [:]
        let specialPaths = try LibGit2Executor.sync {
            let commit = try LibGit2.commit(commit.hex, in: repository.raw)
            defer { git_commit_free(commit) }
            let entries = try LibGit2.files(of: commit)
            // Every tracked path and its ancestors.
            var tracked = Set<String>()
            for entry in entries {
                var path = Substring(entry.path)
                tracked.insert(String(path))
                while let slash = path.lastIndex(of: "/") {
                    path = path[..<slash]
                    tracked.insert(String(path))
                }
            }
            // A link needs its parent directory in the commit; it must
            // not stand where the commit puts its own content.
            wanted = links.filter { path, _ in
                let parent = path.split(separator: "/").dropLast().joined(separator: "/")
                return !tracked.contains(path) && (parent.isEmpty || tracked.contains(parent))
            }
            for (path, destination) in installedLinks where wanted[path] != destination {
                try unlinkBorrowed(path)
            }

            var options = git_checkout_options()
            try check(
                git_checkout_options_init(&options, UInt32(GIT_CHECKOUT_OPTIONS_VERSION)),
                "git_checkout_options_init"
            )
            options.checkout_strategy = GIT_CHECKOUT_FORCE.rawValue
            try check(git_checkout_tree(repository.raw, commit, &options), "git_checkout_tree")
            try check(
                git_repository_set_head_detached(repository.raw, git_commit_id(commit)),
                "git_repository_set_head_detached"
            )
            return entries.filter { $0.mode != .regular }.map(\.path)
        }
        // FORCE recreates missing baseline entries, so this runs after
        // every checkout: with core.symlinks off a link lands as a plain
        // file holding its target, and a gitlink as an empty directory.
        for path in specialPaths.map(fileURL) where FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
            try removeEmptyParents(of: path)
        }
        for (path, destination) in wanted.sorted(by: { $0.key < $1.key })
            where installedLinks[path] == nil
        {
            let link = fileURL(path)
            guard isRealDirectory(link.deletingLastPathComponent()), Self.kind(of: link) == nil else { continue }
            try FileManager.default.createSymbolicLink(
                atPath: link.path, withDestinationPath: destination.path)
            installedLinks[path] = destination
        }
    }

    private func fileURL(_ relative: String) -> URL {
        relative.split(separator: "/").reduce(url) { $0.appendingPathComponent(String($1)) }
    }

    /// Removes the link itself, never what it points at, and the
    /// directories its removal emptied.
    private func unlinkBorrowed(_ path: String) throws {
        let link = fileURL(path)
        let isLink = Self.kind(of: link) == S_IFLNK
        guard !isLink || unlink(link.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: link.path])
        }
        installedLinks[path] = nil
        if isLink { try removeEmptyParents(of: link) }
    }

    /// Like checkout's own removals, drops the directories that became empty.
    private func removeEmptyParents(of removed: URL) throws {
        var path = removed.deletingLastPathComponent()
        while path.standardizedFileURL != url,
              try FileManager.default.contentsOfDirectory(atPath: path.path).isEmpty
        {
            try FileManager.default.removeItem(at: path)
            path = path.deletingLastPathComponent()
        }
    }

    /// The file type of what is at `url`, a link not followed; nil for nothing.
    private static func kind(of url: URL) -> mode_t? {
        var status = stat()
        return lstat(url.path, &status) == 0 ? status.st_mode & S_IFMT : nil
    }

    /// True for a directory reached from the checkout root without passing
    /// through a symlink, so a new link never lands inside the workspace.
    private func isRealDirectory(_ directory: URL) -> Bool {
        var current = directory.standardizedFileURL
        while current != url {
            guard Self.kind(of: current) == S_IFDIR else { return false }
            current = current.deletingLastPathComponent().standardizedFileURL
        }
        return true
    }

    /// Deletes the directory. The libgit2 handle is released on deinit.
    public func remove() throws {
        operationLock.lock()
        defer { operationLock.unlock() }
        guard holdsDirectory else { return }
        let fd = try siblingFileLock(for: url.deletingLastPathComponent())
        defer { close(fd) }
        try removeUnderManagementLock()
    }

    fileprivate var holdsDirectory: Bool { lockDescriptor >= 0 }

    fileprivate func removeUnderManagementLock() throws {
        // A replaced root may still be referenced when a new root owns this path.
        guard holdsDirectory else { return }
        // A failed recursive deletion can already have unlinked .git/cairn.lock.
        // Retire this lease after the attempt; later cleanup can reclaim leftovers.
        defer {
            close(lockDescriptor)
            lockDescriptor = -1
        }
        try removeCheckoutIfPresent(url)
    }
}

/// The application's checkout parent: one directory per window owner,
/// deleted when the window closes. Directories left behind by an earlier
/// process (crash, forced quit) are removed at launch, when nothing owns
/// them yet.
public final class CheckoutStore: @unchecked Sendable {
    public let parentURL: URL
    private let lock = NSLock()
    private var roots: [UUID: CheckoutRoot] = [:]
    private var maintenanceDepth = 0

    /// A custom parent is a dedicated, clearable collection. Its enclosing
    /// directory must be writable, and both belong outside user repositories.
    public init(parentURL: URL? = nil) {
        self.parentURL = (parentURL ?? Self.defaultParentURL).standardizedFileURL
    }

    public static var defaultParentURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent("CodeInsight/checkouts", isDirectory: true)
    }

    public func directory(for owner: UUID) -> URL {
        parentURL.appendingPathComponent(owner.uuidString, isDirectory: true)
    }

    /// The owner's checkout root for `source`, created on first use. A
    /// root built for another repository is replaced.
    public func root(owner: UUID, source: URL) throws -> CheckoutRoot {
        lock.lock()
        defer { lock.unlock() }
        guard maintenanceDepth == 0 else { throw CheckoutError.underMaintenance }
        let existing = roots[owner]
        existing?.operationLock.lock()
        defer { existing?.operationLock.unlock() }
        if let existing, existing.holdsDirectory, existing.sourceRepositoryURL == source.standardizedFileURL {
            return existing
        }
        let fd = try siblingFileLock(for: parentURL)
        defer { close(fd) }
        try roots.removeValue(forKey: owner)?.removeUnderManagementLock()
        let directory = directory(for: owner)
        if try CheckoutRoot.isHeld(directory) { throw CheckoutError.directoriesInUse([directory.path]) }
        try removeCheckoutIfPresent(directory)
        let root = try CheckoutRoot(lockedDirectory: directory, source: source)
        roots[owner] = root
        return root
    }

    /// Deletes the owner's directory; a no-op for owners without one.
    public func release(owner: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let root = roots[owner] else { return }
        root.operationLock.lock()
        defer { root.operationLock.unlock() }
        let fd = try siblingFileLock(for: parentURL)
        defer { close(fd) }
        try roots.removeValue(forKey: owner)?.removeUnderManagementLock()
    }

    public var liveDirectoryCount: Int { liveDirectories().count }

    public func liveDirectories() -> [URL] {
        lock.withLock {
            roots = roots.filter { _, root in root.operationLock.withLock { root.holdsDirectory } }
            return roots.values.map(\.url).sorted { $0.path < $1.path }
        }
    }

    /// Deletes every checkout directory. Refused while any live root — in
    /// this process or another — still holds one: its language server may
    /// be reading it.
    public func removeAll() throws {
        lock.lock()
        defer { lock.unlock() }
        let fd = try siblingFileLock(for: parentURL)
        defer { close(fd) }
        let inUse = try children().filter(CheckoutRoot.isHeld).map(\.path).sorted()
        guard inUse.isEmpty else { throw CheckoutError.directoriesInUse(inUse) }
        try removeCheckoutIfPresent(parentURL)
    }

    /// Launch cleanup: deletes directories no live root holds.
    public func removeUnowned() {
        guard lock.try() else { return }
        defer { lock.unlock() }
        guard let fd = try? siblingFileLock(for: parentURL, wait: false) else { return }
        defer { close(fd) }
        guard let candidates = try? children() else { return }
        for child in candidates where (try? CheckoutRoot.isHeld(child)) == false {
            try? FileManager.default.removeItem(at: child)
        }
    }

    private func children() throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: parentURL, includingPropertiesForKeys: nil)
                .map(\.standardizedFileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    /// Bytes on disk under the parent, for the settings page.
    public func totalSize() -> UInt64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: parentURL, includingPropertiesForKeys: keys)
        else { return 0 }
        var result: UInt64 = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true
            else { continue }
            result += UInt64(values.fileSize ?? 0)
        }
        return result
    }

    // MARK: - Maintenance

    /// True while an application-level clear is stopping sessions and
    /// deleting directories; coordinators refuse new prepares meanwhile so
    /// no fresh session can claim a directory mid-deletion.
    public var isUnderMaintenance: Bool { lock.withLock { maintenanceDepth > 0 } }

    public func beginMaintenance() { lock.withLock { maintenanceDepth += 1 } }

    public func endMaintenance() { lock.withLock { maintenanceDepth = max(0, maintenanceDepth - 1) } }
}
