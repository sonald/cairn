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
        let prefix = base.standardizedFileURL.pathComponents
        return AISnapshot(root: base, revision: revision, id: source.snapshotID, files: files,
                          source: { [source] url in
            let components = url.standardizedFileURL.pathComponents
            guard components.starts(with: prefix), components.count > prefix.count else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            let name = components.dropFirst(prefix.count).joined(separator: "/")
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
    enum ExactScope {
        case covered(RemoteUnit, ExactAttribution)
        case unused(String)
    }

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
            return .covered(RemoteUnit(session: session, prefix: prefix.isEmpty ? "" : prefix + "/"), session.attribution)
        } catch {
            return .unused("remote analysis unavailable for this file")
        }
    }

    static func exactLocationIsInDependency(_ file: String) -> Bool { file.hasPrefix("/") }

    struct AIRelation: Sendable {
        let name: String?
        let location: ExactLocation
        let callSites: [ExactLocation]
    }

    // The server speaks unit-relative paths. AI tools speak project-relative
    // paths. Dependencies retain absolute paths for the shared redaction code.
    struct RemoteUnit: Sendable {
        let session: any ExactSession
        let prefix: String

        func projectLocation(_ site: ExactLocation) -> ExactLocation {
            if site.file.hasPrefix("/") { return site }
            return ExactLocation(file: prefix + site.file, byteOffset: site.byteOffset, line: site.line, column: site.column)
        }

        func definition(file: String, offset: UInt32) -> ExactDefinitionQueryResult? {
            guard file.hasPrefix(prefix), !Task.isCancelled,
                  case .completed(let targets) = try? session.definition(file: String(file.dropFirst(prefix.count)),
                                                                         byteOffset: Int(offset)) else { return nil }
            return .completed(targets.map { ExactTarget(location: projectLocation($0.location)) })
        }

        func hover(file: String, offset: UInt32, batch: ExactRequestBatch) -> String? {
            guard file.hasPrefix(prefix), !Task.isCancelled,
                  case .completed(let text) = try? session.hover(file: String(file.dropFirst(prefix.count)),
                                                                byteOffset: Int(offset), batch: batch) else { return nil }
            return text
        }

        func relations(file: String, offset: UInt32, relation: String, batch: ExactRequestBatch) -> [AIRelation]? {
            guard file.hasPrefix(prefix), !Task.isCancelled else { return nil }
            let file = String(file.dropFirst(prefix.count))
            let position = Int(offset)
            do {
                if relation == "callers" || relation == "callees" {
                    guard let item = try session.prepareCallHierarchy(file: file, byteOffset: position, batch: batch)?.first else { return nil }
                    let results = try relation == "callers" ? session.incomingCalls(item: item, batch: batch) :
                        session.outgoingCalls(item: item, batch: batch)
                    return results?.map {
                        AIRelation(name: $0.item.name, location: projectLocation($0.item.selectionRange),
                                   callSites: $0.callSites.map(projectLocation))
                    }
                }
                let sites = try relation == "implementations" ?
                    session.implementations(file: file, byteOffset: position, batch: batch) :
                    session.references(file: file, byteOffset: position, includeDeclaration: false, batch: batch)
                return sites?.map { AIRelation(name: nil, location: projectLocation($0), callSites: []) }
            } catch { return nil }
        }
    }
}
