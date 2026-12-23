import CodeInsightAppModel
import CodeInsightCore
import Foundation

/// The documentation installed on this Mac, as the `docs` tool looks things
/// up in it: by name, never by address. The numbers it lists are good for one
/// conversation or guide run.
public final class AIDocs: @unchecked Sendable {
    let source: any DocumentationSource
    private let language: LanguageID?
    private let lock = NSLock()
    private var listed: [(entry: DocumentationCandidate, query: String)] = []

    /// Entries for `language` come first.
    init(source: any DocumentationSource, language: LanguageID?) {
        self.source = source
        self.language = language
    }

    /// The same documentation for a new run about code in `language`.
    func fresh(for language: LanguageID?) -> AIDocs { AIDocs(source: source, language: language) }

    static let maxListed = 10

    private func entry(_ number: Int) -> (entry: DocumentationCandidate, query: String)? {
        lock.withLock { number >= 1 && number <= listed.count ? listed[number - 1] : nil }
    }

    func name(of number: Int) -> String? { entry(number).map { Self.line($0.entry.name) } }

    /// The tool as the helper sends it to the model.
    static var spec: [String: Any] {
        [
            "name": "docs",
            "description": "Look an API up in the documentation installed on this Mac: standard libraries, and the packages the user has documentation for. Give a name as the language writes it, qualified where you can (Mutex::lock, os.getenv, threading.Thread.start). When exactly one entry has that name its text comes back, up to \(AITools.maxReadLines) lines; otherwise up to \(maxListed) numbered entries do, and result opens one of them.",
            "schema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "The name to look up."],
                    "result": ["type": "integer", "description": "The number of a listed entry to open, instead of a query."],
                ],
                "additionalProperties": false,
            ] as [String: Any],
        ]
    }

    /// For the system prompt of the features that offer the tool.
    static let rules = """
        docs looks a name up in the documentation installed on this Mac. An entry comes back with a number such as \
        @2 that read and citations take like that of a third-party definition; its lines are those of the text you \
        got. The documentation may describe another version than the project uses: where it differs from the source \
        symbol gives, the source is right. Use it for what a library or the language promises, not for the \
        project's own code.
        """

    // MARK: The tool

    func run(query: String?, result: Int?, step: Int, in snapshot: AISnapshot) async throws -> AITools.Outcome {
        let query = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard query.isEmpty != (result == nil) else {
            throw AIToolError("docs takes either query or result")
        }
        if let result {
            guard let (entry, query) = entry(result) else {
                throw AIToolError("there is no entry \(result); docs(query) lists entries and their numbers")
            }
            // It may have been listed long ago: the address is the one it has now.
            guard let current = try await search(query).first(where: { $0.isEntry(at: entry.loadURL, docset: entry.docset) }) else {
                throw AIToolError("entry \(result) is gone; look the name up again")
            }
            return try await open(current, query: query, step: step, in: snapshot)
        }
        let found = try await search(query)
        let exact = found.filter { source.isExactMatch($0, for: query) }
        // One docset's copies of an entry are the same to the model; std's
        // `Mutex::lock` and tokio's are not, so it picks.
        let inLanguage = exact.filter(\.matchesLanguage)
        let docsets = Set((inLanguage.isEmpty ? exact : inLanguage).map(\.docset))
        if docsets.count == 1, let index = DocumentationPanelModel.autoLoadIndex(
            query: query, candidates: found, isExact: { exact.contains($0) }), exact.contains(found[index]) {
            return try await open(found[index], query: query, step: step, in: snapshot)
        }
        guard !found.isEmpty else {
            return .init(output: "\(source.name) has no entry for \"\(query)\" in the documentation installed here", count: 0)
        }
        // Those with the very name asked for first.
        let shown = (exact + found.filter { !exact.contains($0) }).prefix(Self.maxListed)
        let first = lock.withLock {
            listed += shown.map { ($0, query) }
            return listed.count - shown.count + 1
        }
        var lines = ["\(found.count) entries for \"\(query)\", \(exact.isEmpty ? "none" : "\(exact.count)") of exactly that name"]
        lines += shown.enumerated().map { offset, entry in
            "  \(first + offset). \(Self.line(entry.name)) (\(Self.line(entry.kind))) · \(Self.line(entry.docset)) · \(Self.place(entry.loadURL))"
        }
        if found.count > shown.count { lines.append("… \(found.count - shown.count) more; a qualified name narrows them") }
        lines.append("help: docs(result: \(first)) opens an entry")
        return .init(output: lines.joined(separator: "\n"), count: found.count)
    }

    private func search(_ query: String) async throws -> [DocumentationCandidate] {
        try await reported {
            try await available()
            return try await source.search(query, language: language)
        }
    }

    private func open(
        _ entry: DocumentationCandidate, query: String, step: Int, in snapshot: AISnapshot
    ) async throws -> AITools.Outcome {
        guard let sources = snapshot.sources else { throw AIToolError("documentation cannot be opened here") }
        let page = try await reported {
            try await available()
            return try await source.page(entry)
        }
        guard let (text, isMissing) = DocumentationText.extract(
            page, fragment: entry.loadURL.fragment(percentEncoded: true)
        ) else { throw AIToolError("the page of \(Self.line(entry.name)) has no text") }
        let number = sources.add(
            documentation: Self.line(source.isExactMatch(entry, for: query) ? query : entry.name),
            docset: Self.line(entry.docset), query: query, page: entry.loadURL, text: text)
        var outcome = try AITools.read("@\(number.number)", from: 1, to: AITools.maxReadLines, step: step, in: snapshot)
        outcome.output = "\(Self.line(entry.name)) (\(Self.line(entry.kind))) in the \(number.docset ?? "") documentation, "
            + "\(Self.place(entry.loadURL)); its version may differ from the one the project uses\n"
            + (isMissing ? "The page does not mark where this entry is; this is the whole page\n" : "")
            + outcome.output
        outcome.count = 1
        outcome.kind = .docs
        return outcome
    }

    private func available() async throws {
        switch await source.availability() {
        case .available: return
        case .notInstalled: throw AIToolError("\(source.name) is no longer installed")
        case .notRunning: throw AIToolError("\(source.name) is not running, and Cairn does not start it; go on without it")
        case .apiDisabled: throw AIToolError("\(source.name)'s API server is off; go on without it")
        }
    }

    /// Why a request failed, in words the model can act on; a system error
    /// would name addresses.
    private func reported<Value>(_ request: () async throws -> Value) async throws -> Value {
        do { return try await request() } catch let error as AIToolError { throw error } catch {
            switch error as? DocumentationSourceError {
            case .apiDisabled: throw AIToolError("\(source.name)'s API server is off; go on without it")
            case .trialExpired: throw AIToolError("\(source.name)'s trial has ended, so it does not answer; go on without it")
            case .http(let status): throw AIToolError("\(source.name) answered with status \(status)")
            case .outdatedPage: throw AIToolError("\(source.name) has restarted since; look the name up again")
            case .tooLarge: throw AIToolError("the page is too large to read")
            case nil: throw AIToolError("\(source.name) did not answer")
            }
        }
    }

    /// Names come from the docsets: one line each, whatever they hold.
    private static func line(_ text: String) -> String {
        String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(120))
    }

    /// Where the page is within its docset, which often names the version.
    private static func place(_ page: URL) -> String { line(page.placeInDocset.removingPercentEncoding ?? page.placeInDocset) }
}
