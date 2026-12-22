// TLA+ spec: specs/tla/TrustRevocation.tla
import CodeInsightCore
import CodeInsightGit
import Foundation

public struct TrustedRepository: Identifiable, Equatable, Sendable {
    public var id: String { path }
    public let path: String
    public let grantedAt: Date
}

/// The user's trusted repositories, in one file that every Cairn process shares.
/// Each query reads the file, and each change rewrites it under a lock from what it
/// holds at that moment: a copy kept in memory would answer with, and write back,
/// trust that another process has revoked.
public actor TrustRegistry {
    private struct Entry: Codable, Equatable {
        let mode: String
        let grantedAt: Date
    }

    private let fileURL: URL

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL
    }

    public func grant(
        _ repositoryURL: URL,
        mode: TrustMode,
        grantedAt: Date = Date()
    ) throws {
        try change {
            $0[Self.canonicalPath(repositoryURL)] = Entry(mode: Self.name(mode), grantedAt: grantedAt)
        }
    }

    public func revoke(_ repositoryURL: URL) throws {
        try change { $0[Self.canonicalPath(repositoryURL)] = nil }
    }

    public func query(_ repositoryURL: URL) -> TrustMode? {
        switch (try? load())?[Self.canonicalPath(repositoryURL)]?.mode {
        case "safe": .safe
        case "trusted": .trusted
        default: nil
        }
    }

    public func trustedRepositories() -> [TrustedRepository] {
        ((try? load()) ?? [:]).compactMap { path, entry in
            entry.mode == "trusted"
                ? TrustedRepository(path: path, grantedAt: entry.grantedAt)
                : nil
        }.sorted { $0.path < $1.path }
    }

    private func change(_ body: (inout [String: Entry]) -> Void) throws {
        let lock = try siblingFileLock(for: fileURL)
        defer { close(lock) }
        let previous = try load()
        var entries = previous
        body(&entries)
        guard entries != previous else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(entries).write(to: fileURL, options: .atomic)
    }

    /// Damaged content counts as no trust. A file that cannot be read throws, so that
    /// a change neither overwrites it nor reports a revoke that did not happen.
    private func load() throws -> [String: Entry] {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: Entry].self, from: data)) ?? [:]
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func name(_ mode: TrustMode) -> String {
        switch mode {
        case .safe: "safe"
        case .trusted: "trusted"
        }
    }

    private static var defaultFileURL: URL {
        let root =
            FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first
            ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return root.appendingPathComponent(
            "CodeInsight/trust.json",
            isDirectory: false
        )
    }
}
