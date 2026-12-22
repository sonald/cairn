import CodeInsightCore
import Foundation

/// One search result a documentation source can show: a page on the local
/// documentation server, with the entry's name, kind and docset.
public struct DocumentationCandidate: Hashable, Sendable {
    public let name: String
    public let kind: String
    public let docset: String
    public let loadURL: URL
    public let sourceName: String
    /// The docset's platform as the source names it (Dash: `python`, `crate`…).
    public let platform: String
    /// Whether the docset documents the language of the file being read.
    public var matchesLanguage: Bool

    public init(
        name: String,
        kind: String,
        docset: String,
        loadURL: URL,
        sourceName: String,
        platform: String = "",
        matchesLanguage: Bool = false
    ) {
        self.name = name
        self.kind = kind
        self.docset = docset
        self.loadURL = loadURL
        self.sourceName = sourceName
        self.platform = platform
        self.matchesLanguage = matchesLanguage
    }

    /// Whether this is the entry `page` showed in `docset`, perhaps in an
    /// earlier run of the source: its port and the docset's number change.
    package func isEntry(at page: URL, docset: String) -> Bool {
        self.docset == docset && loadURL.placeInDocset == page.placeInDocset
            && loadURL.fragment(percentEncoded: true) == page.fragment(percentEncoded: true)
    }
}

extension URL {
    /// A documentation page's path without `/Dash/<number>/`, as written.
    package var placeInDocset: String {
        path(percentEncoded: true).split(separator: "/").dropFirst(2).joined(separator: "/")
    }
}

public enum DocumentationAvailability: Equatable, Sendable {
    case available
    case notInstalled
    case notRunning
    /// Running, but its API server does not answer.
    case apiDisabled
}

public enum DocumentationSourceError: Error, Equatable, Sendable {
    case apiDisabled
    case trialExpired
    case http(Int)
    /// The page is not where the source serves its pages now.
    case outdatedPage
    case tooLarge
}

/// A local documentation browser the documentation panel can search.
public protocol DocumentationSource: Sendable {
    var name: String { get }
    func availability() async -> DocumentationAvailability
    /// Results in the source's order, those for `language` first.
    func search(_ query: String, language: LanguageID?) async throws -> [DocumentationCandidate]
    /// Whether `candidate` is the entry `query` names, not just a fuzzy hit.
    func isExactMatch(_ candidate: DocumentationCandidate, for query: String) -> Bool
    /// The HTML of a result's page.
    func page(_ candidate: DocumentationCandidate) async throws -> Data
}

/// Dash's local HTTP API (Dash 8): `status.json` names the port; `/health`,
/// `/docsets/list` and `/search` answer on 127.0.0.1 only. Docset
/// identifiers are random per machine, so they are cached for this run only.
public actor DashDocumentationSource: DocumentationSource {
    public nonisolated let name = "Dash"
    private let isInstalled: @Sendable () -> Bool
    private let isRunning: @Sendable () -> Bool
    private let statusFile: URL
    private let session: URLSession
    private var docsets: (port: Int, identifiers: [String])?
    /// Dash serves its pages on another port than the API; the latest results
    /// of the API on `api` name it, and none do when they were empty.
    private var pagePort: (api: Int, pages: Int)?
    private var searches = 0

    /// Above the largest reference pages (Rust's `Iterator`: under 1 MB).
    static let maxPageBytes = 8 << 20

    public static let defaultStatusFile = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Application Support/Dash/.dash_api_server/status.json")

    public init(
        isInstalled: @escaping @Sendable () -> Bool,
        isRunning: @escaping @Sendable () -> Bool,
        statusFile: URL = DashDocumentationSource.defaultStatusFile
    ) {
        self.isInstalled = isInstalled
        self.isRunning = isRunning
        self.statusFile = statusFile
        // Nothing from the API may reach the disk cache.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Nor may any request reach a proxy.
        configuration.connectionProxyDictionary = [:]
        session = URLSession(configuration: configuration)
    }

    public func availability() async -> DocumentationAvailability {
        guard isInstalled() else { return .notInstalled }
        guard isRunning() else { return .notRunning }
        guard let port = port() else { return .apiDisabled }
        do {
            _ = try await get(port, "health", timeout: 1)
        } catch DocumentationSourceError.trialExpired {
            // The API answers; search reports the expired trial.
        } catch {
            return .apiDisabled
        }
        return .available
    }

    public func search(_ query: String, language: LanguageID?) async throws -> [DocumentationCandidate] {
        guard let port = port() else { throw DocumentationSourceError.apiDisabled }
        searches += 1
        let current = searches
        let cached = docsets?.port == port ? docsets?.identifiers : nil
        var ids = cached ?? []
        if cached == nil { ids = try await identifiers(port: port) }
        var results = try await search(query, port: port, identifiers: ids)
        // A docset installed since the list was cached: refresh once.
        if results.isEmpty, cached != nil {
            results = try await search(query, port: port, identifiers: identifiers(port: port))
        }
        // A later search knows better, whichever ends first.
        if current == searches {
            pagePort = results.first { Self.isLocal($0.loadURL) }?.loadURL.port.map { (port, $0) }
        }
        return Self.ranked(results, language: language)
    }

    /// Only from this Mac, and only from the port the latest results were on:
    /// after Dash restarts, something else may answer on the old one.
    public func page(_ candidate: DocumentationCandidate) async throws -> Data {
        let url = candidate.loadURL
        guard Self.isLocal(url), let pagePort, url.port == pagePort.pages, port() == pagePort.api else {
            throw DocumentationSourceError.outdatedPage
        }
        let data = try await load(url, timeout: 10)
        // Dash may have quit meanwhile and left the port to someone else.
        guard isRunning(), port() == pagePort.api else { throw DocumentationSourceError.outdatedPage }
        guard data.count <= Self.maxPageBytes else { throw DocumentationSourceError.tooLarge }
        return data
    }

    private static func isLocal(_ url: URL) -> Bool {
        url.scheme == "http" && url.host() == "127.0.0.1" && url.user() == nil && url.password() == nil
    }

    /// Dash platforms that document each language.
    static let platforms: [LanguageID: Set<String>] = [
        .python: ["python"],
        .rust: ["rust", "crate"],
        .typescript: ["typescript", "javascript", "nodejs"],
        .javascript: ["typescript", "javascript", "nodejs"],
        .go: ["go", "godoc"],
    ]

    /// Docsets for `language` first, then user-contributed ones (third-party
    /// libraries whose language Dash does not record), then the rest; Dash's
    /// order within each group.
    public static func ranked(_ candidates: [DocumentationCandidate], language: LanguageID?) -> [DocumentationCandidate] {
        let wanted = language.flatMap { platforms[$0] } ?? []
        func group(_ candidate: DocumentationCandidate) -> Int {
            if wanted.contains(candidate.platform) { return 0 }
            return candidate.platform.hasPrefix("usercontrib") ? 1 : 2
        }
        return candidates.enumerated()
            .sorted { (group($0.element), $0.offset) < (group($1.element), $1.offset) }
            .map { entry in
                var candidate = entry.element
                candidate.matchesLanguage = wanted.contains(candidate.platform)
                return candidate
            }
    }

    public nonisolated func isExactMatch(_ candidate: DocumentationCandidate, for query: String) -> Bool {
        Self.isExactMatch(name: candidate.name, loadURL: candidate.loadURL, query: query)
    }

    /// `query` is split into segments at `::` and `.`; the last must equal
    /// `name` and every other one must appear as whole tokens of the decoded
    /// `load_url` (split at `/ . # _ - :`). Sphinx puts the qualified name in
    /// the fragment (`//apple_ref/Method/threading.Thread.start`); rustdoc
    /// spreads it over the path and fragment (`std/sync/struct.Mutex.html`,
    /// `Method/lock`). Whole tokens keep `io` from matching `asyncio`.
    public static func isExactMatch(name: String, loadURL: URL, query: String) -> Bool {
        let segments = query.components(separatedBy: "::")
            .flatMap { $0.components(separatedBy: ".") }
            .filter { !$0.isEmpty }
        guard let last = segments.last, last == name else { return false }
        let url = loadURL.absoluteString.removingPercentEncoding ?? loadURL.absoluteString
        let tokens = Set(tokenize(url))
        // A segment such as `threading_helper` is itself split like the URL.
        return segments.dropLast().allSatisfy { tokenize($0).allSatisfy(tokens.contains) }
    }

    private static func tokenize(_ text: String) -> [Substring] {
        text.split(whereSeparator: { "/.#_-:".contains($0) })
    }

    /// Candidates from a `/search` body. No results come back as
    /// `[{}]`; entries without a name or URL are dropped.
    public static func candidates(fromSearchResponse data: Data, sourceName: String) -> [DocumentationCandidate] {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let results = object?["results"] as? [[String: Any]] ?? []
        return results.compactMap { result in
            guard let name = result["name"] as? String, !name.isEmpty,
                  let link = result["load_url"] as? String, let url = URL(string: link)
            else { return nil }
            return DocumentationCandidate(
                name: name,
                kind: result["type"] as? String ?? "",
                docset: result["docset"] as? String ?? "",
                loadURL: url,
                sourceName: sourceName,
                platform: result["platform"] as? String ?? ""
            )
        }
    }

    /// Dash answers 403 with this text once its trial is over.
    public static func isTrialExpired(status: Int, body: Data) -> Bool {
        status == 403 && String(decoding: body, as: UTF8.self)
            .contains("API access blocked due to Dash trial expiration")
    }

    // MARK: - HTTP

    private func port() -> Int? {
        guard let data = try? Data(contentsOf: statusFile),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["port"] as? Int
    }

    private func identifiers(port: Int) async throws -> [String] {
        let data = try await get(port, "docsets/list")
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let list = object?["docsets"] as? [[String: Any]] ?? []
        let identifiers = list.compactMap { $0["identifier"] as? String }
        docsets = (port, identifiers)
        return identifiers
    }

    private func search(_ query: String, port: Int, identifiers: [String]) async throws -> [DocumentationCandidate] {
        let data = try await get(port, "search", [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "docset_identifiers", value: identifiers.joined(separator: ",")),
            URLQueryItem(name: "search_snippets", value: "false"),
            URLQueryItem(name: "max_results", value: "20"),
        ])
        return Self.candidates(fromSearchResponse: data, sourceName: name)
    }

    private func get(
        _ port: Int,
        _ path: String,
        _ query: [URLQueryItem] = [],
        timeout: TimeInterval = 5
    ) async throws -> Data {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = port
        components.path = "/" + path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw DocumentationSourceError.apiDisabled }
        return try await load(url, timeout: timeout)
    }

    private func load(_ url: URL, timeout: TimeInterval) async throws -> Data {
        let (data, response) = try await session.data(
            for: URLRequest(url: url, timeoutInterval: timeout), delegate: SameServerRedirects())
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if Self.isTrialExpired(status: status, body: data) { throw DocumentationSourceError.trialExpired }
        guard status == 200 else { throw DocumentationSourceError.http(status) }
        return data
    }
}

/// Follows a redirect only to the server that was asked; any other leaves
/// the redirect itself as the answer.
private final class SameServerRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let asked = task.originalRequest?.url, next = request.url
        completionHandler(next?.scheme == asked?.scheme && next?.host() == asked?.host() && next?.port == asked?.port
            ? request : nil)
    }
}
