import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import Foundation
import Observation

/// One connection per language, matching the remote launcher's per-language lease.
/// A unit switch closes the previous server before starting its replacement.
@MainActor @Observable
final class RemoteAnalysis {
    let snapshot: SFTPSnapshot
    let projectRoot = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private var sessions: [EngineSession]
    private let connection: RemoteExactConnection
    private(set) var enabled = false
    private(set) var clearing = false
    private(set) var trusted = false
    private var trustKey: String {
        "cairn.trusted." + snapshot.hostFingerprint + "." + snapshot.projectRootName
    }

    func dependencyCommand(for path: String) -> String? {
        guard let prefix = try? prefix(for: path), let unit = try? unit(for: path) else { return nil }
        let base = URL(fileURLWithPath: snapshot.remoteRoot, isDirectory: true)
        let root = prefix.isEmpty ? base : base.appendingPathComponent(prefix, isDirectory: true)
        let paths = Set(snapshot.listFiles().map(\.path))
        let setup = DependencySetup.suggestion(language: unit.analysisProfile.language, unitRoot: root) { url, directory in
            guard url.pathComponents.starts(with: base.pathComponents) else { return false }
            let relative = url.pathComponents.dropFirst(base.pathComponents.count).joined(separator: "/")
            return directory ? paths.contains { $0.hasPrefix(relative + "/") } : paths.contains(relative)
        }
        guard let setup else { return nil }
        return setup.onRemote(host: snapshot.login, directory: setup.directory.path, port: snapshot.port).command
    }

    private typealias Server = (provider: RemoteExactProvider, session: any ExactSession)
    private var servers: [LanguageID: (unit: AnalysisProfileID, task: Task<Server, Error>)] = [:]
    private var shutdown: Task<Void, Never>?

    init(snapshot: SFTPSnapshot, sessions: [EngineSession]) {
        self.snapshot = snapshot
        self.sessions = sessions
        connection = RemoteExactConnection(
            remoteRoot: snapshot.remoteRoot, runScript: { try snapshot.runScript($0, fields: $1) },
            scriptLaunch: { try snapshot.openLSP($0, fields: $1) },
            readFile: { try snapshot.readFile($0) },
            readAbsolute: { try snapshot.readAbsolute($0, within: $1) }
        )
        trusted = UserDefaults.standard.bool(forKey: trustKey)
    }

    func updateUnits(_ units: [EngineSession]) {
        sessions = units
    }

    func enable() {
        guard !clearing else { return }
        trusted = UserDefaults.standard.bool(forKey: trustKey)
        enabled = true
    }

    func setTrusted(_ value: Bool) {
        guard value != trusted else { return }
        let restart = enabled
        stop()
        trusted = value
        UserDefaults.standard.set(value, forKey: trustKey)
        if restart { enable() }
    }

    func stop() {
        enabled = false
        let pending = servers.values.map(\.task)
        servers.removeAll()
        for task in pending { task.cancel() }
        guard !pending.isEmpty else { return }
        shutdown = Task.detached { [shutdown] in
            await shutdown?.value
            for task in pending { if let server = try? await task.value { server.session.close() } }
        }
    }

    func clearCache() async throws {
        guard !clearing else { return }
        clearing = true
        defer { clearing = false }
        stop()
        await shutdown?.value
        try await Task.detached { [connection] in try connection.removeCache() }.value
    }

    private func unit(for path: String) throws -> EngineSession {
        guard enabled, let unit = sessions.first(where: { $0.searchIncludes(pathID: $0.paths.intern(path)) })
        else { throw ExactError.unavailable(path) }
        return unit
    }

    func prefix(for path: String) throws -> String {
        let unit = try unit(for: path)
        let prefix = unit.paths.resolve(unit.analysisProfile.projectRoot)
        if prefix.isEmpty || prefix == "." { return "" }
        guard path.hasPrefix(prefix + "/"),
              prefix.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { throw ExactError.invalidPath(path) }
        return prefix
    }

    private func server(for path: String) async throws -> Server {
        let profile = try unit(for: path).analysisProfile
        let language = profile.language
        let previous = servers[language]
        if let previous, previous.unit == profile.id, !previous.task.isCancelled {
            if let current = try? await previous.task.value {
                guard enabled, servers[language]?.task == previous.task else { throw CancellationError() }
                switch current.session.readiness {
                case .preparing, .ready: return current
                case .closed, .unavailable: break
                }
            } else if servers[language]?.task != previous.task { throw CancellationError() }
        }
        let prefix = try prefix(for: path)
        previous?.task.cancel()
        let launch = Task.detached(priority: .userInitiated) { [shutdown, connection, snapshot, projectRoot, trusted] in
            await shutdown?.value
            if let old = try? await previous?.task.value { old.session.close() }
            try Task.checkCancellation()
            let key = try ExactProfileKey(snapshot: snapshot, language: language,
                                          featureSelection: profile.featureSelection, pathPrefix: prefix)
            let provider = try RemoteExactProvider(language: language, connection: connection,
                                                   projectRoot: projectRoot, unitPrefix: prefix)
            try Task.checkCancellation()
            let session = try provider.prepare(snapshot: ProfileSnapshot(snapshot, prefix: prefix) ?? snapshot,
                                               profile: key, trustMode: trusted ? .trusted : .safe)
            return (provider: provider, session: session)
        }
        servers[language] = (profile.id, launch)
        do {
            let result = try await launch.value
            guard enabled, servers[language]?.task == launch else { throw CancellationError() }
            return result
        } catch {
            if servers[language]?.task == launch { servers[language] = nil }
            throw error
        }
    }

    func session(for path: String) async throws -> any ExactSession {
        let session = try await server(for: path).session
        try Task.checkCancellation()
        return session
    }

    func dependency(_ url: URL, for path: String) async throws -> [UInt8] {
        let provider = try await server(for: path).provider
        guard url.isFileURL else { throw ExactError.invalidPath(url.absoluteString) }
        return try await Task.detached { try provider.readDependency(url) }.value
    }
}
