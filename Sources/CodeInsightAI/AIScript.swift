import CodeInsightCore
import CodeInsightEngine
import CodeInsightGit
import Foundation

/// The `python` tool: runs a script the model wrote and gives back what it printed. The script
/// can call the other lookups and gets data where a direct call gets text, so it can loop over,
/// filter and join many results without each of them going through the model.
///
/// The interpreter is a process of its own per script (`cairn-ai script`, see
/// Helpers/cairn-ai/src/script.rs) that can do nothing but compute, print and ask for these
/// lookups. They run here, on the same snapshot and under the same rules as a direct call.
struct AIScript: Sendable {
    /// The `cairn-ai` helper.
    let executable: URL

    /// Characters of output that go to the model.
    var maxOutput = 16_000
    /// Seconds of the interpreter's own computing.
    var maxCompute = 10
    /// Seconds in all, lookups included.
    var maxSeconds = 120
    var maxMemory = 256 << 20
    var maxCalls = 2_000
    /// Bytes the lookups hand to one script.
    var maxData = 64 << 20
    static let maxMatches = 5_000
    /// Scripts can call `recall` where the model can.
    var recalls = false

    /// A lookup returns all it found or fails, and what it leaves out is said here.
    var spec: [String: Any] {
        [
            "name": "python",
            "description": """
            Run a Python script over the snapshot; what it prints comes back, up to \(maxOutput) characters. \
            It can call these functions, which take what the tools of the same names take and return data. \
            They return everything they found or raise ValueError saying why not:
            files(glob="*") -> [path]
            read(path, start_line=None, end_line=None, numbered=False) -> str: the whole file by default; \
            numbered=True puts "<line>\\t" before each line
            outline(path) -> [{name, kind, line, end_line, container}]: kind is a word such as fn (a Rust \
            function), function (in Swift methods too), method, struct, class, enum or property
            search(query, regex=False, path=None) -> [{path, line, text, symbol}]: one per match, text being \
            that line without its indentation, or 240 bytes around the match in a longer one; raises above \
            \(Self.maxMatches) matches
            symbol(name, path=None, line=None, relation="callers") -> {definitions: [{name, kind, path, line, \
            end_line, text}], related: [{name, path, line, end_line, text, lines, certainty}], answered_by, notes}: \
            related has the declarations that contain the calls, uses or implementations, or for callees those \
            called, with their whole source in text and the places themselves in lines; certainty is exact, \
            probable or possible, or unresolved for a callee with no known path; related is None where the \
            relation could not be looked up, and notes says why; text is None outside the project
            history(path, start_line=None, end_line=None) -> [{commit, date, message, lines, diff}], newest \
            first; commit is None for lines not committed yet
            changes(commit=None, base=None, path=None, query=None) -> [{commit, date, message}], or with commit \
            or base {commit, base, date, message, files: [{path, old_path, status, added, removed, diff}], \
            withheld}; diff is None for binary files, and for all files when the whole is above \
            \(AIChanges.maxScriptLines) lines\(recalls ? """

            recall(query=None) -> [{id, title, text, by, date, at, standing, cites}] for notes and [{id, question, \
            answer, date, at}] for questions: every match, best first; without a query all of them, as {id, title, \
            standing} and {id, question, date}
            """ : "")
            re, json, math, collections, itertools, functools and datetime are already imported. There are no \
            files, programs, network or other packages, and no yield or del. Every script starts from nothing. It may \
            compute for \(maxCompute) s, run for \(maxSeconds) s in all, use \(maxMemory >> 20) MB and make \
            \(maxCalls) calls. An error comes back as a traceback after what was printed until then.
            """,
            "schema": [
                "type": "object",
                "properties": ["code": ["type": "string", "description": "The script. Only what it prints is returned."]],
                "required": ["code"], "additionalProperties": false,
            ] as [String: Any],
        ]
    }

    private static let functions: [String: (all: [String], required: [String])] = [
        "files": (["glob"], []),
        "read": (["path", "start_line", "end_line", "numbered"], ["path"]),
        "outline": (["path"], ["path"]),
        "search": (["query", "regex", "path"], ["query"]),
        "symbol": (["name", "path", "line", "relation"], ["name"]),
        "history": (["path", "start_line", "end_line"], ["path"]),
        "changes": (["commit", "base", "path", "query"], []),
        "recall": (["query"], []),
    ]

    // MARK: Running

    /// What limits the answers a script got, which the model reads after its output.
    private struct Said {
        var usesIndex = false
        var skipped: Set<String> = []
    }

    func run(_ code: String, in snapshot: AISnapshot) async throws -> AITools.Outcome {
        guard !code.allSatisfy(\.isWhitespace) else { throw AIToolError("the script is empty") }
        // The interpreter stops itself and says what it printed; this is for one that does not.
        guard let ran = await AITools.withTimeout(Double(maxSeconds) + 30, { () -> Result<AITools.Outcome, AIToolError>? in
            do { return .success(try await execute(code, in: snapshot)) }
            catch { return .failure(error as? AIToolError ?? AIToolError("\(error)")) }
        }), let ran else { throw AIToolError("the script did not end within \(maxSeconds) s and was stopped") }
        return try ran.get()
    }

    private func execute(_ code: String, in snapshot: AISnapshot) async throws -> AITools.Outcome {
        let process = try ScriptProcess(executable)
        return try await withTaskCancellationHandler {
            process.send(try Self.json([
                "type": "run", "code": code, "functions": Self.functions.keys.filter { recalls || $0 != "recall" }.sorted(),
                "limits": ["compute_ms": maxCompute * 1000, "wall_ms": maxSeconds * 1000, "memory": maxMemory,
                           "calls": maxCalls, "output": maxOutput],
            ] as [String: Any]))
            var script = AIToolStep.Script(code: code)
            var given = 0
            var said = Said()
            for await line in process.lines {
                guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                if message["type"] as? String == "end" {
                    return outcome(of: message, script, given: given, said)
                }
                guard let id = message["id"] as? Int, let name = message["name"] as? String else { continue }
                let args = message["args"] as? [Any] ?? [], kwargs = message["kwargs"] as? [String: Any] ?? [:]
                script.calls.append(Self.written(name, args, kwargs))
                do {
                    let value = try await Self.value(of: name, args, kwargs, said: &said, in: snapshot)
                    given += value.count
                    guard given <= maxData else {
                        throw AIToolError("the functions returned more than \(maxData >> 20) MB to this script; look at less in one script")
                    }
                    process.send(Data(#"{"type":"return","id":\#(id),"value":"#.utf8) + value + Data("}".utf8))
                } catch {
                    process.send(try Self.json(["type": "return", "id": id, "error": "\(error)"] as [String: Any]))
                }
            }
            throw AIToolError("the script stopped without a result; it may have needed more than the \(maxMemory >> 20) MB it can use")
        } onCancel: {
            process.stop()
        }
    }

    private func outcome(
        of end: [String: Any], _ script: AIToolStep.Script, given: Int, _ said: Said
    ) -> AITools.Outcome {
        var script = script
        let output = end["output"] as? String ?? "", cut = end["cut"] as? Int ?? 0, error = end["error"] as? String
        script.failed = error != nil
        var parts: [String] = []
        if output.contains(where: { !$0.isWhitespace }) { parts.append(output.hasSuffix("\n") ? String(output.dropLast()) : output) }
        if cut > 0 { parts.append("… \(cut) more characters were printed and are left out here") }
        if let error { parts.append(error) }
        if parts.isEmpty { parts.append("(nothing was printed)") }
        let size = given < 10_000 ? "\(given) bytes" : given < 1_000_000 ? "\(given / 1000) KB" : String(format: "%.1f MB", Double(given) / 1e6)
        parts.append("(\(script.calls.count) function calls returned \(size) to the script"
            + (said.usesIndex ? "; some of what symbol returned is from Cairn's index, which matches by name" : "")
            + (said.skipped.isEmpty ? "" : "; " + AITools.skippedNote(said.skipped.sorted())) + ")")
        return AITools.Outcome(output: parts.joined(separator: "\n"), count: script.calls.count, kind: .script, script: script)
    }

    /// `search("trimAbove", path="Sources")`, for the trace.
    private static func written(_ name: String, _ args: [Any], _ kwargs: [String: Any]) -> String {
        func text(_ value: Any) -> String {
            guard let data = try? json(value) else { return "…" }
            let text = String(decoding: data, as: UTF8.self)
            return text.count > 80 ? String(text.prefix(80)) + "…" : text
        }
        return "\(name)(" + (args.map(text) + kwargs.sorted { $0.key < $1.key }.map { "\($0.key)=\(text($0.value))" })
            .joined(separator: ", ") + ")"
    }

    // MARK: The functions

    static func json(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
    }

    /// What a function returns, as JSON. Its arguments are bound as Python would bind them.
    private static func value(
        of name: String, _ args: [Any], _ kwargs: [String: Any], said: inout Said, in snapshot: AISnapshot
    ) async throws -> Data {
        guard let shape = functions[name] else { throw AIToolError("there is no function \(name)") }
        guard args.count <= shape.all.count else { throw AIToolError("\(name) takes \(shape.all.joined(separator: ", "))") }
        let values = try zip(shape.all, args).reduce(into: kwargs) { values, pair in
            guard values.updateValue(pair.1, forKey: pair.0) == nil else { throw AIToolError("\(name) got \(pair.0) twice") }
        }
        let arguments = try AITools.checked(values, for: name, shape)
        switch name {
        case "files":
            let glob = AITools.normalized(arguments.string("glob") ?? "*")
            return try json(glob.isEmpty ? snapshot.files : snapshot.files.filter { AITools.pathMatches($0, glob) })
        case "read":
            return try json(read(arguments, in: snapshot))
        case "outline":
            let items = try AITools.declarations(in: arguments.string("path") ?? "", snapshot).items
            return try json(items.map { item in
                ["name": item.name, "kind": item.kind, "line": item.lines.lowerBound, "end_line": item.lines.upperBound,
                 "container": item.parent.map { items[$0].name } ?? NSNull()] as [String: Any]
            })
        case "search":
            let found = try await AITools.matches(arguments.string("query") ?? "", isRegex: arguments.bool("regex"),
                                                  path: arguments.string("path"), limit: maxMatches, in: snapshot)
            guard !found.truncated, found.total <= maxMatches else {
                throw AIToolError("\(found.total)\(found.truncated ? " or more" : "") matches in \(found.perFile.count) files, "
                    + (found.truncated ? "and the search stopped before the end" : "more than \(maxMatches)")
                    + "; narrow it with a more specific query or path")
            }
            said.skipped.formUnion(found.skipped)
            return try json(found.hits.sorted { ($0.path, $0.line) < ($1.path, $1.line) }.map { hit in
                ["path": hit.path, "line": Int(hit.line), "text": hit.text, "symbol": hit.symbol ?? NSNull()] as [String: Any]
            })
        case "symbol":
            let found = try await AITools.symbol(
                arguments.string("name") ?? "", path: arguments.string("path"), line: arguments.int("line"),
                relation: arguments.string("relation"), step: 0, in: snapshot)
            guard let facts = found.symbol else { throw AIToolError(found.output) }
            if !facts.isExact { said.usesIndex = true }
            return try json(symbol(facts, in: snapshot))
        case "history":
            return try await history(arguments, in: snapshot)
        case "recall":
            guard let memory = snapshot.memory else { throw AIToolError("nothing is kept between questions here") }
            return try json(memory.found(arguments.string("query"), whole: true, in: snapshot))
        default:
            return try await AIChanges.json(arguments, in: snapshot)
        }
    }

    private static func read(_ arguments: AITools.Arguments, in snapshot: AISnapshot) throws -> String {
        let raw = AITools.normalized(arguments.string("path") ?? "")
        let source = try AITools.source(raw, in: snapshot)
        if source == nil, !snapshot.contains(raw), raw.isEmpty || snapshot.files.contains(where: { $0.hasPrefix(raw + "/") }) {
            throw AIToolError("\"\(raw)\" is a directory; files(\"\(raw)\") lists what is in it")
        }
        let path = try source.map { "@\($0.number)" } ?? AITools.file(raw, in: snapshot)
        let bytes = try source.flatMap { try snapshot.sources?.bytes(of: $0) } ?? snapshot.bytes(of: path)
        if bytes.prefix(8_192).contains(0) { throw AIToolError("\(path) is a binary file") }
        let start = arguments.int("start_line"), end = arguments.int("end_line"), isNumbered = arguments.bool("numbered")
        guard start != nil || end != nil || isNumbered else { return String(decoding: bytes, as: UTF8.self) }
        let table = LineTable(bytes: bytes)
        let count = AITools.lineCount(bytes, table)
        let first = max(start ?? 1, 1), last = min(end ?? count, count)
        guard first <= last else { throw AIToolError("\(path) has \(count) lines; there are none from \(first) to \(end ?? count)") }
        return (first...last).map { line in
            (isNumbered ? "\(line)\t" : "") + AITools.text(ofLine: line, bytes, table, shorten: false)
        }.joined(separator: "\n")
    }

    private static func symbol(_ facts: AITools.SymbolFacts, in snapshot: AISnapshot) throws -> [String: Any] {
        var files: [String: (index: ContentIndex, session: EngineSession, bytes: [UInt8])?] = [:]
        func file(_ path: String) -> (index: ContentIndex, session: EngineSession, bytes: [UInt8])? {
            if let known = files[path] { return known }
            let found = snapshot.contains(path) ? snapshot.indexed(path).flatMap { found in
                (try? snapshot.bytes(of: path)).map { (found.index, found.session, $0) }
            } : nil
            files[path] = .some(found)
            return found
        }
        func text(_ lines: ClosedRange<Int>, of path: String) -> Any {
            guard snapshot.contains(path), let bytes = file(path)?.bytes ?? (try? snapshot.bytes(of: path)) else { return NSNull() }
            let table = file(path)?.index.lineTable ?? LineTable(bytes: bytes)
            return lines.map { AITools.text(ofLine: $0, bytes, table, shorten: false) }.joined(separator: "\n")
        }
        func item(_ facet: DeclarationFacet, of path: String, _ index: ContentIndex, _ session: EngineSession) -> [String: Any] {
            let lines = AITools.lines(of: facet, in: index)
            return ["name": session.names.resolve(facet.nameID), "kind": AITools.kindName(facet.kind), "path": path,
                    "line": lines.lowerBound, "end_line": lines.upperBound, "text": text(lines, of: path)]
        }

        var definitions = facts.definitions.map { item($0.facet, of: $0.path, $0.index, $0.session) }
        if let (place, source) = facts.external {
            definitions.append(["name": NSNull(), "kind": NSNull(), "path": source.map { "@\($0.number)" } ?? place,
                                "line": source?.line ?? NSNull(), "end_line": NSNull(), "text": NSNull()])
        }
        // One entry per declaration, with every place in it.
        var related: [[String: Any]] = []
        var positions: [String: Int] = [:]
        for place in facts.related ?? [] {
            var entry: [String: Any] = [
                "name": place.name ?? NSNull(), "kind": NSNull(), "path": place.path ?? NSNull(), "line": place.line ?? NSNull(),
                "end_line": place.line ?? NSNull(), "text": NSNull(), "certainty": place.certainty,
            ]
            if let path = place.path, let line = place.line {
                if let (index, session, _) = file(path), let facet = AITools.innermost(at: place.offset, in: index) {
                    entry.merge(item(index.symbols[facet], of: path, index, session)) { $1 }
                } else {
                    entry["text"] = text(line...line, of: path)
                }
            }
            let lines = place.calledOn.isEmpty ? place.line.map { [$0] } ?? [] : place.calledOn
            let key = "\(entry["path"]!):\(entry["line"]!):\(entry["name"]!)"
            if let at = positions[key] {
                related[at]["lines"] = Array(Set(related[at]["lines"] as! [Int] + lines)).sorted()
                // The surest of its places says how sure it is that the declaration is related at all.
                let order = ["exact", "probable", "possible"]
                let known = related[at]["certainty"] as! String
                if (order.firstIndex(of: place.certainty) ?? .max) < (order.firstIndex(of: known) ?? .max) { related[at]["certainty"] = place.certainty }
            } else {
                entry["lines"] = lines
                positions[key] = related.count
                related.append(entry)
            }
        }
        return ["definitions": definitions, "related": facts.related == nil ? NSNull() : related,
                "answered_by": facts.isExact ? "language server" : "index", "notes": facts.notes]
    }

    private static func history(_ arguments: AITools.Arguments, in snapshot: AISnapshot) async throws -> Data {
        let blame = try await AITools.blame(arguments.string("path") ?? "", from: arguments.int("start_line"),
                                            to: arguments.int("end_line"), in: snapshot)
        let ran = await AITools.withTimeout(AITools.historyTimeout) { () -> Result<Data, Error>? in
            Result {
                var entries: [[String: Any]] = blame.uncommitted.isEmpty ? [] : [
                    ["commit": NSNull(), "date": NSNull(), "message": "not committed yet", "lines": blame.uncommitted, "diff": NSNull()],
                ]
                for (commit, lines) in blame.commits {
                    try Task.checkCancellation()
                    let change = try GitBlame.change(repositoryURL: snapshot.root, sha: commit.fullSHA, path: blame.path)
                    entries.append([
                        "commit": commit.shortSHA, "date": AITools.day(commit.date),
                        "message": AITools.messageBody(change.message).joined(separator: "\n"), "lines": lines,
                        "diff": AITools.diffLines(of: change, path: blame.path, current: blame.identifying(lines), limit: nil)
                            .joined(separator: "\n"),
                    ])
                }
                return try json(entries)
            }
        }
        guard case .some(.some(let result)) = ran else {
            throw AIToolError("the \(blame.commits.count) commits of these lines were not read within \(Int(AITools.historyTimeout)) s; ask about fewer lines")
        }
        return try result.get()
    }
}

/// A running `cairn-ai script`. It ends by itself: after its script, when its input closes, or at
/// a limit it was given.
private final class ScriptProcess: @unchecked Sendable {
    /// What it writes, line by line; ends with the process.
    let lines: AsyncStream<Data>
    private let process: Process
    private let input: FileHandle

    init(_ executable: URL) throws {
        process = Process()
        let stdin = Pipe(), stdout = Pipe()
        process.executableURL = executable
        process.arguments = ["script"]
        process.environment = [:]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        input = stdin.fileHandleForWriting
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw CocoaError(.executableLoad) }
        let (lines, continuation) = AsyncStream<Data>.makeStream()
        self.lines = lines
        let buffer = LineBuffer()
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            }
            for line in buffer.append(data) { continuation.yield(line) }
        }
        try process.run()
    }

    deinit { stop() }

    func send(_ message: Data) {
        // A process that is gone also ends `lines`, which says so.
        try? input.write(contentsOf: message + Data("\n".utf8))
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }
}

/// Used only by one pipe's handler, which runs once at a time.
private final class LineBuffer: @unchecked Sendable {
    private var data = Data()

    func append(_ more: Data) -> [Data] {
        data.append(more)
        guard more.contains(0x0A) else { return [] }
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false).map { Data($0) }
        data = lines.removeLast()
        return lines
    }
}
