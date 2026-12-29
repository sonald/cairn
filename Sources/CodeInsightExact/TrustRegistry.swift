// TLA+ spec: specs/tla/TrustRevocation.tla
import CodeInsightCore
import CodeInsightGit
import Dispatch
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

    /// Yields after the file changes, whichever process changed it. Changes made
    /// while the reader is busy arrive as one. Everything written after this
    /// returns is reported.
    public nonisolated func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: Void.self, bufferingPolicy: .bufferingNewest(1)
        )
        guard let watch = TrustFileWatch(fileURL: fileURL, onChange: { continuation.yield() }) else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { _ in watch.cancel() }
        return stream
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
        URL.applicationSupportDirectory.appendingPathComponent("CodeInsight/trust.json", isDirectory: false)
    }
}

/// Watches the directory, because each write replaces the file itself. Other files
/// there change more often, so only a new file counts. Its content does not tell:
/// after a grant and a revoke it is what it was, but a server may have started
/// between the two.
private final class TrustFileWatch: @unchecked Sendable {
    private struct Version: Equatable {
        let file: UInt64
        let seconds, nanoseconds: Int

        init?(of url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            file = UInt64(info.st_ino)
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    private let fileURL: URL
    private let source: any DispatchSourceFileSystemObject
    /// Used on the source's queue once it is active.
    private var seen: Version?

    init?(fileURL: URL, onChange: @escaping @Sendable () -> Void) {
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(directory.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        self.fileURL = fileURL
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: .write,
            queue: DispatchQueue(label: "CodeInsight.TrustFileWatch")
        )
        seen = Version(of: fileURL)
        let check: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let version = Version(of: self.fileURL)
            guard version != self.seen else { return }
            self.seen = version
            onChange()
        }
        // Registration is asynchronous: a write before it completes raises no event.
        source.setRegistrationHandler(handler: check)
        source.setEventHandler(handler: check)
        source.setCancelHandler { close(descriptor) }
        source.activate()
    }

    func cancel() { source.cancel() }
}
