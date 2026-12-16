import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import Foundation

// Run only against a dedicated Linux account containing Integration/project.
// Exercise the actual iOS SSH and index code, without storing credentials in an app.
@main struct RemoteCheck {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let args = CommandLine.arguments
        guard args.count == 7, let port = UInt16(args[2]) else {
            print("Expected host port user keyPath SHA256:fingerprint absoluteFixturePath")
            exit(2)
        }
        let key = try Data(contentsOf: URL(fileURLWithPath: args[4]))
        let snapshot = try SFTPSnapshot.capture(host: args[1], port: port, user: args[3], password: "",
            privateKey: key, fingerprint: args[5], root: args[6], rules: ProjectPathRules())
        let indexer = ProjectIndexer()
        let sessions = try indexer.prepareSnapshots(snapshot, into: ProjectIndexStore(), languages: snapshot.languages)
            .flatMap(indexer.completeSnapshot)
        print("SFTP files", snapshot.listFiles().count, "units", sessions.count)
        let analysis = RemoteAnalysis(snapshot: snapshot, sessions: sessions)
        analysis.enable()
        var failed = false
        for (path, expected) in [("python/main.py","calc.py"), ("typescript/main.ts","math.ts"),
                                 ("typescript/view.tsx","math.ts"), ("go/main.go","math.go"), ("rust/src/main.rs","src/math.rs")] {
            do {
                let prefix = try analysis.prefix(for: path)
                let file = String(path.dropFirst(prefix.isEmpty ? 0 : prefix.count + 1))
                print("starting", path, "prefix", prefix)
                let session = try await analysis.session(for: path)
                let again = try await analysis.session(for: path)
                guard session === again else { throw ExactError.unavailable("server not reused") }
                print(session.attribution.toolVersion, session.negotiatedCapabilities.rawValue)
                let bytes = try snapshot.readBytes(path: path)
                guard let offset = Data(bytes).range(of: Data("twice(".utf8))?.lowerBound else {
                    throw ExactError.invalidPath(path)
                }
                try await Task.detached {
                    let cancelled = ExactRequestBatch()
                    cancelled.cancel()
                    guard case .cancelled = try session.definition(file: file, byteOffset: offset, batch: cancelled)
                    else { throw ExactError.unavailable("cancelled request returned a result") }
                    let result = try session.definition(file: file, byteOffset: offset)
                    guard case .completed(let targets) = result, let target = targets.first?.location,
                          target.file.hasSuffix(expected) else { throw ExactError.unavailable("definition: \(result)") }
                    print("definition", target.file, target.line, target.column)
                    let refs = try session.references(file: file, byteOffset: offset, includeDeclaration: true) ?? []
                    print("references", refs.map(\.file))
                    guard refs.contains(where: { $0.file == file }) else { throw ExactError.unavailable("no caller reference") }
                    guard case .completed(let text?) = try session.hover(file: file, byteOffset: offset, batch: ExactRequestBatch()),
                          text.contains("twice") else { throw ExactError.unavailable("missing hover") }
                    print("hover", text.prefix(100))
                    if let item = try session.prepareCallHierarchy(file: target.file, byteOffset: target.byteOffset)?.first {
                        let incoming = try session.incomingCalls(item: item) ?? []
                        print("incoming", incoming.map(\.item.name))
                        guard let caller = incoming.first(where: { $0.item.name != "apply" && $0.item.name != "Apply" }),
                              let calls = try session.outgoingCalls(item: caller.item),
                              calls.contains(where: { $0.item.name == "twice" }) else {
                            throw ExactError.unavailable("missing incoming/outgoing relation")
                        }
                        print("outgoing", calls.map(\.item.name))
                    } else { throw ExactError.unavailable("call hierarchy missing") }
                    if path == "go/main.go" || path == "typescript/main.ts" {
                        let decl = try snapshot.readBytes(path: prefix + "/" + expected)
                        guard let iface = Data(decl).range(of: Data("Calculator".utf8))?.lowerBound,
                              let binding = Data(decl).range(of: Data("calculator".utf8))?.lowerBound,
                              case .completed(let resolved) = try session.typeDefinition(file: target.file, byteOffset: binding),
                              resolved.contains(where: { $0.location.byteOffset == iface }),
                              let implementations = try session.implementations(file: target.file, byteOffset: iface),
                              implementations.contains(where: { $0.file == expected && $0.line > resolved[0].location.line }) else {
                            throw ExactError.unavailable("type or implementation unresolved")
                        }
                        print("type", resolved[0].location, "implementations", implementations)
                    }
                }.value
                if path == "go/main.go" {
                    let pos = Data(bytes).range(of: Data("Println".utf8))!.lowerBound
                    guard case .completed(let results) = try session.definition(file: file, byteOffset: pos),
                          let dep = results.first?.location, dep.file.hasPrefix("/") else {
                        throw ExactError.unavailable("no standard library target")
                    }
                    let source = try await analysis.dependency(URL(fileURLWithPath: dep.file), for: path)
                    guard String(decoding: source, as: UTF8.self).contains("func Println(") else { throw ExactError.invalidPath(dep.file) }
                    print("dependency", dep.file, dep.line)
                }
                if path == "python/main.py" {
                    guard analysis.dependencyCommand(for: path)?.contains("python3 -m venv") == true else {
                        throw ExactError.unavailable("missing dependency suggestion")
                    }
                    session.close()
                    let replacement = try await analysis.session(for: path)
                    guard replacement !== session, case .completed(let hits) = try replacement.definition(file: file, byteOffset: offset),
                          hits.first?.location.file == expected else { throw ExactError.unavailable("closed server not replaced") }
                    print("replacement verified")
                }
                print("PASS", path)
            } catch {
                print("FAIL", path, error, error.localizedDescription)
                failed = true
            }
        }
        try await analysis.clearCache()
        print("cache cleared")
        if failed { exit(1) }
    }
}
