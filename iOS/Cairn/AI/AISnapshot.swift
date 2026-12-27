import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import CodeInsightGit
import Foundation

extension AIView {
    func capture() -> AISnapshot {
        // Remote code exists only in the capture. Never interpret remote paths as
        // local URLs or expose an SSH host, account or credentials to the model.
        let base = root ?? URL(string: "cairn://snapshot/remote")!
        return AISnapshot(root: base, revision: revision, id: source.snapshotID, files: files,
                          source: { [source] url in
            guard let name = url.path(under: base), !name.isEmpty else { throw CocoaError(.fileReadNoSuchFile) }
            return try source.readBytes(path: name)
        }, sessions: sessions.map { ($0, $0.analysisContext) }, exact: exact)
    }
}

struct AITrace: Codable, Identifiable {
    struct Link: Codable, Hashable {
        let path: String
        let line: Int
        let excerpt: String
    }
    var id = UUID()
    var title: String
    var links: [Link]?
}

extension AITools {
    static func exactSummary(_ analysis: RemoteAnalysis?, snapshot: AISnapshot) -> String {
        analysis == nil ? "unavailable; use the index" : "remote, per analysis unit; falls back to the index"
    }

    @MainActor
    static func exactScope(for path: String?, in snapshot: AISnapshot) async -> ExactScope {
        guard let exact = snapshot.exact, exact.enabled, exact.snapshot.snapshotID == snapshot.id,
              let path, snapshot.contains(path), !Task.isCancelled else {
            return .unused("no language server for this location")
        }
        do {
            let prefix = try exact.prefix(for: path)
            let session = try await exact.session(for: path)
            return .covered(ExactUnit(session: session, prefix: prefix.isEmpty ? "" : prefix + "/"))
        } catch {
            return .unused("remote analysis unavailable for this file")
        }
    }

    static func exactLocationIsInDependency(_ file: String) -> Bool { file.hasPrefix("/") }

    // The server speaks unit-relative paths. AI tools speak project-relative
    // paths. Dependencies retain absolute paths for the shared redaction code.
    struct ExactUnit: Sendable {
        let session: any ExactSession
        let prefix: String
        var provider: String { session.attribution.provider }

        func heading() async -> String {
            let limits = session.attribution.environment.limitations.map(\.displayName).sorted()
            return "[exact · " + ([provider] + limits).joined(separator: " · ") + "]"
        }

        func dependencyReader() async -> DependencyReader? { nil }

        func projectLocation(_ site: ExactLocation) -> ExactLocation {
            if site.file.hasPrefix("/") { return site }
            return ExactLocation(file: prefix + site.file, byteOffset: site.byteOffset, line: site.line, column: site.column)
        }

        func definition(file: String, offset: UInt32) async -> [ExactLocation]? {
            guard file.hasPrefix(prefix), !Task.isCancelled,
                  case .completed(let targets) = try? session.definition(file: String(file.dropFirst(prefix.count)),
                                                                         byteOffset: Int(offset)) else { return nil }
            return targets.map { projectLocation($0.location) }
        }

        func hover(file: String, offset: UInt32, batch: ExactRequestBatch) async -> String? {
            guard file.hasPrefix(prefix), !Task.isCancelled,
                  case .completed(let text) = try? session.hover(file: String(file.dropFirst(prefix.count)),
                                                                byteOffset: Int(offset), batch: batch) else { return nil }
            return text
        }

        func relations(file: String, offset: UInt32, relation: String, batch: ExactRequestBatch) async -> ExactRelations? {
            guard file.hasPrefix(prefix), !Task.isCancelled else { return .unsupported }
            let file = String(file.dropFirst(prefix.count))
            let position = Int(offset)
            do {
                if relation == "callers" || relation == "callees" {
                    guard let item = try session.prepareCallHierarchy(file: file, byteOffset: position, batch: batch)?.first else { return .unsupported }
                    let results = try relation == "callers" ? session.incomingCalls(item: item, batch: batch) :
                        session.outgoingCalls(item: item, batch: batch)
                    return results.map { .found($0.map {
                        ExactRelation(name: $0.item.name, location: projectLocation($0.item.selectionRange),
                                      callSites: $0.callSites.map(projectLocation))
                    }) } ?? .unsupported
                }
                let sites = try relation == "implementations" ?
                    session.implementations(file: file, byteOffset: position, batch: batch) :
                    session.references(file: file, byteOffset: position, includeDeclaration: false, batch: batch)
                return sites.map { .found($0.map { ExactRelation(location: projectLocation($0)) }) } ?? .unsupported
            } catch { return .unsupported }
        }
    }
}
