import CodeInsightCore
import CodeInsightEngine
import CodeInsightGit
import CryptoKit
import CSSH2
import Foundation

/// A read-only manifest. SFTP has no portable server-side digest operation, so
/// capture hashes a chunk at a time, retaining only index inputs within budget.
/// Previews and evicted sources are requested on demand and verified by SHA-256.
struct SFTPSnapshot: Snapshot {
    let snapshotID = SnapshotID(rawValue: UUID())
    let sourceKind = SourceKind.untracked
    let objectFormat = GitObjectFormat.sha1
    let projectRootName: String
    let remoteRoot: String
    let login: String
    let port: UInt16
    let hostFingerprint: String
    let pathRules: ProjectPathRules

    private struct File: Sendable {
        let id: ContentID
        let mode: FileMode
        let size: UInt64
        let mtime: UInt?
    }

    // Credentials stay in this closure, never in the saved server settings.
    private let connect: @Sendable () throws -> SSHConnection
    private let cache: SourceByteCache
    private var files: [String: File] = [:]
    private(set) var configurationPaths: [String] = []
    private(set) var ruleExcludedPaths: [String] = []
    private(set) var unreadablePaths: [String] = []

    enum Failure: Error {
        case connection, authentication, directory, changedKey
        case verify(String)
    }

    static func capture(host: String, port: UInt16, user: String, password: String, privateKey: Data?,
                        fingerprint: String?, root: String, rules: ProjectPathRules) throws -> Self {
        guard root.hasPrefix("/"), Self.valid(String(root.dropFirst())) else { throw Failure.directory }
        guard !user.hasPrefix("-") else { throw Failure.authentication }
        var snapshot = Self(projectRootName: "\(user)@\(host):\(port):\(root)", remoteRoot: root,
                            login: "\(user)@\(host)", port: port, hostFingerprint: fingerprint ?? "", pathRules: rules,
                            connect: {
            try SSHConnection(host: host, port: port, user: user, password: password,
                              privateKey: privateKey, fingerprint: fingerprint)
        }, cache: SourceByteCache(budgetBytes: 48 << 20))
        try snapshot.walk(previous: nil)
        return snapshot
    }

    func reload(pathRules: ProjectPathRules) throws -> SFTPSnapshot {
        var next = Self(projectRootName: projectRootName, remoteRoot: remoteRoot,
                        login: login, port: port, hostFingerprint: hostFingerprint, pathRules: pathRules,
                        connect: connect, cache: cache)
        try next.walk(previous: self)
        return next
    }

    func runScript(_ script: String, fields: [String]) throws -> (output: [UInt8], status: Int32) {
        try connect().runScript(script, fields: fields)
    }

    func openLSP(_ script: String, fields: [String]) throws -> (read: FileHandle, write: FileHandle, errors: FileHandle?) {
        try connect().openLSP(script, fields: fields)
    }

    func listFiles() -> [(path: String, contentID: ContentID, fileMode: FileMode)] {
        files.map { ($0.key, $0.value.id, $0.value.mode) }.sorted { $0.0 < $1.0 }
    }

    func fileSize(path: String) throws -> UInt64 {
        guard let file = files[path] else { throw GitError.missingPath(path) }
        return file.size
    }

    func readBytes(path: String) throws -> [UInt8] {
        guard let file = files[path] else { throw GitError.missingPath(path) }
        if let cached = cache.cachedBytes(file.id) { return cached }
        guard let bytes = try readFile(path), ContentID.sha256(of: bytes) == file.id
        else { throw GitError.changedSinceCapture(path) }
        cache.insert(bytes, for: file.id)
        return bytes
    }

    private static func valid(_ relative: String) -> Bool {
        !relative.utf8.contains(0) && !relative.contains("\\") &&
            relative.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    func readFile(_ path: String) throws -> [UInt8]? {
        guard Self.valid(path) else { return nil }
        return try connect().withSFTP { sftp in
            try Self.contents(sftp, path: remoteRoot + "/" + path)
        }
    }

    func readAbsolute(_ path: String, within roots: [String]) throws -> (path: String, bytes: [UInt8])? {
        func allowed(_ candidate: String) -> Bool {
            candidate.hasPrefix("/") && !candidate.utf8.starts(with: (remoteRoot + "/").utf8) &&
                Self.valid(String(candidate.dropFirst())) &&
                roots.contains {
                    $0.hasPrefix("/") && Self.valid(String($0.dropFirst())) && candidate.utf8.starts(with: ($0 + "/").utf8)
                }
        }
        guard allowed(path) else { return nil }
        return try connect().withSFTP { sftp in
            // Distribution packages can link one dependency root into another.
            // Require an explicit grant for both names and open the resolved one.
            guard let canonical = Self.realPath(sftp, path), allowed(canonical) else { return nil }
            return try Self.contents(sftp, path: canonical).map { (canonical, $0) }
        }
    }

    private static func contents(_ sftp: OpaquePointer, path: String) throws -> [UInt8]? {
        guard let file = open(sftp, path, directory: false) else { return nil }
        defer { libssh2_sftp_close_handle(file) }
        var bytes: [UInt8] = []
        try stream(file) { bytes.append(contentsOf: $0) }
        return bytes
    }

    private static func stream(_ file: OpaquePointer, each: (ArraySlice<UInt8>) -> Void) throws {
        var buffer = [UInt8](repeating: 0, count: 32_768)
        while true {
            try Task.checkCancellation()
            let count = libssh2_sftp_read(file, &buffer, 32_768)
            guard count >= 0 else { throw Failure.directory }
            if count == 0 { break }
            each(buffer.prefix(count))
        }
    }

    private func inspect(_ sftp: OpaquePointer, path: String, attrs: LIBSSH2_SFTP_ATTRIBUTES,
                         previous: File?, indexInput: Bool) throws -> File? {
        let stamp = attrs.flags & UInt(LIBSSH2_SFTP_ATTR_ACMODTIME) == 0 ? nil : attrs.mtime
        let size = attrs.flags & UInt(LIBSSH2_SFTP_ATTR_SIZE) == 0 ? nil : attrs.filesize
        if let previous, let stamp, stamp == previous.mtime, size == previous.size,
           !indexInput || cache.cachedBytes(previous.id) != nil { return previous }

        guard let handle = Self.open(sftp, remoteRoot + "/" + path, directory: false) else { return nil }
        defer { libssh2_sftp_close_handle(handle) }
        var digest = SHA256()
        var count: UInt64 = 0
        var prefix: [UInt8] = []
        var content: [UInt8] = []
        try Self.stream(handle) { chunk in
            digest.update(data: chunk)
            count += UInt64(chunk.count)
            if prefix.count < lfsPointerPrefix.count {
                prefix.append(contentsOf: chunk.prefix(lfsPointerPrefix.count - prefix.count))
            }
            if indexInput && count <= cache.budget { content.append(contentsOf: chunk) }
        }
        let id = ContentID(algorithm: 1, bytes: Array(digest.finalize()))
        if indexInput && count == content.count { cache.insert(content, for: id) }
        return File(id: id, mode: prefix == lfsPointerPrefix ? .lfsPointer : .regular,
                    size: count, mtime: count == size ? stamp : nil)
    }

    private mutating func walk(previous: SFTPSnapshot?) throws {
        try connect().withSFTP { sftp in
            var pending = [""]
            var seen: Set<String> = []
            var buffer = [UInt8](repeating: 0, count: 4096)
            while let directory = pending.popLast() {
                try Task.checkCancellation()
                let path = directory.isEmpty ? remoteRoot : remoteRoot + "/" + directory
                guard let folder = Self.open(sftp, path, directory: true) else {
                    if directory.isEmpty { throw Failure.directory }
                    unreadablePaths.append(directory)
                    continue
                }
                defer { libssh2_sftp_close_handle(folder) }
                while true {
                    try Task.checkCancellation()
                    var attrs = LIBSSH2_SFTP_ATTRIBUTES()
                    let length = libssh2_sftp_readdir_ex(folder, &buffer, 4096, nil, 0, &attrs)
                    if length == 0 { break }
                    guard length > 0 else { throw Failure.directory }
                    guard let name = String(bytes: buffer.prefix(Int(length)), encoding: .utf8),
                          name != ".DS_Store", !name.contains("/"), Self.valid(name) else { continue }
                    let relative = directory.isEmpty ? name : directory + "/" + name
                    guard seen.insert(relative).inserted else { continue }
                    let mode = attrs.permissions & UInt(LIBSSH2_SFTP_S_IFMT)
                    let isDirectory = mode == LIBSSH2_SFTP_S_IFDIR
                    guard attrs.flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0,
                          isDirectory || mode == LIBSSH2_SFTP_S_IFREG else { continue }
                    switch pathRules.verdict(for: relative, isDirectory: isDirectory) {
                    case .excludedByRule: ruleExcludedPaths.append(relative); continue
                    case .alwaysSkipped, .skippedByDefault: continue
                    case .included: break
                    }
                    if isDirectory {
                        pending.append(relative)
                        continue
                    }
                    let config = configurationLanguage(for: name) != nil
                    let indexInput = config || LanguageMode.classify(path: relative) != nil
                    guard let file = try inspect(sftp, path: relative, attrs: attrs,
                                                 previous: previous?.files[relative], indexInput: indexInput) else {
                        unreadablePaths.append(relative)
                        continue
                    }
                    if config { configurationPaths.append(relative) }
                    files[relative] = file
                }
            }
        }
        configurationPaths.sort()
        ruleExcludedPaths.sort()
        unreadablePaths.sort()
    }

    private static func realPath(_ sftp: OpaquePointer, _ path: String) -> String? {
        var resolved = [UInt8](repeating: 0, count: 4096)
        guard path.utf8.count < resolved.count else { return nil }
        let length = UInt32(path.utf8.count)
        let count = libssh2_sftp_symlink_ex(sftp, path, length, &resolved, 4096, LIBSSH2_SFTP_REALPATH)
        guard count > 0, count < resolved.count else { return nil }
        return String(bytes: resolved.prefix(Int(count)), encoding: .utf8)
    }

    /// Reject symlinked ancestors too, including in the user-entered root.
    private static func open(_ sftp: OpaquePointer, _ path: String, directory: Bool) -> OpaquePointer? {
        guard realPath(sftp, path)?.utf8.elementsEqual(path.utf8) == true else { return nil }
        return libssh2_sftp_open_ex(sftp, path, UInt32(path.utf8.count), directory ? 0 : UInt(LIBSSH2_FXF_READ), 0,
                                    directory ? LIBSSH2_SFTP_OPENDIR : LIBSSH2_SFTP_OPENFILE)
    }
}
