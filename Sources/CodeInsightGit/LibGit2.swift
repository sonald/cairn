import CLibGit2
import CodeInsightCore
import Dispatch
import Foundation

enum LibGit2Executor {
    private static let marker = DispatchSpecificKey<UInt8>()
    private static let queue: DispatchQueue = {
        let queue = DispatchQueue(label: "CodeInsightGit.libgit2")
        queue.setSpecific(key: marker, value: 1)
        return queue
    }()
    private static let initializationCode: Int32 = {
        let code = git_libgit2_init()
        // Repository snapshots must not depend on ambient user or system config.
        return code < 0 ? code : codeinsight_use_repository_config_only()
    }()

    static func sync<T>(_ operation: () throws -> T) throws -> T {
        guard DispatchQueue.getSpecific(key: marker) == nil else { return try operation() }
        return try queue.sync {
            try check(initializationCode, "git_libgit2_init")
            return try operation()
        }
    }
}

func check(_ code: Int32, _ operation: String) throws {
    guard code < 0 else { return }
    let message = git_error_last().map { String(cString: $0.pointee.message) } ?? "unknown libgit2 error"
    throw GitError.git(operation: operation, code: code, message: message)
}

func oidString(_ oid: UnsafePointer<git_oid>) -> GitOID {
    GitOID(hex: String(cString: git_oid_tostr_s(oid)))
}

/// The libgit2 reads that more than one part of this module makes. The caller
/// frees every object they return.
enum LibGit2 {
    /// The object a call hands out.
    static func made(_ operation: String, _ call: (inout OpaquePointer?) -> Int32) throws -> OpaquePointer {
        var object: OpaquePointer?
        try check(call(&object), operation)
        guard let object else { throw GitError.git(operation: operation, code: -1, message: "returned nothing") }
        return object
    }

    static func open(_ url: URL) throws -> OpaquePointer {
        try url.withUnsafeFileSystemRepresentation { path in
            try made("git_repository_open") { git_repository_open(&$0, path) }
        }
    }

    private static let initialized = Result { try LibGit2Executor.sync {} }

    /// Slow work, such as walking a long history, opens its own repository
    /// handle and runs on the caller's thread; it waits on the shared queue
    /// only for libgit2's one-time setup. Separate handles may be used
    /// concurrently.
    static func withRepository<T>(_ url: URL, _ work: (OpaquePointer) throws -> T) throws -> T {
        try initialized.get()
        let repository = try open(url)
        defer { git_repository_free(repository) }
        return try work(repository)
    }

    static func commit(_ revision: String, in repository: OpaquePointer) throws -> OpaquePointer {
        let object = try made("git_revparse_single") { git_revparse_single(&$0, repository, revision) }
        defer { git_object_free(object) }
        return try made("git_object_peel(commit)") { git_object_peel(&$0, object, GIT_OBJECT_COMMIT) }
    }

    /// The commit HEAD names; nil while its branch has no commit.
    static func head(in repository: OpaquePointer) throws -> OpaquePointer? {
        do {
            return try commit("HEAD", in: repository)
        } catch GitError.git(_, GIT_ENOTFOUND.rawValue, _), GitError.git(_, GIT_EUNBORNBRANCH.rawValue, _) {
            return nil
        }
    }

    /// nil for a commit without a parent at `index`.
    static func parent(of commit: OpaquePointer, at index: UInt32 = 0) throws -> OpaquePointer? {
        guard index < git_commit_parentcount(commit) else { return nil }
        return try made("git_commit_parent") { git_commit_parent(&$0, commit, index) }
    }

    static func tree(of commit: OpaquePointer) throws -> OpaquePointer {
        try made("git_commit_tree") { git_commit_tree(&$0, commit) }
    }

    /// What a tree has at `path`, if anything.
    static func entry(at path: String, in tree: OpaquePointer) throws -> (oid: git_oid, isBlob: Bool)? {
        var entry: OpaquePointer?
        let code = git_tree_entry_bypath(&entry, tree, path)
        if code == GIT_ENOTFOUND.rawValue { return nil }
        try check(code, "git_tree_entry_bypath")
        defer { git_tree_entry_free(entry) }
        return (git_tree_entry_id(entry).pointee, git_tree_entry_type(entry) == GIT_OBJECT_BLOB)
    }

    static func entry(at path: String, of commit: OpaquePointer) throws -> (oid: git_oid, isBlob: Bool)? {
        let tree = try tree(of: commit)
        defer { git_tree_free(tree) }
        return try entry(at: path, in: tree)
    }

    /// Throws `fileReadTooLarge` for a blob of more than `limit` bytes.
    static func blob(_ oid: git_oid, in repository: OpaquePointer, limit: Int = .max) throws -> [UInt8] {
        var oid = oid
        let blob = try made("git_blob_lookup") { git_blob_lookup(&$0, repository, &oid) }
        defer { git_blob_free(blob) }
        let count = Int(git_blob_rawsize(blob))
        guard count <= limit else { throw CocoaError(.fileReadTooLarge) }
        guard count > 0, let bytes = git_blob_rawcontent(blob) else { return [] }
        return Array(UnsafeRawBufferPointer(start: bytes, count: count))
    }

    struct File {
        let path: String
        let oid: git_oid
        let mode: FileMode
    }

    /// Every file, symlink and submodule of a commit, in tree order.
    static func files(of commit: OpaquePointer) throws -> [File] {
        let tree = try tree(of: commit)
        defer { git_tree_free(tree) }
        var files: [File] = []
        try withUnsafeMutablePointer(to: &files) { files in
            try check(git_tree_walk(tree, GIT_TREEWALK_PRE, { root, entry, files in
                guard let root, let entry, let files, let name = git_tree_entry_name(entry),
                      let oid = git_tree_entry_id(entry)
                else { return 0 }
                let mode: FileMode
                switch git_tree_entry_filemode(entry) {
                case GIT_FILEMODE_BLOB, GIT_FILEMODE_BLOB_EXECUTABLE: mode = .regular
                case GIT_FILEMODE_LINK: mode = .symlink
                case GIT_FILEMODE_COMMIT: mode = .gitlink
                default: return 0
                }
                files.assumingMemoryBound(to: [File].self).pointee.append(
                    File(path: String(cString: root) + String(cString: name), oid: oid.pointee, mode: mode))
                return 0
            }, files), "git_tree_walk")
        }
        return files
    }

    static func string(_ text: UnsafePointer<CChar>?) -> String {
        text.map(String.init(cString:)) ?? ""
    }
}
