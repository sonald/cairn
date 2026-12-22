import Foundation

/// Reads installed dependency source for the AI tools, and no other file.
/// That a language server named a file is not enough: a repository's own
/// configuration or links can make it name any file of the user's.
public struct DependencyReader: Sendable {
    public struct Refused: Error, CustomStringConvertible {
        public let description: String
        static let notInstalled = Refused(description: "not in a known dependency directory")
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
            let file = resolved(URL(fileURLWithPath: path))
            let roots = installed.map(resolved) + borrowed.map(resolved).filter(isPackageDirectory)
            guard contains(file.pathComponents, roots: roots.map(\.pathComponents), home: resolved(home).pathComponents)
            else { throw Refused.notInstalled }
            return (file.path, Array(try Data(contentsOf: file)))
        }
    }

    private static func resolved(_ url: URL) -> URL { url.resolvingSymlinksInPath().standardizedFileURL }

    private static func isPackageDirectory(_ url: URL) -> Bool {
        url.lastPathComponent == "node_modules"
            || FileManager.default.fileExists(atPath: url.appendingPathComponent("pyvenv.cfg").path)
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
