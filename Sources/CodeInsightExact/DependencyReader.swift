import Foundation

/// Reads installed dependency source for the AI tools, and no other file.
/// That a language server named a file is not enough: a repository's own
/// configuration or links can make it name any file of the user's.
public struct DependencyReader: Sendable {
    public struct Refused: Error, CustomStringConvertible {
        public let description: String
        static let notInstalled = Refused(description: "not in a known dependency directory")
        static let unreadable = Refused(description: "the file cannot be read")
    }

    /// The file `path` leads to once links are followed, and its bytes.
    public let read: @Sendable (_ path: String) throws -> (path: String, bytes: [UInt8])
    /// Whether the files are on this Mac, so they can be compared later.
    public let isLocal: Bool

    public init(isLocal: Bool, read: @escaping @Sendable (_ path: String) throws -> (path: String, bytes: [UInt8])) {
        self.isLocal = isLocal
        self.read = read
    }

    #if os(macOS)
    /// `installed` belong to the user's tools (a Cargo registry, a Go module
    /// cache). `borrowed` lie in the project, which may have made them links
    /// to anywhere, so each must also lead to a package directory.
    public static func local(
        installed: [URL], borrowed: [URL], home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Self {
        Self(isLocal: true) { path in
            guard let file = resolved(path) else { throw Refused.unreadable }
            let roots = installed.compactMap { resolved($0.path) }
                + borrowed.compactMap { resolved($0.path) }.filter(isPackageDirectory)
            guard contains(components(file), roots: roots.map(components), home: components(resolved(home.path) ?? home.path))
            else { throw Refused.notInstalled }
            return (file, try bytes(ofResolved: file))
        }
    }

    /// Reads a path without links in it. One put there since it was checked
    /// makes the open fail instead of leading elsewhere.
    static func bytes(ofResolved path: String) throws -> [UInt8] {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { throw Refused.unreadable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Refused.unreadable }
        return Array(try file.readToEnd() ?? Data())
    }

    /// `realpath`, because Foundation leaves the link `/var` in place.
    private static func resolved(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    private static func components(_ path: String) -> [String] { ["/"] + path.split(separator: "/").map(String.init) }

    private static func isPackageDirectory(_ path: String) -> Bool {
        path.hasSuffix("/node_modules") || FileManager.default.fileExists(atPath: path + "/pyvenv.cfg")
    }
    #endif

    /// Whether `file` lies under one of `roots`. All are absolute paths with
    /// links already followed. A root at or above the home directory would
    /// open everything the user has, so it counts for nothing.
    static func contains(_ file: [String], roots: [[String]], home: [String]) -> Bool {
        guard file.first == "/", !file.contains(".."), !file.contains(".") else { return false }
        return roots.contains { root in
            root.first == "/" && !home.starts(with: root) && file.count > root.count && file.starts(with: root)
        }
    }
}
