import CodeInsightReaderCore
import Darwin
import Foundation

/// The requests web search makes: one to the search service, with its key,
/// and plain ones for pages. Neither carries cookies or credentials, keeps
/// anything, or runs or loads anything a page refers to.
struct AIWebClient: Sendable {
    /// Why an address may not be asked, first and after every redirect.
    var problem: @Sendable (URL) -> String? = { AIWebAddress.problem(with: $0, resolve: Self.addresses) }
    var searchURL = URL(string: "https://api.tavily.com/search")!
    static let maxBytes = 4 << 20
    static let maxRedirects = 5

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 40
        return URLSession(configuration: configuration)
    }()

    // MARK: Searching

    func search(_ query: String, key: String) async throws -> [AIWeb.Result] {
        var request = URLRequest(url: searchURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": query, "max_results": AIWeb.maxResults, "include_published_date": true,
        ])
        // The key goes to this address and nowhere else.
        let (data, response) = try await load(request, name: AIWeb.serviceName) { _ in "it redirects" }
        switch response.statusCode {
        case 200: break
        case 401: throw AIToolError("\(AIWeb.serviceName) refused the key saved in Settings; go on without searching")
        case 429: throw AIToolError("\(AIWeb.serviceName) gets too many requests now")
        // The key's or plan's limit, and that of pay-as-you-go.
        case 432, 433: throw AIToolError("the \(AIWeb.serviceName) quota is used up; go on without searching")
        case let status: throw AIToolError("\(AIWeb.serviceName) answered with status \(status)")
        }
        guard let results = Self.results(in: data) else { throw AIToolError("\(AIWeb.serviceName)'s answer could not be read") }
        return results
    }

    static func results(in data: Data) -> [AIWeb.Result]? {
        struct Answer: Decodable {
            struct Item: Decodable { let url: String, title: String?, content: String?, publishedDate: String? }
            let results: [Item]
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let answer = try? decoder.decode(Answer.self, from: data) else { return nil }
        return answer.results.compactMap { item in
            AIWebAddress.secure(item.url).map {
                AIWeb.Result(title: item.title ?? item.url, url: $0, snippet: item.content ?? "", date: item.publishedDate)
            }
        }
    }

    // MARK: Opening

    func open(_ url: URL) async throws -> AIWeb.Page {
        let problem = problem
        // Looking a name up blocks.
        if let reason = await Task.detached(operation: { problem(url) }).value { throw AIToolError("not opened: \(reason)") }
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.setValue("text/html, text/plain;q=0.9, */*;q=0.1", forHTTPHeaderField: "Accept")
        let host = url.host() ?? "the site"
        let (data, response) = try await load(request, name: host, redirect: problem)
        guard response.statusCode == 200 else { throw AIToolError("\(host) answered with status \(response.statusCode)") }
        let text: String?
        switch response.mimeType?.lowercased() {
        case nil, "text/html", "application/xhtml+xml":
            text = DocumentationText.extract(data, fragment: nil).map { AIWeb.visible($0.text) }
        case let type? where type.hasPrefix("text/") || type == "application/json" || type == "application/xml":
            text = AIWeb.visible(String(decoding: data, as: UTF8.self))
        case let type?:
            throw AIToolError("the page is of type \(AIWeb.line(type, 60)), which cannot be read")
        }
        guard let text, !text.allSatisfy(\.isWhitespace) else { throw AIToolError("the page has no text without its scripts") }
        return AIWeb.Page(url: response.url ?? url, text: text)
    }

    /// Errors come back in words the model can act on.
    private func load(
        _ request: URLRequest, name: String, redirect: @escaping @Sendable (URL) -> String?
    ) async throws -> (Data, HTTPURLResponse) {
        let guarded = GuardedTask(problem: redirect)
        do {
            let (bytes, response) = try await Self.session.bytes(for: request, delegate: guarded)
            if let reason = guarded.refused {
                bytes.task.cancel()
                throw AIToolError("not opened: \(name) leads to another address: \(reason)")
            }
            guard let response = response as? HTTPURLResponse else { throw AIToolError("\(name) did not answer") }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > Self.maxBytes {
                    bytes.task.cancel()
                    throw AIToolError("the page is too large to read")
                }
            }
            return (data, response)
        } catch let error as AIToolError {
            throw error
        } catch {
            try Task.checkCancellation()
            if let response = guarded.signIn { return (Data(), response) }
            throw AIToolError("\(name) did not answer")
        }
    }

    /// The addresses of `host`, none when it is not found.
    static func addresses(of host: String) -> [[UInt8]] {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var first: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "443", &hints, &first) == 0 else { return [] }
        defer { freeaddrinfo(first) }
        var found: [[UInt8]] = []
        var next = first
        while let entry = next?.pointee {
            next = entry.ai_next
            guard let address = entry.ai_addr else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                found.append(UnsafeRawPointer(address).withMemoryRebound(to: sockaddr_in.self, capacity: 1) { address in
                    withUnsafeBytes(of: address.pointee.sin_addr) { Array($0) }
                })
            case AF_INET6:
                found.append(UnsafeRawPointer(address).withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { address in
                    withUnsafeBytes(of: address.pointee.sin6_addr) { Array($0) }
                })
            // One this cannot judge is no public address.
            default: found.append([])
            }
        }
        return found
    }
}

extension AIWeb.Service {
    private static let isOn: @Sendable () -> Bool = { AIWeb.isEnabled && AIKeychain.web.exists() }

    static let tavily = AIWeb.Service(
        isOn: isOn,
        search: { query in
            guard let key = AIKeychain.web.read() else { throw AIToolError("the search key cannot be read from the Keychain") }
            return try await AIWebClient().search(query, key: key)
        },
        open: { url in
            var client = AIWebClient()
            let problem = client.problem
            // Looking a name up takes time, in which it may be turned off.
            client.problem = { problem($0) ?? (isOn() ? nil : "the user has turned web search off") }
            return try await client.open(url)
        }
    )
}

/// Checks where each redirect leads, and answers no request to sign in.
private final class GuardedTask: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let problem: @Sendable (URL) -> String?
    private let lock = NSLock()
    private var redirects = 0
    private var reason: String?
    private var challenged: HTTPURLResponse?

    init(problem: @escaping @Sendable (URL) -> String?) { self.problem = problem }

    /// Why a redirect was not followed.
    var refused: String? { lock.withLock { reason } }

    /// The answer that asked to sign in; the task then ends with an error.
    var signIn: HTTPURLResponse? { lock.withLock { challenged } }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let count = lock.withLock { redirects += 1; return redirects }
        let reason = count > AIWebClient.maxRedirects ? "too many redirects" : request.url.map(problem) ?? "no address"
        lock.withLock { self.reason = reason }
        completionHandler(reason == nil ? request : nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else if let response = challenge.failureResponse as? HTTPURLResponse {
            lock.withLock { challenged = response }
            completionHandler(.cancelAuthenticationChallenge, nil)
        } else {
            completionHandler(.rejectProtectionSpace, nil)
        }
    }
}
