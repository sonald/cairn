#if os(macOS)
import CodeInsightAppModel
#endif
import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import CodeInsightGit
import CodeInsightReaderCore
import Darwin
import Foundation

#if os(macOS)
typealias AIAnalysis = ExactCoordinator
#else
typealias AIAnalysis = RemoteAnalysis
#endif

/// The snapshot a conversation reads: the one showing when it started. Every
/// tool reads only files in its file list, the dependency source that
/// `sources` numbered, and the documentation installed on this Mac; there are
/// no write or run tools. Only `web`, where the user turned it on, reaches
/// past this Mac.
public struct AISnapshot: Sendable {
    public let root: URL
    /// nil for the working tree.
    public let revision: String?
    public let id: SnapshotID?
    /// Without the files that usually hold secrets (see `mayHoldSecrets`).
    let files: [String]
    private let withheldCount: Int
    private let fileSet: Set<String>
    private var textSnapshot: (any Snapshot)?
    /// The project's whole text, for search. nil on another host, where each
    /// file that is not analyzed would be fetched; a journey fetches them.
    var projectText: (any Snapshot)? { root.isFileURL || isJourney ? textSnapshot : nil }
    /// The reader's own rules on what is part of the project.
    private var pathRules = ProjectPathRules()
    private(set) var isJourney = false
    var journeySource: (any Snapshot)? { isJourney ? textSnapshot : nil }

    /// Third-party definitions the tools showed; nil where they are not offered.
    public internal(set) var sources: AISources?
    #if os(macOS)
    /// nil without a documentation browser on this Mac.
    var docs: AIDocs?
    /// Only in the AI panel's conversations, and only once turned on.
    var web: AIWeb?
    /// Runs the model's Python scripts; only in the AI panel's conversations.
    var script: AIScript?
    #endif

    func forJourney() -> Self {
        var copy = self
        copy.isJourney = true
        copy.sources = nil
        #if os(macOS)
        copy.docs = nil
        copy.web = nil
        #endif
        return copy
    }

    private let source: DocumentLoader.ContentSource?
    private var sessions: [(EngineSession, QueryContext)]
    /// The window's exact analysis. It follows the reader, not the
    /// conversation, so every use checks what it covers now.
    private(set) var exact: AIAnalysis?

    /// For the turns of an ended conversation on another snapshot: enough to
    /// open what they cite, without keeping that snapshot's index alive.
    func withoutIndex() -> Self {
        var copy = self
        copy.sessions = []
        copy.exact = nil
        copy.textSnapshot = nil
        #if os(macOS)
        copy.web = nil
        #endif
        return copy
    }

    init(
        root: URL,
        revision: String?,
        id: SnapshotID?,
        files: [String],
        source: DocumentLoader.ContentSource?,
        sessions: [(EngineSession, QueryContext)],
        exact: AIAnalysis? = nil,
        text: (any Snapshot)? = nil,
        pathRules: ProjectPathRules = ProjectPathRules()
    ) {
        self.root = root.standardizedFileURL
        self.revision = revision
        self.id = id
        self.files = files.filter { !Self.mayHoldSecrets($0) }.sorted()
        withheldCount = files.count - self.files.count
        fileSet = Set(self.files)
        self.source = source
        self.sessions = sessions
        self.exact = exact
        textSnapshot = text
        self.pathRules = pathRules
    }

    #if os(macOS)
    /// nil until a project's file tree is showing. `documentation`: the
    /// browser installed on this Mac, if any.
    @MainActor
    public init?(model: AppModel, documentation: (any DocumentationSource)? = nil) {
        guard let tree = model.fileTree else { return nil }
        self.init(
            root: tree.root,
            revision: model.currentRevision,
            id: model.currentSnapshotID,
            files: tree.files.compactMap { $0.path(under: tree.root) },
            source: model.documentSource,
            sessions: model.querySessions,
            exact: model.exactCoordinator,
            text: model.projectSearch.textSnapshot,
            pathRules: model.pathRules
        )
        sources = AISources()
        // The language most of the project is in.
        let language = sessions.max { Self.searchedFileCount($0.0) < Self.searchedFileCount($1.0) }?.0.analysisProfile.language
        docs = documentation.map { AIDocs(source: $0, language: language) }
    }
    #endif

    public func url(of path: String) -> URL { root.appendingPathComponent(path) }

    func contains(_ path: String) -> Bool { fileSet.contains(path) }

    func isDirectory(_ path: String) -> Bool {
        !contains(path) && (path.isEmpty || files.contains { $0.hasPrefix(path + "/") })
    }

    /// Environment files, private keys and credential stores, by file name.
    /// They never reach a model on its own request. Code the reader selects
    /// is still sent, and templates such as `.env.example` stay readable.
    static func mayHoldSecrets(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        let suffix = (name as NSString).pathExtension
        if name == ".env" || name.hasPrefix(".env.") {
            return !["example", "sample", "template", "dist"].contains(suffix)
        }
        if ["json", "yml", "yaml", "toml", "ini"].contains(suffix),
           ["credentials", "application_default_credentials", "secrets", "service-account", "service_account"]
               .contains((name as NSString).deletingPathExtension) { return true }
        return ["env", "pem", "key", "p8", "p12", "pfx", "jks", "keystore"].contains(suffix)
            || [".envrc", ".netrc", ".npmrc", ".pypirc", ".git-credentials", ".htpasswd", "credentials",
                "id_rsa", "id_dsa", "id_ecdsa", "id_ecdsa_sk", "id_ed25519", "id_ed25519_sk"].contains(name)
    }

    /// Whether a past version of `path` stays from the model as well: a name
    /// that may hold secrets, or a path the reader's rules exclude.
    func withholds(_ path: String) -> Bool {
        var known: [String: Bool] = [:]
        return Self.mayHoldSecrets(path) || !pathRules.isEmpty && pathRules.exclusion(of: path, known: &known) != nil
    }

    /// For an answer that nothing is at `path`: the folder on the way there
    /// that the snapshot leaves out by its name, if that is why.
    func leftOutNote(_ path: String) -> String {
        guard revision == nil else { return "" }
        var directory = ""
        for component in path.split(separator: "/").map(String.init) {
            directory += directory.isEmpty ? component : "/" + component
            if ProjectPathRules.defaultSkippedDirectories.contains(component),
               !files.contains(where: { $0.hasPrefix(directory + "/") }) {
                return ", which leaves out folders named \(component) (build output or third-party code)"
            }
        }
        return ""
    }

    /// The snapshot file a citation names: the exact path, or the one file
    /// whose path ends with it (models often cite `File.swift:12`).
    public func resolve(cited: String) -> String? {
        let path = AITools.normalized(cited)
        if fileSet.contains(path) { return path }
        let suffix = "/" + path
        let matches = files.lazy.filter { $0.hasSuffix(suffix) }.prefix(2)
        return matches.count == 1 ? matches.first : nil
    }

    /// Where `line` (1-based) starts in the snapshot's copy of `path`.
    public func byteOffset(of path: String, line: Int) -> UInt32? {
        guard let starts = try? text(of: path).table.lineStarts else { return nil }
        return starts[min(max(line, 1), starts.count) - 1]
    }

    func text(of path: String) throws -> NumberedText { NumberedText(try bytes(of: path)) }

    /// The file's bytes as the snapshot has them: indexed source first, then
    /// the snapshot's own reader (a commit's blobs), then the working tree.
    func bytes(of path: String) throws -> [UInt8] {
        if Self.mayHoldSecrets(path) { throw AIToolError.withheld(path) }
        guard fileSet.contains(path) else { throw AIToolError("not a file in this snapshot: \(path)") }
        if let journeySource {
            if root.isFileURL && revision == nil { try checkLocation(path) }
            return try journeySource.readBytes(path: path)
        }
        for (session, _) in sessions {
            // A source that cannot be read back is an error, not a reason
            // to fall back to other bytes.
            if let captured = try session.capturedSource(atManifestPath: path) { return captured.bytes }
        }
        let url = url(of: path)
        if let source { return try source(url) }
        // Working tree: the name is in the snapshot, but refuse a path that
        // now leads outside the project through a symlink.
        try checkLocation(path)
        return Array(try Data(contentsOf: url))
    }

    private func checkLocation(_ path: String) throws {
        guard url(of: path).resolvingSymlinksInPath().path(under: root.resolvingSymlinksInPath()) != nil else {
            throw AIToolError("not a file in this snapshot: \(path)")
        }
    }

    var querySessions: [(EngineSession, QueryContext)] { sessions }

    var hasGit: Bool { root.isFileURL && FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path) }

    /// The index of `path` and the session that holds it.
    func indexed(_ path: String) -> (session: EngineSession, context: QueryContext, pathID: PathID, index: ContentIndex)? {
        for (session, context) in sessions {
            // ponytail: linear in the unit's files per lookup; a path map if large repos make it show.
            guard let file = session.manifest.files.first(where: { session.paths.resolve($0.pathID) == path }),
                  let index = session.contentForCLI(at: file.pathID)
            else { continue }
            return (session, context, file.pathID, index)
        }
        return nil
    }

    /// Every language's manifest lists the whole snapshot; only the files of
    /// its own unit are searched.
    static func searchedFileCount(_ source: any SnapshotContentSource) -> Int {
        source.manifest.files.count { source.searchIncludes(pathID: $0.pathID) }
    }

    /// What the model learns before its first tool call, so it does not
    /// spend rounds finding its way around.
    @MainActor
    func overview() -> String {
        let place = revision.map { "commit \($0.prefix(12))" } ?? "the working tree"
        #if os(macOS)
        let name = RemoteOrigin.displayName(for: root)
        #else
        let name = root.lastPathComponent
        #endif
        var lines = ["Project \(name), \(place), \(files.count) files. Git history: \(hasGit ? "available (history tool)" : "none, not a Git repository")."]
        var units: [LanguageID: [(line: String, files: Int)]] = [:]
        for (session, _) in sessions {
            let count = Self.searchedFileCount(session)
            guard count > 0 else { continue }
            let profile = session.analysisProfile
            let dir = session.paths.resolve(profile.projectRoot)
            let line = "\(profile.language) unit \(profile.projectUnitName) at \(dir.isEmpty ? "/" : dir + "/") (\(count) files)"
            units[profile.language, default: []].append((line, count))
        }
        let analyzed = units.sorted { $0.key.rawValue < $1.key.rawValue }.flatMap { language, units in
            units.count <= AITools.maxListedUnits ? units.map(\.line)
                : ["\(language) in \(units.count) units (\(units.reduce(0) { $0 + $1.files }) files)"]
        }
        if projectText != nil { lines.append("Search covers project text, including files without language analysis.") }
        let unavailable = projectText != nil ? "No symbol index: use search and read." : "No analyzed languages: search and symbol are unavailable; use read."
        lines.append(analyzed.isEmpty ? unavailable : "Analyzed: " + analyzed.joined(separator: "; ") + ".")
        lines.append("Exact analysis (language server): " + AITools.exactSummary(exact, snapshot: self) + ".")
        var directories: [String: Int] = [:]
        var topFiles: [String] = []
        for file in files {
            if let slash = file.firstIndex(of: "/") { directories[String(file[..<slash]), default: 0] += 1 } else { topFiles.append(file) }
        }
        let shownDirectories = directories.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        var top = shownDirectories.prefix(20).map { "\($0.key)/ (\($0.value))" } + topFiles.prefix(12)
        if shownDirectories.count > 20 || topFiles.count > 12 { top.append("…") }
        lines.append("Top level: " + top.joined(separator: ", ") + ".")
        if withheldCount > 0 { lines.append("Not listed or readable: \(withheldCount) files that may hold secrets (.env, keys, credentials).") }
        return lines.joined(separator: "\n")
    }
}

/// A file's text by line, as the tools number it: from 1, and without one more after a last newline.
struct NumberedText: Sendable {
    let bytes: [UInt8]
    let table: LineTable
    let count: Int

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
        table = LineTable(bytes: bytes)
        count = bytes.isEmpty ? 0 : table.lineStarts.count - (bytes.last == 0x0A ? 1 : 0)
    }

    var isBinary: Bool { bytes.prefix(8_192).contains(0) }

    func start(of line: Int) -> UInt32 { table.lineStarts[line - 1] }

    /// Past its newline.
    func end(of line: Int) -> UInt32 { line < table.lineStarts.count ? table.lineStarts[line] : UInt32(bytes.count) }

    /// The line without its newline; empty where there is none.
    subscript(line: Int) -> String {
        guard table.lineStarts.indices.contains(line - 1) else { return "" }
        return String(decoding: bytes[Int(start(of: line))..<Int(end(of: line))], as: UTF8.self).withoutNewline
    }

    func trimmed(_ line: Int) -> String { self[line].cut(to: AITools.maxLineLength).trimmingCharacters(in: .whitespaces) }
}

extension String {
    func cut(to length: Int) -> String { count > length ? prefix(length) + "…" : self }

    var withoutNewline: String {
        var text = self
        while text.hasSuffix("\n") || text.hasSuffix("\r") { text.removeLast() }
        return text
    }
}

struct AIToolError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }

    static func withheld(_ path: String) -> Self {
        Self("\(path) is withheld: files with this name may hold secrets")
    }
}

/// A tool call the model asked for.
public struct AIToolCall: Sendable {
    public let callID: String
    public let name: String
    /// The arguments object, as JSON.
    public let arguments: Data

    public init(callID: String, name: String, arguments: Data) {
        self.callID = callID
        self.name = name
        self.arguments = arguments
    }
}

/// One step of the trace shown under a question.
public struct AIToolStep: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case list, read, outline, search, callers, callees, references, implementations, history, changes, docs, webSearch, webOpen, script, unknown
    }

    /// A script the model wrote, and what it did, shown when the step is opened.
    public struct Script: Sendable, Equatable {
        public let code: String
        /// The functions it called, in order: `search("trimAbove", path="Sources")`.
        public internal(set) var calls: [String] = []
        /// It ended with an error; what it printed until then still counts.
        var failed = false
    }
    public let kind: Kind
    /// The path, query or name the step was about.
    public let subject: String
    /// Lines read, results found or functions called; nil when the step failed or is running.
    public internal(set) var count: Int? = nil
    public var script: Script? = nil

    /// Whether it looked at past versions, which have other files and lines than the snapshot.
    var readChanges: Bool { kind == .changes || script?.calls.contains { $0.hasPrefix("changes(") } == true }
}

/// Code a step points at, opened when the step is clicked.
public struct AIEvidence: Sendable, Equatable, Identifiable {
    public let id: String
    public let path: String
    public let startLine: Int
    public let endLine: Int
    /// The start line's byte offset, for opening the reader there.
    public let byteOffset: UInt32
    public let excerpt: String
    /// The trace step that read it, 1-based.
    public let step: Int
    /// The number in `AISnapshot.sources` when the code is not the
    /// project's; `path` is then only its label.
    public var source: Int? = nil
    /// Only read produces this proof, computed from the very bytes that
    /// supplied the numbered lines (not from the short preview).
    var readContentID: ContentID? = nil
    var lineEnds: [UInt32] = []
}

/// The model's four tools, one per question it asks of the code: what is
/// here (`read`), where is this text (`search`), what is this symbol and who
/// uses it (`symbol`), and why is this code like this (`history`). Each call
/// answers its question in one go: totals first, results grouped, a stated
/// reason for anything empty, and a `help:` line naming the next call.
/// Questions also get `outline`, what a file declares, `changes`, what commits
/// did (see `AIChanges`), `docs` where there is documentation (see `AIDocs`),
/// two for the web where the user turned it on (see `AIWeb`), and `python`,
/// scripts that call the same lookups and get data (see `AIScript`).
enum AITools {
    static let readWindow = 100
    static let maxReadLines = 200
    /// The most selected lines sent with a question.
    static let maxSelectionLines = 400
    static let maxLineLength = 300
    static let maxSearchHits = 50
    static let maxOutline = 300
    static let maxListed = 200
    static let maxRelations = 30
    static let maxDirectories = 40
    static let maxCandidates = 10
    /// A language with more units than this is described by their number: the
    /// overview goes out with every round, and the names of a monorepo's
    /// packages invite picking one that sounds right before searching.
    static let maxListedUnits = 8
    static let historyCommits = 8
    static let historyDiffs = 3
    static let maxDiffLines = 60
    static let maxMessageLines = 20
    static let exactTimeout: Double = 15
    static let historyTimeout: Double = 20
    static let excerptLines = 6

    static let parameters: [String: (all: [String], required: [String])] = [
        "read": (["path", "start_line", "end_line"], ["path"]),
        "outline": (["path"], ["path"]),
        "search": (["query", "regex", "path"], ["query"]),
        "symbol": (["name", "path", "line", "relation"], ["name"]),
        "history": (["path", "start_line", "end_line"], ["path"]),
        "changes": (["commit", "base", "path", "query"], []),
        "docs": (["query", "result"], []),
        "web_search": (["query"], ["query"]),
        "web_open": (["result"], ["result"]),
        "python": (["code"], ["code"]),
    ]
    static let relations = ["callers", "callees", "references", "implementations"]

    /// A tool as the helper sends it to the model. `parameters` says which of its own it needs.
    static func spec(
        _ name: String, _ description: String, _ properties: [String: [String: Any]], required: [String]? = nil
    ) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": properties, "additionalProperties": false]
        let required = required ?? parameters[name]?.required ?? []
        if !required.isEmpty { schema["required"] = required }
        return ["name": name, "description": description, "schema": schema]
    }

    static func text(_ meaning: String) -> [String: Any] { ["type": "string", "description": meaning] }
    static func integer(_ meaning: String) -> [String: Any] { ["type": "integer", "description": meaning] }

    static var specs: [[String: Any]] {
        [
            spec("read", "Read a file of the snapshot as numbered lines, \(readWindow) from start_line by default (set end_line for up to \(maxReadLines)), headed by the total line count and the symbol the first line is in. Given a directory (\"\" for the project root), lists its subdirectories with file counts and its files with line counts. Given a glob (**/*Panel*.swift), lists the files it matches.", [
                "path": text("Project-relative file or directory, or a glob."),
                "start_line": integer("First line, from 1."),
                "end_line": integer("Last line."),
            ]),
            spec("search", "Search the project's files for text; case-insensitive unless the query has an uppercase letter. Up to \(maxSearchHits) matches come back grouped by file, each with its line and, in analyzed source, its enclosing symbol; more come back as a count, the first match per file and the directories of the files left out, to narrow. Documentation and configuration files are searched too, after the source; a result that could cover only analyzed source says so.", [
                "query": text("Text to find, or a regular expression with regex."),
                "regex": ["type": "boolean", "description": "Treat query as a regular expression; ^ and $ match at line ends."],
                "path": text("Only files under this directory, or matching this glob (e.g. src/**/*.rs)."),
            ]),
            spec("symbol", "Look up a function, method, type or constant: its definition, signature and one relation, \(relations.joined(separator: ", ")) (default callers). With a name alone it finds the definitions by name; if several share it, call again with the path and line of the one you mean. path and line may also point at a use of the name, which finds what that use refers to. Answers come from the language server where it covers the file ([exact]), else from Cairn's index ([index]).", [
                "name": text("The symbol's name."),
                "path": text("File of the definition or of a use."),
                "line": integer("Line of the name in that file."),
                "relation": ["type": "string", "enum": relations],
            ]),
            spec("history", "Why lines are as they are: blames start_line–end_line of a file (the whole file by default) and groups the lines by the commit that last changed them, newest first, with each commit's date and full message, and for the newest \(historyDiffs) the change it made to those lines (against its first parent). Lines changed since the last commit are counted as uncommitted.", [
                "path": text("Project-relative file."),
                "start_line": integer("First line, from 1."),
                "end_line": integer("Last line."),
            ]),
        ]
    }

    /// Offered to questions only.
    static var outlineSpec: [String: Any] {
        spec("outline", "What a source file declares, in order: each declaration's first and last line, kind and name, indented under the one it is in; up to \(maxOutline). Only for files in the languages Cairn analyzes.",
             ["path": text("Project-relative file.")])
    }

    // MARK: Calls

    struct Arguments {
        let values: [String: Any]

        func string(_ key: String) -> String? {
            switch values[key] {
            case let value as String: value
            case let value as NSNumber: value.stringValue
            default: nil
            }
        }

        /// Empty where it was not given.
        func text(_ key: String) -> String { string(key) ?? "" }

        var path: String { normalized(text("path")) }

        func int(_ key: String) -> Int? {
            switch values[key] {
            case let value as NSNumber: value.intValue
            case let value as String: Int(value.trimmingCharacters(in: .whitespaces))
            default: nil
            }
        }

        func bool(_ key: String) -> Bool {
            switch values[key] {
            case let value as Bool: value
            case let value as NSNumber: value.boolValue
            case let value as String: value.lowercased() == "true"
            default: false
            }
        }
    }

    /// The arguments, or what is wrong with them: a misspelt parameter fails
    /// loudly instead of being ignored.
    static func arguments(of call: AIToolCall) throws(AIToolError) -> Arguments {
        guard let shape = parameters[call.name] else {
            let names = specs.compactMap { $0["name"] as? String }
            throw AIToolError("unknown tool \(call.name); the tools are \(names.joined(separator: ", "))")
        }
        let parsed: Any? = call.arguments.isEmpty ? [String: Any]() : try? JSONSerialization.jsonObject(with: call.arguments)
        guard let values = parsed as? [String: Any] else { throw AIToolError("the arguments are not a JSON object") }
        return try checked(values, for: call.name, shape)
    }

    static func checked(
        _ values: [String: Any], for name: String, _ shape: (all: [String], required: [String])
    ) throws(AIToolError) -> Arguments {
        let usage = shape.all.map { shape.required.contains($0) ? "\($0) (required)" : $0 }.joined(separator: ", ")
        if let unknown = values.keys.sorted().first(where: { !shape.all.contains($0) }) {
            throw AIToolError("unknown parameter \"\(unknown)\"; \(name) takes \(usage)")
        }
        if let missing = shape.required.first(where: { values[$0] == nil || values[$0] is NSNull }) {
            throw AIToolError("\(name) needs \(missing); it takes \(usage)")
        }
        return Arguments(values: values)
    }

    /// The step a call is about to take, shown while it runs.
    static func step(for call: AIToolCall, in snapshot: AISnapshot) -> AIToolStep {
        let arguments = (try? arguments(of: call)) ?? Arguments(values: [:])
        let path = arguments.path
        switch call.name {
        case "read":
            if let source = try? source(path, in: snapshot) { return AIToolStep(kind: .read, subject: source.label) }
            return AIToolStep(kind: snapshot.contains(path) ? .read : .list, subject: path)
        case "outline":
            return AIToolStep(kind: .outline, subject: path)
        case "search":
            return AIToolStep(kind: .search, subject: arguments.text("query"))
        case "symbol":
            return AIToolStep(kind: .init(rawValue: arguments.string("relation") ?? "callers") ?? .callers, subject: arguments.text("name"))
        case "history":
            let range = arguments.int("start_line").map { start in ":\(start)" + (arguments.int("end_line").map { "–\($0)" } ?? "") }
            return AIToolStep(kind: .history, subject: path + (range ?? ""))
        case "changes":
            let versions = [arguments.string("base"), arguments.string("commit")].compactMap { $0 }.joined(separator: "..")
            return AIToolStep(kind: .changes, subject: [versions, arguments.text("query"), path].filter { !$0.isEmpty }.joined(separator: " "))
        case "docs":
            var subject = arguments.text("query")
            #if os(macOS)
            if let result = arguments.int("result") { subject = snapshot.docs?.name(of: result) ?? "#\(result)" }
            #endif
            return AIToolStep(kind: .docs, subject: subject)
        case "web_search":
            return AIToolStep(kind: .webSearch, subject: arguments.text("query").trimmingCharacters(in: .whitespacesAndNewlines))
        case "web_open":
            var subject = arguments.string("result").map { "#\($0)" } ?? ""
            #if os(macOS)
            if let address = arguments.int("result").flatMap({ snapshot.web?.address(of: $0) }) { subject = address }
            #endif
            return AIToolStep(kind: .webOpen, subject: subject)
        case "python":
            let code = arguments.text("code")
            let first = code.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
            return AIToolStep(kind: .script, subject: first ?? "", script: .init(code: code))
        default:
            return AIToolStep(kind: .unknown, subject: call.name)
        }
    }

    /// Runs one call; failures come back as text for the model, never thrown.
    static func run(
        _ call: AIToolCall, step: Int, in snapshot: AISnapshot
    ) async -> (output: String, step: AIToolStep, evidence: [AIEvidence]) {
        var shown = self.step(for: call, in: snapshot)
        do {
            let arguments = try arguments(of: call)
            let (path, start, end) = (arguments.text("path"), arguments.int("start_line"), arguments.int("end_line"))
            let result: Outcome = switch call.name {
            case "read": try read(path, from: start, to: end, step: step, in: snapshot)
            case "search":
                try await search(arguments.text("query"), isRegex: arguments.bool("regex"), path: arguments.string("path"), in: snapshot)
            case "outline": try outline(path, in: snapshot)
            case "symbol":
                try await symbol(arguments.text("name"), path: arguments.string("path"), line: arguments.int("line"),
                                 relation: arguments.string("relation"), step: step, in: snapshot)
            case "history": try await history(path, from: start, to: end, step: step, in: snapshot)
            default: try await onMac(call.name, arguments, step: step, in: snapshot)
            }
            let kind = result.kind ?? shown.kind
            #if os(macOS)
            // Documentation and pages are public; the rest may not leave in a search.
            if let web = snapshot.web, ![.docs, .webSearch, .webOpen].contains(kind),
               result.evidence.first?.source.flatMap({ snapshot.sources?[$0] })?.isPublic != true { web.hasRead(result.output) }
            #endif
            shown = AIToolStep(kind: kind, subject: shown.subject, count: result.script?.failed == true ? nil : result.count,
                               script: result.script)
            return (result.output, shown, result.evidence)
        } catch {
            return ("error: \(error)", shown, [])
        }
    }

    /// The tools only a Mac offers, and only where there is what they need.
    private static func onMac(_ name: String, _ arguments: Arguments, step: Int, in snapshot: AISnapshot) async throws -> Outcome {
        #if os(macOS)
        switch name {
        case "changes": return try await AIChanges.run(arguments, in: snapshot)
        case "docs":
            if let docs = snapshot.docs {
                return try await docs.run(query: arguments.string("query"), result: arguments.int("result"), step: step, in: snapshot)
            }
        case "web_search": if let web = snapshot.web { return try await web.search(arguments.text("query")) }
        case "web_open": if let web = snapshot.web { return try await web.open(arguments.int("result"), step: step, in: snapshot) }
        default: if let script = snapshot.script { return try await script.run(arguments.text("code"), in: snapshot) }
        }
        #endif
        let reason = switch name {
        case "changes": "changes are not available here; use history"
        case "docs": "there is no documentation to look things up in here"
        case "python": "scripts cannot run here"
        default: "web search is not available here"
        }
        throw AIToolError(reason)
    }

    struct Outcome {
        var output: String
        var count: Int
        var evidence: [AIEvidence] = []
        var kind: AIToolStep.Kind?
        /// What `symbol` found, whole; nil when it found no such symbol.
        var symbol: SymbolFacts?
        var script: AIToolStep.Script?
    }

    /// Project-relative, without a leading `./` or `/` (models add both).
    static func normalized(_ path: String) -> String {
        var path = path.trimmingCharacters(in: .whitespaces)
        while path.hasPrefix("./") { path.removeFirst(2) }
        while path.hasPrefix("/") { path.removeFirst() }
        while path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// A snapshot file for `raw`, accepting a unique path suffix; otherwise
    /// an error naming files with the same base name.
    static func file(_ raw: String, in snapshot: AISnapshot) throws -> String {
        let path = normalized(raw)
        if snapshot.contains(path) { return path }
        if try source(path, in: snapshot) != nil { throw AIToolError("\(path) is outside the project; only read takes it") }
        if AISnapshot.mayHoldSecrets(path) { throw AIToolError.withheld(path) }
        if let resolved = snapshot.resolve(cited: path) { return resolved }
        let base = (path as NSString).lastPathComponent
        let similar = snapshot.files.filter { ($0 as NSString).lastPathComponent == base }.prefix(5)
        throw AIToolError("no file \(path) in this snapshot\(snapshot.leftOutNote(path))"
            + (similar.isEmpty ? "; read(\"\") lists the project" : "; files with that name: " + similar.joined(separator: ", ")))
    }

    /// `lines` up to `limit`, then one that says something of how many are left out.
    static func listed(_ lines: [String], limit: Int, _ rest: (Int) -> String) -> [String] {
        lines.count > limit ? lines.prefix(limit) + [rest(lines.count - limit)] : lines
    }

    // MARK: read

    /// The third-party source `path` names by number (`@1`); nil when it is a
    /// project path. A number no tool gave is an error.
    static func source(_ path: String, in snapshot: AISnapshot) throws -> AISource? {
        guard let sources = snapshot.sources, !snapshot.contains(path),
              let digits = path.wholeMatch(of: #/@(\d+)/#)?.1 else { return nil }
        guard let source = Int(digits).flatMap({ sources[$0] }) else {
            throw AIToolError("there is no \(path); such numbers come from tool results only")
        }
        return source
    }

    /// The project file or third-party source `path` names, which must be text.
    static func open(_ path: String, in snapshot: AISnapshot) throws -> (name: String, source: AISource?, text: NumberedText) {
        let source = try source(path, in: snapshot)
        let name = try source.map { "@\($0.number)" } ?? file(path, in: snapshot)
        let text = NumberedText(try source.flatMap { try snapshot.sources?.bytes(of: $0) } ?? snapshot.bytes(of: name))
        if text.isBinary { throw AIToolError("\(name) is a binary file") }
        return (name, source, text)
    }

    static func read(_ raw: String, from start: Int?, to end: Int?, step: Int, in snapshot: AISnapshot) throws -> Outcome {
        let path = normalized(raw)
        if snapshot.isDirectory(path) { return list(path, in: snapshot) }
        if !snapshot.contains(path), path.contains(where: { "*?".contains($0) }) { return matching(path, in: snapshot) }
        let (file, source, text) = try open(path, in: snapshot)
        guard text.count > 0 else { return Outcome(output: "\(file) is empty", count: 0, kind: .read) }
        let first = min(max(start ?? source?.line ?? 1, 1), text.count)
        var last = min(end.map { max($0, first) } ?? (first + readWindow - 1), first + maxReadLines - 1, text.count)
        // Journey evidence covers whole lines. Bound the tool response by
        // returning fewer lines, never by eliding the middle of a citation.
        if snapshot.isJourney {
            while last >= first, text.end(of: last) - text.start(of: first) > 32_768 { last -= 1 }
            guard last >= first else { throw AIToolError("Line \(first) is too large to cite. Choose another range.") }
        }
        let lines = (first...last).map { snapshot.isJourney ? text[$0] : text[$0].cut(to: maxLineLength) }
        var header = "\(file) · lines \(first)–\(last) of \(text.count)"
        if let source { header += source.docset == nil ? " · third-party: \(source.label)" : " · documentation: \(source.title)" }
        if let within = enclosing(file, offset: text.start(of: first), in: snapshot) { header += " · in \(within)" }
        let numbered = lines.enumerated().map { "\(first + $0.offset)\t\($0.element)" }.joined(separator: "\n")
        var output = header + "\n" + numbered
        #if os(macOS)
        if let source, let retrieved = source.retrieved {
            output = try AIWeb.json([
                "source": "web page", "number": file, "title": source.label, "url": source.path, "retrieved": retrieved,
                "lines": "\(first)-\(last) of \(text.count)", "text": numbered,
            ])
        }
        #endif
        if first > 1 || last < text.count {
            output += "\n(\(first - 1) lines above, \(text.count - last) below"
            output += last < text.count ? "; read(\"\(file)\", start_line: \(last + 1)) continues)" : ")"
        }
        var evidence = AIEvidence(
            id: "\(step):\(file):\(first)", path: source.map { $0.isPublic ? $0.title : $0.label } ?? file,
            startLine: first, endLine: last, byteOffset: text.start(of: first),
            excerpt: lines.prefix(excerptLines).joined(separator: "\n"), step: step, source: source?.number)
        if snapshot.isJourney {
            evidence.readContentID = .sha256(of: text.bytes)
            evidence.lineEnds = (first...last).map(text.end)
        }
        return Outcome(output: output, count: last - first + 1, evidence: [evidence], kind: .read)
    }

    /// The files a glob names.
    static func matching(_ glob: String, in snapshot: AISnapshot) -> Outcome {
        let found = snapshot.files.filter { pathMatches($0, glob) }
        guard !found.isEmpty else {
            return Outcome(output: "no file of the \(snapshot.files.count) in this snapshot matches \(glob)", count: 0, kind: .list)
        }
        let lines = listed(found.map { "  " + $0 }, limit: maxListed) { "… \($0) more; narrow the glob" }
        return Outcome(output: (["\(found.count) files match \(glob)"] + lines).joined(separator: "\n"), count: found.count, kind: .list)
    }

    static func list(_ directory: String, in snapshot: AISnapshot) -> Outcome {
        let prefix = directory.isEmpty ? "" : directory + "/"
        let inside = snapshot.files.lazy.filter { $0.hasPrefix(prefix) }.map { $0.dropFirst(prefix.count) }
        let directories = Dictionary(grouping: inside.filter { $0.contains("/") }) { $0.prefix { $0 != "/" } }.mapValues(\.count)
        let files = inside.filter { !$0.contains("/") }.map(String.init)
        let total = directories.values.reduce(files.count, +)
        var lines = directories.sorted { $0.key < $1.key }.prefix(maxListed).map { "  \($0.key)/  \($0.value) files" }
        lines += files.prefix(max(0, maxListed - directories.count)).map { name in
            let text = try? snapshot.text(of: prefix + name)
            return "  \(name)" + (text.map { $0.isBinary ? "  binary" : "  \($0.count) lines" } ?? "")
        }
        let left = directories.count + files.count - lines.count
        if left > 0 { lines.append("… \(left) more entries") }
        let heading = "\(directory.isEmpty ? "the project root" : prefix): \(directories.count) directories, \(files.count) files (\(total) files in all)"
        return Outcome(output: ([heading] + lines).joined(separator: "\n"), count: total, kind: .list)
    }

    /// The innermost declaration around `offset`, with its parents, e.g.
    /// `impl Parser › fn parse (lines 110–260)`.
    static func enclosing(_ path: String, offset: UInt32, in snapshot: AISnapshot) -> String? {
        guard let (session, _, _, index) = snapshot.indexed(path) else { return nil }
        return innermost(at: offset, in: index).map { describe($0, in: index, session: session, withLines: true) }
    }

    static func innermost(at offset: UInt32, in index: ContentIndex) -> Int? {
        func length(_ at: Int) -> UInt32 { index.symbols[at].range.upperBound - index.symbols[at].range.lowerBound }
        return index.symbols.indices.filter {
            index.symbols[$0].range.lowerBound <= offset && offset < index.symbols[$0].range.upperBound
        }.min { length($0) < length($1) }
    }

    static func describe(_ facetIndex: Int, in index: ContentIndex, session: EngineSession, withLines: Bool) -> String {
        var chain: [String] = []
        var current: Int? = facetIndex
        while let at = current, index.symbols.indices.contains(at), chain.count < 3 {
            let facet = index.symbols[at]
            chain.insert("\(kindName(facet.kind)) \(session.names.resolve(facet.nameID))", at: 0)
            current = facet.parentFacetIndex.map(Int.init)
        }
        let lines = lines(of: index.symbols[facetIndex], in: index)
        return chain.joined(separator: " › ") + (withLines ? " (lines \(lines.lowerBound)–\(lines.upperBound))" : "")
    }

    // MARK: outline

    /// What `raw` declares, outermost first, each with its lines and its parent's place in the list.
    static func declarations(in raw: String, _ snapshot: AISnapshot)
        throws -> (path: String, items: [(name: String, kind: String, lines: ClosedRange<Int>, parent: Int?)]) {
        let path = try file(raw, in: snapshot)
        guard let (session, _, _, index) = snapshot.indexed(path) else {
            throw AIToolError("Cairn has not analyzed \(path), so it does not know its declarations; read or search it")
        }
        let order = index.symbols.indices.sorted {
            let one = index.symbols[$0].range, other = index.symbols[$1].range
            return (one.lowerBound, other.upperBound) < (other.lowerBound, one.upperBound)
        }
        let places = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        return (path, order.map { at in
            let facet = index.symbols[at]
            return (session.names.resolve(facet.nameID), kindName(facet.kind), lines(of: facet, in: index),
                    facet.parentFacetIndex.flatMap { places[Int($0)] })
        })
    }

    static func lines(of facet: DeclarationFacet, in index: ContentIndex) -> ClosedRange<Int> {
        let first = index.lineTable.lineColumn(at: facet.range.lowerBound).map { Int($0.line) } ?? 1
        let last = index.lineTable.lineColumn(at: max(facet.range.upperBound, 1) - 1).map { Int($0.line) } ?? first
        return first...max(first, last)
    }

    static func outline(_ raw: String, in snapshot: AISnapshot) throws -> Outcome {
        let (path, items) = try declarations(in: raw, snapshot)
        var depths: [Int] = []
        let lines = items.map { item in
            depths.append(item.parent.flatMap { $0 < depths.count ? depths[$0] + 1 : nil } ?? 0)
            return String(repeating: "  ", count: depths.last! + 1) + "\(item.lines.lowerBound)–\(item.lines.upperBound)\t\(item.kind) \(item.name)"
        }
        let shown = listed(lines, limit: maxOutline) { "… \($0) more, further down the file" }
        return Outcome(output: (["\(path) · \(items.count) declarations"] + shown).joined(separator: "\n"), count: items.count)
    }

    /// `rustFn` → `fn`, `typescriptInterface` → `interface`.
    static func kindName(_ kind: DeclarationKind) -> String {
        var name = "\(kind)"
        for prefix in ["typescript", "python", "swift", "rust", "go"] where name.hasPrefix(prefix) {
            name.removeFirst(prefix.count)
            break
        }
        return name.prefix(1).lowercased() + name.dropFirst()
    }

    // MARK: search

    /// Every match counted, and up to `limit` of them (one more when there are more).
    struct Matches {
        typealias Hit = (path: String, line: UInt32, symbol: String?, text: String)
        let filter: String?
        var perFile: [String: Int] = [:]
        var firsts: [String: Hit] = [:]
        var hits: [Hit] = []
        var total = 0
        /// The search stopped early: the counts are lower bounds.
        var truncated = false
        /// Too large (or not UTF-8) for a regular expression, so not searched.
        var skipped: [String] = []
        var searched = 0
        var analyzed: Set<String> = []
    }

    static func matches(
        _ query: String, isRegex: Bool, path filter: String?, limit: Int, in snapshot: AISnapshot
    ) async throws -> Matches {
        guard !query.isEmpty else { throw AIToolError("empty query") }
        let sessions = snapshot.querySessions
        guard !sessions.isEmpty || snapshot.projectText != nil else {
            throw AIToolError("no source files are analyzed (yet), so there is nothing to search; use read")
        }
        let caseSensitive = query.contains { $0.isUppercase }
        // One term: the search panel's syntax, where a space or a colon has a meaning, is not in play.
        // ^ and $ match at every line, as in grep.
        guard !isRegex || (try? NSRegularExpression(pattern: query)) != nil else {
            throw AIToolError("\"\(query)\" is not a valid regular expression")
        }
        var parsed = ProjectSearchQuery(includes: [[isRegex ? .init(text: "(?m)" + query, kind: .regex) : .init(text: query, kind: .phrase)]])
        let filter = filter.map(normalized).flatMap { $0.isEmpty ? nil : $0 }
        // Other directories need not be read, which takes time and counts toward the engine's limits.
        if let directory = filter.flatMap(fixedDirectory) { parsed.includeGlobs = ["/" + directory] }
        var found = Matches(filter: filter)
        // The index knows the symbols and keeps the bytes it read; the
        // project's other text comes from the snapshot.
        typealias Search = (source: any SnapshotContentSource, start: () throws -> AsyncThrowingStream<SearchBatch, Error>)
        var searches: [Search] = []
        for (session, context) in snapshot.journeySource == nil ? sessions : [] {
            searches.append((session, {
                try session.search(parsed, caseSensitive: caseSensitive, wholeWord: false, isRegex: isRegex, context: context)
            }))
            for file in session.manifest.files where session.searchIncludes(pathID: file.pathID) {
                found.analyzed.insert(session.paths.resolve(file.pathID))
            }
        }
        if let tree = snapshot.projectText {
            let source = try await ProjectTextSource(snapshot: tree, excluding: found.analyzed)
            let context = QueryContext(snapshotID: tree.snapshotID,
                analysisProfileID: AnalysisProfileID(rawValue: tree.snapshotID.rawValue), generation: 0)
            searches.append((source, {
                try SnapshotSearchService(source: source).search(
                    parsed, caseSensitive: caseSensitive, wholeWord: false, isRegex: isRegex, context: context)
            }))
        }
        for (source, start) in searches {
            found.searched += AISnapshot.searchedFileCount(source)
            for try await batch in try start() {
                if batch.isFinal, batch.completeness == .truncated {
                    let missed = batch.truncatedPathIDs.compactMap(source.path).filter { path in
                        snapshot.contains(path) && filter.map { pathMatches(path, $0) } ?? true
                    }
                    // A regular expression is not tried on very large files; that is not the search ending early.
                    if batch.truncatedPathIDs.count == batch.regexSkippedPathCount {
                        found.skipped += missed.sorted()
                    } else if !missed.isEmpty {
                        found.truncated = true
                    }
                }
                for (pathID, matches) in batch.matchesByPath {
                    guard let path = source.path(for: pathID), snapshot.contains(path) else { continue }
                    guard filter.map({ pathMatches(path, $0) }) ?? true else { continue }
                    found.perFile[path, default: 0] += matches.count
                    found.total += matches.count
                    for match in matches {
                        let isFirst = found.firsts[path].map { match.line < $0.line } ?? true
                        guard isFirst || found.hits.count <= limit else { continue }
                        let text = match.lineText.trimmingCharacters(in: .whitespaces).cut(to: maxLineLength)
                        let hit: Matches.Hit = (path, match.line, match.symbolName, text)
                        if isFirst { found.firsts[path] = hit }
                        if found.hits.count <= limit { found.hits.append(hit) }
                    }
                }
            }
        }
        return found
    }

    static func search(_ query: String, isRegex: Bool, path filter: String?, in snapshot: AISnapshot) async throws -> Outcome {
        let found = try await matches(query, isRegex: isRegex, path: filter, limit: maxSearchHits, in: snapshot)
        let scope = found.filter.map { " under \($0)" } ?? ""
        if found.total == 0, let filter = found.filter, !snapshot.files.contains(where: { pathMatches($0, filter) }) {
            return Outcome(output: "nothing was searched: no file is under \(filter) in this snapshot\(snapshot.leftOutNote(filter))", count: 0)
        }
        let lowerBound = (found.truncated ? " (the search stopped early; counts are lower bounds)" : "")
            + (found.skipped.isEmpty ? "" : " (\(skippedNote(found.skipped)))")
        guard found.total > 0 else {
            return Outcome(output: "no matches for \"\(query)\"" + (snapshot.projectText != nil
                ? " in \(found.searched) project files\(scope)\(lowerBound)"
                : "\(scope) in the \(found.searched) analyzed source files\(lowerBound). "
                    + "Non-source files (Markdown, JSON, config) are not searched; read them."), count: 0)
        }
        /// Analyzed source goes before the rest, such as lock files.
        func rank(_ path: String) -> Int { found.analyzed.contains(path) ? 0 : 1 }
        func shown(_ hit: Matches.Hit, _ text: String) -> String {
            "\(hit.line)\t" + (hit.symbol.map { "[\($0)] " } ?? "") + text
        }
        var lines = ["\(found.total) matches in \(found.perFile.count) files for \"\(query)\"\(scope)\(lowerBound)"]
        if found.total <= maxSearchHits {
            let hits = Dictionary(grouping: found.hits, by: \.path)
            for path in hits.keys.sorted(by: { (rank($0), $0) < (rank($1), $1) }) {
                lines.append("\(path) (\(found.perFile[path] ?? 0))")
                lines += hits[path]!.sorted { $0.line < $1.line }.map { "  " + shown($0, $0.text) }
            }
            lines.append("help: read(path, start_line) shows a match in context; symbol(name) gives a definition and its callers")
        } else {
            lines[0] += " — too many to list. Matches per file, most first, each with its first match:"
            let files = found.perFile.sorted { (rank($0.key), -$0.value, $0.key) < (rank($1.key), -$1.value, $1.key) }
            lines += listed(files.map { path, count in
                "  \(path)  \(count)" + (found.firsts[path].map { "  · " + shown($0, String($0.text.prefix(120))) } ?? "")
            }, limit: maxRelations) { "  … \($0) more files: " + directories(of: files.dropFirst(maxRelations).map(\.key)) }
            lines.append("help: narrow it with a more specific query, regex: true, or path: \"some/dir\"")
        }
        return Outcome(output: lines.joined(separator: "\n"), count: found.total)
    }

    /// How many of `paths` each directory has, as deep as fits. A list cut to the files with the most
    /// matches can leave out the only one that answers; this still says where to look.
    static func directories(of paths: [String]) -> String {
        let parents = paths.map { $0.split(separator: "/").dropLast() }
        var counts: [String: Int] = [:]
        for depth in 1...max(1, parents.map(\.count).max() ?? 1) {
            let deeper = Dictionary(parents.map { ($0.isEmpty ? "." : $0.prefix(depth).joined(separator: "/"), 1) }, uniquingKeysWith: +)
            guard depth == 1 || deeper.count <= maxDirectories else { break }
            counts = deeper
        }
        let all = counts.sorted { $0.key < $1.key }.map { "\($0.key)/ \($0.value)" }
        return listed(all, limit: maxDirectories) { "… \($0) more directories" }.joined(separator: ", ")
    }

    /// A directory prefix, or a glob when the filter has glob characters.
    static func pathMatches(_ path: String, _ filter: String) -> Bool {
        if filter.contains(where: { "*?[".contains($0) }) {
            // `**/` also matches no directory at all, as in .gitignore.
            let globs = [filter, filter.replacingOccurrences(of: "**/", with: "")]
            return globs.contains { fnmatch($0, path, 0) == 0 }
        }
        return path == filter || path.hasPrefix(filter + "/")
    }

    static func skippedNote(_ paths: [String]) -> String {
        "not searched, as a regular expression needs UTF-8 text of at most 4 MB: \(paths.prefix(5).joined(separator: ", "))"
            + (paths.count > 5 ? " and \(paths.count - 5) more" : "")
    }

    /// The path or directory every match of `filter` is or lies under; nil when it names none.
    static func fixedDirectory(of filter: String) -> String? {
        guard !filter.contains(where: { "\\{}".contains($0) }) else { return nil }
        let fixed = filter.split(separator: "/").prefix { !$0.contains(where: { "*?[".contains($0) }) }
        return fixed.isEmpty ? nil : fixed.joined(separator: "/")
    }

    // MARK: Exact analysis

    /// A function that calls or is called, or a use or an implementation, as a language server gave it.
    struct ExactRelation: Sendable {
        var name: String?
        let location: ExactLocation
        var callSites: [ExactLocation] = []
    }

    enum ExactRelations: Sendable { case found([ExactRelation]), notApplicable, unsupported }

    /// Why exact analysis cannot answer for a path in this conversation's snapshot, or what answers when it can.
    enum ExactScope {
        case covered(ExactUnit)
        case unused(String)
    }

    #if os(macOS)
    /// The window's exact analysis, as `symbol` asks it; the iOS app has its own, for a remote host. nil is no answer.
    struct ExactUnit: Sendable {
        let exact: ExactCoordinator
        let coverage: ExactCoordinator.Coverage
        var provider: String { coverage.provider }

        func heading() async -> String {
            let limits = (await exact.analysisEnvironment?.limitations ?? []).map(\.displayName).sorted()
            return "[exact · \(provider)" + (coverage.unitPrefix.isEmpty ? "" : " · unit \(coverage.unitName)")
                + (limits.isEmpty ? "" : " · " + limits.joined(separator: ", ") + "; answers that go through dependencies may be missing") + "]"
        }

        func definition(file: String, offset: UInt32) async -> [ExactLocation]? {
            guard case .completed(let entries) = await exact.definition(file: file, byteOffset: offset, generation: coverage.generation)
            else { return nil }
            return entries.map(\.location)
        }

        func hover(file: String, offset: UInt32, batch: ExactRequestBatch) async -> String? {
            guard case .completed(let text, _) = await exact.hover(
                file: file, byteOffset: offset, generation: coverage.generation, batch: batch) else { return nil }
            return text
        }

        func relations(file: String, offset: UInt32, relation: String, batch: ExactRequestBatch) async -> ExactRelations? {
            let direction: RelationTreeModel.Direction = switch relation {
            case "callees": .calls
            case "references": .references
            case "implementations": .implementations
            default: .callers
            }
            return switch await exact.relations(file: file, byteOffset: offset, item: nil, direction: direction,
                                                generation: coverage.generation, batch: batch) {
            case .relations(let found, _, _):
                .found(found.map { ExactRelation(name: $0.name, location: $0.location, callSites: $0.callSites) })
            case .notApplicable: .notApplicable
            case .unsupported: .unsupported
            case nil: nil
            }
        }

        func dependencyReader() async -> DependencyReader? { await exact.dependencyReader(for: coverage) }
    }

    @MainActor
    static func exactScope(for path: String?, in snapshot: AISnapshot) -> ExactScope {
        guard let exact = snapshot.exact else { return .unused("exact analysis is not available here") }
        switch exact.readiness {
        case .off(let reason), .unavailable(let reason):
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            return .unused("exact analysis is unavailable: " + reason.replacingOccurrences(of: home, with: "~"))
        case .preparing where !exact.acceptsRequests: return .unused("exact analysis is still preparing")
        case .preparing, .ready: break
        }
        guard let coverage = exact.coverage else { return .unused("exact analysis is still preparing") }
        // Snapshot IDs are fresh per capture, so the reader's generation,
        // which every switch and refresh advances, says whether exact
        // analysis still serves this conversation's snapshot.
        guard snapshot.querySessions.contains(where: { $0.1.generation == coverage.generation }) else {
            return .unused("exact analysis has moved on to another snapshot the reader switched to")
        }
        if let path, !coverage.unitPrefix.isEmpty, !path.hasPrefix(coverage.unitPrefix + "/") {
            return .unused("exact analysis covers analysis unit \(coverage.unitName) (\(coverage.unitPrefix)/) only, which this file is outside")
        }
        return .covered(ExactUnit(exact: exact, coverage: coverage))
    }

    @MainActor
    static func exactSummary(_ exact: ExactCoordinator?, snapshot: AISnapshot) -> String {
        switch exactScope(for: nil, in: snapshot) {
        case .covered(let exact):
            let coverage = exact.coverage
            let unit = coverage.unitPrefix.isEmpty ? "the whole project" : "unit \(coverage.unitName) (\(coverage.unitPrefix)/)"
            return "ready with \(coverage.provider), covering \(unit); elsewhere symbol answers from the index"
        case .unused(let reason):
            return reason.replacingOccurrences(of: "exact analysis ", with: "") + "; symbol answers from the index"
        }
    }
    #endif

    /// Git's answer, or an error saying `late` instead of one.
    static func git<T: Sendable>(orLate late: String, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        let ran = await withTimeout(historyTimeout) { () -> Result<T, Error>? in Result { try work() } }
        guard case .some(.some(let result)) = ran else { throw AIToolError(late) }
        return try result.get()
    }

    /// `work`, or nil after `seconds`. The work is not awaited past that:
    /// a language server or a blame cannot be interrupted midway.
    static func withTimeout<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async -> T?) async -> T?? {
        let stream = AsyncStream<T??> { continuation in
            let worker = Task {
                continuation.yield(.some(await work()))
                continuation.finish()
            }
            let timer = Task {
                try? await Task.sleep(for: .seconds(seconds))
                continuation.yield(.none)
                continuation.finish()
            }
            continuation.onTermination = { _ in
                worker.cancel()
                timer.cancel()
            }
        }
        for await value in stream { return value }
        return .none
    }

    /// An absolute location outside the project, without the user's home
    /// directory: from the package directory on where there is one.
    static func outsidePath(_ file: String) -> String {
        // Package roots: `…/node_modules/pkg/…`, `…/registry/src/<index>/crate-1.0/…`.
        for (marker, skip) in [("/node_modules/", 0), ("/site-packages/", 0), ("/pkg/mod/", 0),
                               ("/registry/src/", 1), ("/rustlib/src/rust/", 0)] {
            if let range = file.range(of: marker, options: .backwards) {
                let rest = file[range.upperBound...].split(separator: "/").dropFirst(skip)
                if !rest.isEmpty { return rest.joined(separator: "/") }
            }
        }
        // Standard libraries: `…/lib/python3.12/json/decoder.py`, `…/go/src/fmt/print.go`.
        for (marker, prefix) in [("/lib/python3", "python3"), ("/libexec/src/", "go/"), ("/go/src/", "go/")] {
            if let range = file.range(of: marker, options: .backwards) { return prefix + file[range.upperBound...] }
        }
        #if os(iOS)
        return (file as NSString).lastPathComponent
        #else
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return file.hasPrefix(home + "/") ? "~" + file.dropFirst(home.count) : (file as NSString).lastPathComponent
        #endif
    }

    // MARK: symbol

    struct Definition {
        let session: EngineSession
        let context: QueryContext
        let path: String
        let pathID: PathID
        let facetIndex: Int
        let index: ContentIndex

        /// nil when `target` is not a declaration the session has.
        init?(_ target: SymbolOccurrenceID, _ session: EngineSession, _ context: QueryContext) {
            self.init(target.pathID, Int(target.localIndex), session, context)
            if target.localKind != .declarationFacet { return nil }
        }

        init?(_ pathID: PathID, _ facetIndex: Int, _ session: EngineSession, _ context: QueryContext) {
            guard let index = session.contentForCLI(at: pathID), index.symbols.indices.contains(facetIndex) else { return nil }
            (self.session, self.context, self.path) = (session, context, session.paths.resolve(pathID))
            (self.pathID, self.facetIndex, self.index) = (pathID, facetIndex, index)
        }

        var facet: DeclarationFacet { index.symbols[facetIndex] }
        var line: Int { index.lineTable.lineColumn(at: facet.nameRange.lowerBound).map { Int($0.line) } ?? 1 }
        var occurrence: SymbolOccurrenceID {
            SymbolOccurrenceID(snapshotID: session.snapshotID, pathID: pathID, localKind: .declarationFacet,
                               localIndex: UInt32(facetIndex))
        }

        func described(withLines: Bool) -> String { describe(facetIndex, in: index, session: session, withLines: withLines) }
    }

    /// What `symbol` found, whole, before it is cut and laid out.
    struct SymbolFacts {
        var definitions: [Definition]
        /// A definition outside the project: where, and its number in `AISnapshot.sources` when it can be read.
        var external: (place: String, source: AISource?)?
        /// nil when the relation was not looked up.
        var related: [RelatedPlace]?
        var isExact = false
        var notes: [String] = []
    }

    /// A call, a use or an implementation; or, for callees, what is called.
    struct RelatedPlace {
        var path: String?
        var line: Int?
        var offset: UInt32 = 0
        /// Who the answer says calls it, or what is called.
        var name: String?
        var certainty = "exact"
        /// What the answer says of it, before its code.
        var label = ""
        /// For callees: the lines that call it.
        var calledOn: [Int] = []
    }

    /// The lines that go to the model, how many places there are, and all of them; nil when not looked up.
    typealias Related = (lines: [String], count: Int, places: [RelatedPlace]?)

    static func symbol(
        _ rawName: String, path rawPath: String?, line: Int?, relation rawRelation: String?, step: Int, in snapshot: AISnapshot
    ) async throws -> Outcome {
        let name = bareName(rawName), relation = rawRelation ?? "callers"
        guard !name.isEmpty else { throw AIToolError("empty name") }
        guard relations.contains(relation) else {
            throw AIToolError("unknown relation \"\(relation)\"; it is one of \(relations.joined(separator: ", "))")
        }
        if line != nil, rawPath == nil { throw AIToolError("line needs path") }
        guard !snapshot.querySessions.isEmpty else {
            throw AIToolError("no source files are analyzed (yet); use search or read")
        }
        let path = try rawPath.map { try file($0, in: snapshot) }
        let kind = AIToolStep.Kind(rawValue: relation)
        var notes: [String] = []

        /// More than one may be meant, and neither the index nor Cairn can tell which.
        func ambiguous(_ candidates: [Definition], _ heading: String) -> Outcome {
            let lines = listed(candidates.map { "  \($0.path):\($0.line)  \($0.described(withLines: false))" }, limit: maxCandidates) {
                "  … \($0) more"
            }
            return Outcome(
                output: ([heading + "; call again with the path and line of the one you mean:"] + lines).joined(separator: "\n"),
                count: candidates.count, kind: kind,
                symbol: SymbolFacts(definitions: candidates, notes: notes
                    + ["\(relation) not looked up: \(candidates.count) definitions are named \"\(name)\""]))
        }

        // Where the language server is asked: the definition's name, or the
        // use the model pointed at.
        var query: (path: String, offset: UInt32)?
        var definition: Definition?
        var candidates: [Definition] = []
        if let path, let line {
            let located = try locate(name, near: line, in: snapshot.text(of: path))
            if located.line != line { notes.append("\"\(name)\" is on line \(located.line), not \(line)") }
            query = (path, located.offset)
            definition = definitionAt(path, offset: located.offset, name: name, in: snapshot)
        } else {
            candidates = definitions(named: name, in: snapshot).filter { path == nil || $0.path == path }
            if candidates.count == 1 { definition = candidates[0] }
            query = definition.map { ($0.path, $0.facet.nameRange.lowerBound) }
        }

        let scope = await exactScope(for: query?.path, in: snapshot)
        var external: (place: String, source: AISource?)?
        if definition == nil, let query, case .covered(let exact) = scope {
            // A use: ask the server what it refers to.
            let targets = await withTimeout(exactTimeout) { await exact.definition(file: query.path, offset: query.offset) } ?? nil
            if targets?.isEmpty == true { notes.append("the language server found no definition for this use") }
            if let target = targets?.first {
                if exactLocationIsInDependency(target.file) {
                    external = await outside(target, from: exact, in: snapshot)
                } else if snapshot.contains(target.file) {
                    definition = definitionAt(target.file, offset: UInt32(target.byteOffset), name: nil, in: snapshot)
                    if definition == nil { external = ("\(target.file):\(target.line)", nil) }
                }
            }
        }
        if definition == nil, external == nil, let query, let indexed = snapshot.indexed(query.path) {
            // The index's own resolution of the use.
            let resolved = (try? indexed.session.resolve(file: indexed.pathID, offset: query.offset, context: indexed.context)) ?? []
            let found = resolved.compactMap { candidate in
                Definition(candidate.target, indexed.session, indexed.context).map { ($0, candidate.certainty) }
            }.filter { !AISnapshot.mayHoldSecrets($0.0.path) }
            if found.count > 1 {
                // A method matched by name only: the index cannot tell which, so neither do we.
                return ambiguous(found.map(\.0), "\"\(name)\" at \(query.path):\(line ?? 0) could be any of \(found.count) definitions "
                    + "(the index matched it by name\(notes.isEmpty ? "" : "; " + notes.joined(separator: "; ")))")
            }
            definition = found.first?.0
            if let certainty = found.first?.1, certainty != .exact { notes.append("the index matched it by name (\(certainty))") }
        }

        // Nothing to look up: say why, and what to try.
        guard definition != nil || external != nil else {
            if candidates.count > 1 { return ambiguous(candidates, "\(candidates.count) definitions are named \"\(name)\"") }
            if let query {
                return Outcome(output: "no definition found for \"\(name)\" at \(query.path):\(line ?? 0)"
                    + notesText(notes, scope) + ". If it comes from a library, that library's source cannot be read here, "
                    + "and its other uses and relations will not lead there either"
                    + "\nhelp: search(\"\(name)\") finds where the project uses it", count: 0, kind: kind)
            }
            let similar = fuzzy(name, in: snapshot)
            return Outcome(output: "no symbol named \"\(name)\"\(path.map { " in \($0)" } ?? "")"
                + (similar.isEmpty ? "" : ". Similar names:\n" + similar.joined(separator: "\n"))
                + "\nhelp: search(\"\(name)\") finds the text; symbol(name, path, line) at a use resolves it", count: 0, kind: kind)
        }

        let target = definition.map { ($0.path, $0.facet.nameRange.lowerBound) } ?? query!
        var lines: [String] = []
        var signature: String?
        if case .covered(let exact) = scope {
            lines.append(await exact.heading())
            let batch = ExactRequestBatch()
            let hover = await withTimeout(exactTimeout) { await exact.hover(file: target.0, offset: target.1, batch: batch) }
            if hover == nil { batch.cancel() }
            signature = (hover ?? nil).flatMap { signatureText($0, external: external != nil) }
        } else {
            lines.append("[index]" + notesText([], scope))
        }
        var evidence: [AIEvidence] = []
        if let definition {
            let line = definition.line, place = "\(definition.path):\(line)"
            let text = try? snapshot.text(of: definition.path)
            signature = signature ?? text?.trimmed(line)
            if let signature { lines.append(signature) }
            lines.append("defined at \(place) · \(definition.described(withLines: true))")
            if let text {
                evidence.append(AIEvidence(id: "\(step):\(place)", path: definition.path, startLine: line, endLine: line,
                                           byteOffset: text.start(of: line), excerpt: signature ?? place, step: step))
            }
        } else if let external {
            if let signature { lines.append(signature) }
            lines.append("defined at \(external.place)")
            if let source = external.source {
                evidence.append(AIEvidence(id: "\(step):@\(source.number)", path: source.label, startLine: source.line,
                                           endLine: source.line, byteOffset: 0, excerpt: signature ?? source.label,
                                           step: step, source: source.number))
            }
        }
        if !notes.isEmpty { lines.append("note: " + notes.joined(separator: "; ")) }

        var related: Related?
        if case .covered(let exact) = scope {
            let batch = ExactRequestBatch()
            let answer = await withTimeout(exactTimeout) {
                await exact.relations(file: target.0, offset: target.1, relation: relation, batch: batch)
            }
            var problem = ""
            switch answer {
            case .some(.some(.found(let found))): related = exactRelations(found, relation: relation, in: snapshot)
            case .some(.some(.notApplicable)): related = (["\(relation): not applicable to this symbol"], 0, nil)
            case .some(.some(.unsupported)): problem = "\(exact.provider) gave no usable answer for \(relation)"
            case .some(.none): problem = "exact analysis did not answer"
            case .none:
                batch.cancel()
                problem = "exact analysis did not answer within \(Int(exactTimeout)) s"
            }
            if related == nil { lines.append("note: \(problem); from the index:") }
        }
        let isExact = related != nil
        let found = related ?? indexRelations(name, definition: definition, relation: relation, in: snapshot)
        lines += found.lines
        if case .unused(let reason) = scope { notes.append(reason) }
        // The heading says what was counted, and how surely.
        notes += found.lines.prefix(1)
        if let definition {
            lines.append("help: read(\"\(definition.path)\", start_line: \(definition.line)) shows it; other relations: "
                + relations.filter { $0 != relation }.joined(separator: ", "))
        } else if let source = external?.source {
            lines.append("help: read(\"@\(source.number)\") shows it from line \(source.line)")
        }
        return Outcome(
            output: lines.joined(separator: "\n"), count: found.count, evidence: evidence, kind: kind,
            symbol: SymbolFacts(definitions: definition.map { [$0] } ?? [], external: external, related: found.places,
                                isExact: isExact, notes: notes))
    }

    /// A definition outside the project, numbered for `read` where its source can be read.
    private static func outside(
        _ target: ExactLocation, from exact: ExactUnit, in snapshot: AISnapshot
    ) async -> (place: String, source: AISource?) {
        let label = outsidePath(target.file)
        var access = "not readable", source: AISource?
        if let sources = snapshot.sources, let reader = await exact.dependencyReader() {
            do {
                source = try sources.add(target.file, line: target.line, label: label, reader: reader)
                access = "source @\(source!.number)"
            } catch {
                access += ": \(error)"
            }
        }
        return ("\(label):\(target.line) (outside the project, \(access))", source)
    }

    /// `Parser::parse`, `self.parse` and `parse()` all name `parse`.
    static func bareName(_ name: String) -> String {
        var name = name.trimmingCharacters(in: .whitespaces)
        if name.hasSuffix("()") { name.removeLast(2) }
        for separator in ["::", "->", "."] {
            if let range = name.range(of: separator, options: .backwards) { name = String(name[range.upperBound...]) }
        }
        return name
    }

    /// The name as a whole word on `line`, else on the nearest line within
    /// five; the model's line numbers are often a little off.
    static func locate(_ name: String, near line: Int, in text: NumberedText) throws -> (line: Int, offset: UInt32) {
        guard text.count > 0 else { throw AIToolError("the file is empty") }
        let needle = Array(name.utf8), bytes = text.bytes
        func find(on line: Int) -> UInt32? {
            guard line >= 1, line <= text.count else { return nil }
            let lower = Int(text.start(of: line)), upper = Int(text.end(of: line))
            var at = lower
            while at + needle.count <= upper {
                if bytes[at..<(at + needle.count)].elementsEqual(needle),
                   at == lower || !bytes[at - 1].isIdentifierByte,
                   at + needle.count == upper || !bytes[at + needle.count].isIdentifierByte {
                    return UInt32(at)
                }
                at += 1
            }
            return nil
        }
        // Tool arguments can contain any Int. Only nearby lines can match.
        if (-4...text.count + 5).contains(line) {
            for distance in 0...5 {
                for candidate in distance == 0 ? [line] : [line - distance, line + distance] {
                    if let offset = find(on: candidate) { return (candidate, offset) }
                }
            }
        }
        throw AIToolError("no \"\(name)\" on or near line \(line) (the file has \(text.count) lines); read it to find the line")
    }

    static func definitionAt(_ path: String, offset: UInt32, name: String?, in snapshot: AISnapshot) -> Definition? {
        guard let (session, context, pathID, index) = snapshot.indexed(path),
              let at = index.symbols.firstIndex(where: {
                  $0.nameRange.lowerBound <= offset && offset <= $0.nameRange.upperBound
                      && (name == nil || session.names.resolve($0.nameID) == name)
              })
        else { return nil }
        return Definition(pathID, at, session, context)
    }

    static func definitions(named name: String, in snapshot: AISnapshot) -> [Definition] {
        snapshot.querySessions.flatMap { session, context in
            ((try? session.definitions(of: name, context: context)) ?? []).compactMap { occurrence, _, pathID in
                Definition(pathID, Int(occurrence.localIndex), session, context)
            }
        }
        // The index also covers sources withheld by name, such as `.env.py`.
        .filter { !AISnapshot.mayHoldSecrets($0.path) }
        .sorted { ($0.path, $0.line) < ($1.path, $1.line) }
    }

    static func fuzzy(_ name: String, in snapshot: AISnapshot) -> [String] {
        snapshot.querySessions.flatMap { session, context in
            ((try? session.searchSymbols(query: name, limit: maxCandidates, boost: SearchBoost(), context: context)) ?? [])
                .filter { !AISnapshot.mayHoldSecrets($0.path) }.map {
                "  \(session.names.resolve($0.nameID))  \(kindName($0.facet.kind))  \($0.path):\($0.line)"
            }
        }.prefix(maxCandidates).map { $0 }
    }

    /// The hover without Markdown fences: a few lines for the project's own
    /// symbols, whose source can be read; more for a library's, whose
    /// documentation is often the answer.
    static func signatureText(_ markdown: String, external: Bool) -> String? {
        let limit = external ? 60 : 8
        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") && $0 != "---" }
        guard !lines.isEmpty else { return nil }
        return lines.prefix(limit).joined(separator: "\n") + (lines.count > limit ? "\n…" : "")
    }

    static func notesText(_ notes: [String], _ scope: ExactScope) -> String {
        var all = notes
        if case .unused(let reason) = scope { all.append(reason) }
        return all.isEmpty ? "" : " (" + all.joined(separator: "; ") + ")"
    }

    /// One line per place, grouped by file: `  45  in main · let x = parse(…)`.
    static func grouped(
        _ places: [RelatedPlace], _ relation: String, none: String, in snapshot: AISnapshot, heading: (_ files: Int) -> String
    ) -> Related {
        guard !places.isEmpty else { return (["\(relation): \(none)"], 0, []) }
        var lines = ["\(relation): " + heading(Set(places.map(\.path)).count)]
        var current: (path: String, text: NumberedText?)?
        for place in places.sorted(by: { ($0.path!, $0.line!) < ($1.path!, $1.line!) }).prefix(maxRelations) {
            let path = place.path!
            if current?.path != path {
                lines.append(path)
                current = (path, snapshot.contains(path) ? try? snapshot.text(of: path) : nil)
            }
            let code = current?.text?.trimmed(place.line!) ?? ""
            lines.append("  \(place.line!)\t" + [place.label, code].filter { !$0.isEmpty }.joined(separator: " · "))
        }
        if places.count > maxRelations { lines.append("… \(places.count - maxRelations) more") }
        return (lines, places.count, places)
    }

    private static func called(_ places: [RelatedPlace], _ heading: String, _ line: (RelatedPlace) -> String) -> Related {
        ([heading] + listed(places.map(line), limit: maxRelations) { "… \($0) more" }, places.count, places)
    }

    static func exactRelations(_ found: [ExactRelation], relation: String, in snapshot: AISnapshot) -> Related {
        func place(_ at: ExactLocation, _ name: String? = nil, label: String = "", calledOn: [Int] = []) -> RelatedPlace {
            RelatedPlace(path: exactLocationIsInDependency(at.file) ? outsidePath(at.file) : at.file, line: at.line,
                         offset: UInt32(at.byteOffset), name: name, label: label, calledOn: calledOn)
        }
        let none = "none found (by the language server)"
        switch relation {
        case "callers":
            let places = found.flatMap { caller in
                (caller.callSites.isEmpty ? [caller.location] : caller.callSites).map {
                    place($0, caller.name, label: caller.name.map { "in \($0)" } ?? "")
                }
            }
            let functions = Set(found.map { "\($0.location.file):\($0.location.line)" }).count
            return grouped(places, relation, none: none, in: snapshot) {
                "\(places.count) call sites in \(functions) functions across \($0) files"
            }
        case "callees":
            guard !found.isEmpty else { return (["callees: it calls nothing the language server resolves"], 0, []) }
            return called(found.map { place($0.location, $0.name, calledOn: $0.callSites.map(\.line)) }, "callees: \(found.count) functions") {
                "  \($0.name ?? "?")  defined at \($0.path!):\($0.line!)" + ($0.calledOn.first.map { " · first called on line \($0)" } ?? "")
            }
        default:
            let places = found.map { item in
                let at = item.location
                return place(at, label: !snapshot.contains(at.file) ? "outside the project"
                    : enclosing(at.file, offset: UInt32(at.byteOffset), in: snapshot).map { "in \($0)" } ?? "")
            }
            return grouped(places, relation, none: none, in: snapshot) { "\(places.count) in \($0) files" }
        }
    }

    static func indexRelations(_ name: String, definition: Definition?, relation: String, in snapshot: AISnapshot) -> Related {
        switch relation {
        case "callers":
            let places = snapshot.querySessions.flatMap { session, context -> [RelatedPlace] in
                if let definition, definition.session !== session { return [] }
                let callers = try? definition.map { try session.callers(of: $0.occurrence, context: context) }
                    ?? session.callers(of: name, context: context)
                return (callers ?? []).compactMap { caller in
                    let site = caller.callSite, within = caller.associatedFacet.map { session.names.resolve($0.nameID) }
                    guard let index = session.contentForCLI(at: site.pathID), index.calls.indices.contains(Int(site.localIndex)),
                          case let offset = index.calls[Int(site.localIndex)].range.lowerBound,
                          let line = index.lineTable.lineColumn(at: offset)?.line
                    else { return nil }
                    let certainty = caller.certainty == .exact ? nil : "[\(caller.certainty)]"
                    return RelatedPlace(
                        path: session.paths.resolve(site.pathID), line: Int(line), offset: offset, name: within,
                        certainty: "\(caller.certainty)",
                        label: [within.map { "in \($0)" }, certainty].compactMap { $0 }.joined(separator: " "))
                }
            }
            let scope = definition == nil ? "all analysis units" : "the definition's analysis unit"
            return grouped(places, relation, none: "none found by name in the index", in: snapshot) {
                "\(places.count) call sites across \($0) files in \(scope) (index: matched by name and resolved where it can; [possible] and [probable] may be other symbols)"
            }
        case "callees":
            guard let definition,
                  let calls = try? definition.session.outgoingCalls(from: definition.occurrence, context: definition.context).calls
            else { return (["callees: the index has no calls for this symbol"], 0, nil) }
            guard !calls.isEmpty else { return (["callees: it calls nothing"], 0, []) }
            let places = calls.map { call -> RelatedPlace in
                let line = definition.index.lineTable.lineColumn(at: call.call.nameRange.lowerBound)?.line ?? 0
                var place = RelatedPlace(name: call.calleeName, certainty: "unresolved", calledOn: [Int(line)])
                if let candidate = call.candidates.first,
                   let target = Definition(candidate.target, definition.session, definition.context) {
                    (place.path, place.line, place.offset) = (target.path, target.line, target.facet.nameRange.lowerBound)
                    place.certainty = "\(candidate.certainty)"
                }
                return place
            }
            return called(places, "callees: \(calls.count) calls (index)") { place in
                let target = place.path.map { "\($0):\(place.line!)" + (place.certainty == "exact" ? "" : " [\(place.certainty)]") }
                return "  \(place.calledOn[0])\t\(place.name!) → \(target ?? "unresolved")"
            }
        case "implementations":
            let places = snapshot.querySessions.flatMap { session, context in
                ((try? session.implementations(ofTrait: name, context: context)) ?? []).compactMap { found -> RelatedPlace? in
                    guard let target = Definition(found.implementation.pathID, Int(found.implementation.localIndex), session, context),
                          let line = target.index.lineTable.lineColumn(at: target.facet.range.lowerBound)?.line
                    else { return nil }
                    return RelatedPlace(path: target.path, line: Int(line), offset: target.facet.range.lowerBound,
                                        label: "for \(found.typeName)")
                }
            }
            return grouped(places, relation, none: "none in the index (it knows only Rust trait impls; other languages need exact analysis)",
                           in: snapshot) { _ in "\(places.count) (index)" }
        default:
            return (["references: only exact analysis finds references; search(\"\\\\b\(name)\\\\b\", regex: true) finds the text instead"], 0, nil)
        }
    }

    // MARK: history

    /// Lines `first`–`last` of a file by the commit that last changed them, newest first.
    struct Blame {
        let path: String
        let text: NumberedText
        var first = 1, last = 0
        var commits: [(commit: CommitInfo, lines: [Int])] = []
        var uncommitted: [Int] = []

        /// What the lines a commit still owns say, for finding the hunks that added them.
        func identifying(_ lines: [Int]) -> Set<String> {
            Set(lines.map(text.trimmed).filter(identifiesHunk))
        }
    }

    static func blame(_ raw: String, from start: Int?, to end: Int?, in snapshot: AISnapshot) async throws -> Blame {
        let path = try file(raw, in: snapshot)
        guard snapshot.hasGit else { throw AIToolError("this project is not a Git repository, so it has no history") }
        let text = try snapshot.text(of: path)
        var found = Blame(path: path, text: text)
        guard text.count > 0 else { return found }
        let first = min(max(start ?? 1, 1), text.count)
        let last = min(max(end ?? text.count, first), text.count)
        let root = snapshot.root, revision = snapshot.revision
        let hunks: [BlameHunk]
        do {
            hunks = try await git(orLate: "the blame of \(path) did not finish within \(Int(historyTimeout)) s; ask about fewer lines") {
                try GitBlame.blame(repositoryURL: root, path: path, revision: revision,
                                   workingTreeBytes: revision == nil ? text.bytes : nil)
            }
        } catch {
            throw error as? AIToolError ?? AIToolError("no history for \(path): \(error)")
        }

        // Lines of the range by commit; nil is uncommitted.
        var owned: [String: (commit: CommitInfo, lines: [Int])] = [:]
        for hunk in hunks {
            for line in hunk.lines where line >= first && line <= last {
                if let commit = hunk.commit {
                    owned[commit.fullSHA, default: (commit, [])].lines.append(line)
                } else {
                    found.uncommitted.append(line)
                }
            }
        }
        found.commits = owned.values.sorted { $0.commit.date > $1.commit.date }
        (found.first, found.last) = (first, last)
        return found
    }

    static func history(_ raw: String, from start: Int?, to end: Int?, step: Int, in snapshot: AISnapshot) async throws -> Outcome {
        let found = try await blame(raw, from: start, to: end, in: snapshot)
        let (path, first, last, commits, uncommitted) = (found.path, found.first, found.last, found.commits, found.uncommitted)
        guard last > 0 else { return Outcome(output: "\(path) is empty", count: 0) }
        let place = snapshot.revision.map { "commit \($0.prefix(12))" } ?? "the working tree"
        var lines = ["[git · \(place)] \(path) lines \(first)–\(last): \(commits.count) commits"
            + (uncommitted.isEmpty ? "" : ", \(uncommitted.count) uncommitted lines (\(ranges(uncommitted)))")]
        for (offset, entry) in commits.prefix(historyCommits).enumerated() {
            let commit = entry.commit
            lines += ["", "\(commit.shortSHA) \(day(commit.date)) · \(entry.lines.count) lines (\(ranges(entry.lines)))"]
            guard let change = try? GitBlame.change(repositoryURL: snapshot.root, sha: commit.fullSHA, path: path) else {
                lines.append("  " + commit.summary)
                continue
            }
            lines += messageLines(change.message)
            if offset < historyDiffs {
                lines += diffLines(of: change, path: path, current: found.identifying(entry.lines), limit: maxDiffLines).map { "  " + $0 }
            }
        }
        if commits.count > historyCommits {
            let rest = commits.dropFirst(historyCommits)
            lines += ["", "… \(rest.count) older commits own \(rest.reduce(0) { $0 + $1.lines.count }) lines; ask about fewer lines to see them"]
        }
        lines.append("help: symbol(name, path, line) explains what the code does now")
        let evidence = AIEvidence(
            id: "\(step):\(path):\(first):history", path: path, startLine: first, endLine: last,
            byteOffset: found.text.start(of: first),
            excerpt: commits.first.map { "\($0.commit.shortSHA) \($0.commit.summary)" } ?? "uncommitted", step: step)
        return Outcome(output: lines.joined(separator: "\n"), count: commits.count, evidence: [evidence])
    }

    static func day(_ date: Date) -> String {
        let dates = DateFormatter()
        dates.dateFormat = "yyyy-MM-dd"
        dates.locale = Locale(identifier: "en_US_POSIX")
        return dates.string(from: date)
    }

    /// A `}`, a blank line or a lone `1` is in most hunks; only a line with
    /// a word of its own says which hunk added it.
    static func identifiesHunk(_ line: String) -> Bool {
        line.count >= 4 && line.contains { $0.isLetter }
    }

    /// `3–7, 12`.
    static func ranges(_ lines: [Int]) -> String {
        var runs: [ClosedRange<Int>] = []
        for line in lines.sorted() {
            if let last = runs.last, line <= last.upperBound + 1 {
                runs[runs.count - 1] = last.lowerBound...max(line, last.upperBound)
            } else {
                runs.append(line...line)
            }
        }
        let parts = runs.map { $0.count == 1 ? "\($0.lowerBound)" : "\($0.lowerBound)–\($0.upperBound)" }
        return parts.prefix(6).joined(separator: ", ") + (parts.count > 6 ? ", …" : "")
    }

    /// A commit message without trailers that name people (`Signed-off-by: Name <mail>`).
    static func messageBody(_ message: String) -> [String] {
        let people = try? NSRegularExpression(pattern: #"^[A-Za-z-]+:\s.*<[^>]*@[^>]*>\s*$"#)
        var body = message.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            .filter { line in people.map { $0.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) == nil } ?? true }
        while body.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { body.removeLast() }
        return body
    }

    /// `messageBody`, indented and cut.
    static func messageLines(_ message: String) -> [String] {
        listed(messageBody(message).map { "  " + $0 }, limit: maxMessageLines) { "  … (\($0) more message lines)" }
    }

    /// The change a commit made to the lines it still owns: the diff hunks that
    /// add one of `current`. All of it without a `limit`.
    static func diffLines(of change: GitBlame.Change, path: String, current: Set<String>, limit: Int?) -> [String] {
        guard let after = change.after else { return ["(the file had another path in this commit; no diff)"] }
        guard let before = change.before else { return ["(the file was added in this commit)"] }
        let diff = DiffCore().compare(left: before, right: after)
        func text(_ bytes: [UInt8], _ range: Range<Int>?) -> String {
            guard let range else { return "" }
            let text = String(decoding: bytes[range], as: UTF8.self).withoutNewline
            return limit == nil ? text : text.cut(to: maxLineLength)
        }
        let relevant = diff.hunks.filter { hunk in
            hunk.lines.contains { $0.kind == .added && current.contains(text(after, $0.rightByteRange).trimmingCharacters(in: .whitespaces)) }
        }
        guard !relevant.isEmpty else {
            return ["(no hunk of this commit adds these lines as they read now; they moved or changed shape later)"]
        }
        var lines = ["change to \(path):"]
        let limit = limit ?? .max
        var shown = 0
        for hunk in relevant {
            guard shown < limit else { break }
            if let line = hunk.lines.first(where: { $0.rightLine != nil })?.rightLine { lines.append("@@ line \(line)") }
            for line in hunk.lines where shown < limit {
                switch line.kind {
                case .added: lines.append("+" + text(after, line.rightByteRange))
                case .removed: lines.append("-" + text(before, line.leftByteRange))
                case .context: lines.append(" " + text(after, line.rightByteRange))
                }
                shown += 1
            }
        }
        let total = relevant.reduce(0) { $0 + $1.lines.count }
        if total > shown { lines.append("… \(total - shown) more diff lines") }
        return lines
    }
}
