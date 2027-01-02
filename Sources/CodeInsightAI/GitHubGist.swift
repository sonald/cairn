import Foundation

/// Keeps a shared journey in a secret gist of the author's own GitHub account.
/// Signing in uses GitHub's device flow, which needs no secret in the app: the
/// author types a code on github.com and grants `gist`, which reaches no
/// repository. The token is one Keychain item.
public final class GitHubGist: Sendable {
    /// Where a journey went. Whoever has the link can read it.
    public struct Address: Equatable, Sendable {
        public let owner: String
        public let id: String

        public init?(_ text: String) {
            guard let parts = text.wholeMatch(of: /([A-Za-z0-9][A-Za-z0-9-]{0,38})\/([0-9a-f]{20,40})/) else { return nil }
            (owner, id) = (String(parts.1), String(parts.2))
        }

        public var text: String { "\(owner)/\(id)" }
        /// `site/j/` reads the gist back in the reader's browser.
        public var link: URL { URL(string: "https://cairn.sonald.me/j/#\(text)")! }
    }

    /// What the author types at `page` to let Cairn in.
    public struct Code: Equatable, Sendable {
        public let text: String
        public let page: URL
        let device: String
        let interval: Int
        let expiresIn: Int
    }

    public enum Failure: Error, Equatable {
        /// No token, or GitHub no longer takes it.
        case signInAgain
        /// The author said no on GitHub.
        case declined
        /// The code ran out before it was typed.
        case expired
        case network
        /// GitHub's own word for anything else.
        case refused(String)
    }

    private struct Token: Codable {
        var access: String
        var refresh: String?
        var expiresAt: Date?
    }

    /// Public by design; registered under the maintainer's account with device flow on.
    public static let clientID = "Ov23liNgqfNVaIXDXSj9"
    /// The name `site/j/viewer.js` asks for.
    static let fileName = "cairn-journey.html"

    public static let shared = GitHubGist(clientID: clientID, keychain: KeychainKey(service: "Cairn GitHub sign-in"))

    typealias Load = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let clientID: String
    private let exists: @Sendable () -> Bool
    private let read: @Sendable () -> String?
    private let write: @Sendable (String) -> Bool
    private let load: Load
    private let pause: @Sendable (Int) async throws -> Void

    private convenience init(clientID: String, keychain: KeychainKey) {
        // Nothing of the author's browser goes along, and nothing is kept.
        let session = URLSession(configuration: .ephemeral)
        self.init(clientID: clientID, exists: { keychain.exists() }, read: { keychain.read() }, write: { keychain.write($0) },
                  load: { try await session.data(for: $0) }, pause: { try await Task.sleep(for: .seconds($0)) })
    }

    init(clientID: String, exists: @escaping @Sendable () -> Bool, read: @escaping @Sendable () -> String?,
         write: @escaping @Sendable (String) -> Bool,
         load: @escaping Load, pause: @escaping @Sendable (Int) async throws -> Void) {
        (self.clientID, self.exists, self.read) = (clientID, exists, read)
        (self.write, self.load, self.pause) = (write, load, pause)
    }

    /// False in a build without a registered client ID.
    public var isAvailable: Bool { !clientID.isEmpty }

    /// Whether a token is stored, without reading it (which can prompt).
    public var isSignedIn: Bool { exists() }

    // MARK: Sign in

    public func requestCode() async throws -> Code {
        let body = try await form("https://github.com/login/device/code", ["client_id": clientID, "scope": "gist"])
        guard let device = body["device_code"] as? String, let text = body["user_code"] as? String,
              let page = (body["verification_uri"] as? String).flatMap(URL.init(string:)),
              page.scheme == "https", page.host == "github.com" else { throw Failure.refused(Self.reason(body)) }
        return Code(text: text, page: page, device: device,
                    interval: body["interval"] as? Int ?? 5, expiresIn: body["expires_in"] as? Int ?? 900)
    }

    /// Asks GitHub until the author has typed the code. Cancelling the task stops asking.
    public func signIn(with code: Code) async throws {
        var interval = max(code.interval, 1), waited = 0
        while waited < code.expiresIn {
            try await pause(interval)
            waited += interval
            let body = try await form("https://github.com/login/oauth/access_token", [
                "client_id": clientID, "device_code": code.device,
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            ])
            switch body["error"] as? String {
            case nil:
                try Task.checkCancellation()
                return try save(body)
            case "authorization_pending": continue
            case "slow_down": interval = max(body["interval"] as? Int ?? 0, interval + 5)
            case "access_denied": throw Failure.declined
            case "expired_token": throw Failure.expired
            default: throw Failure.refused(Self.reason(body))
            }
        }
        throw Failure.expired
    }

    /// Only forgets the token here: GitHub revokes one for the app's secret,
    /// which Cairn does not have, or in the author's own GitHub settings.
    @discardableResult
    public func signOut() -> Bool { write("") }

    // MARK: Gists

    /// Puts the page in a new secret gist, or over the one at `address`, whose link then stays.
    public func publish(_ page: String, title: String, over address: Address? = nil) async throws -> Address {
        let gist: [String: Any] = ["description": title, "files": [Self.fileName: ["content": page]]]
        if let address {
            let (status, body) = try await api("PATCH", "/gists/\(address.id)", gist)
            if status == 200 { return address }
            // Deleted on GitHub, or another account's: this one needs a gist of its own.
            guard status == 404 else { throw Failure.refused(Self.reason(body, status)) }
        }
        let (status, body) = try await api("POST", "/gists", gist.merging(["public": false]) { $1 })
        guard status == 201, let id = body["id"] as? String,
              let owner = (body["owner"] as? [String: Any])?["login"] as? String,
              let made = Address("\(owner)/\(id)") else { throw Failure.refused(Self.reason(body, status)) }
        return made
    }

    public func delete(_ address: Address) async throws {
        let (status, body) = try await api("DELETE", "/gists/\(address.id)", nil)
        guard status == 204 || status == 404 else { throw Failure.refused(Self.reason(body, status)) }
    }

    // MARK: Plumbing

    private func save(_ body: [String: Any], previous: Token? = nil) throws {
        // The author can grant less than was asked for.
        let scopes = (body["scope"] as? String ?? "").split { $0 == "," || $0 == " " }
        guard let access = body["access_token"] as? String, !access.isEmpty,
              previous != nil || scopes.contains("gist") else { throw Failure.refused(Self.reason(body)) }
        let token = Token(access: access, refresh: body["refresh_token"] as? String ?? previous?.refresh,
                          expiresAt: (body["expires_in"] as? Double).map { Date(timeIntervalSinceNow: $0) })
        guard write(String(decoding: try JSONEncoder().encode(token), as: UTF8.self)) else {
            throw Failure.refused("Keychain")
        }
    }

    private func token() -> Token? {
        read().flatMap { try? JSONDecoder().decode(Token.self, from: Data($0.utf8)) }
    }

    private func accessToken() async throws -> String {
        guard let token = token() else { throw Failure.signInAgain }
        guard let expiry = token.expiresAt, expiry.timeIntervalSinceNow < 60 else { return token.access }
        guard let refresh = token.refresh else { throw Failure.signInAgain }
        let body = try await form("https://github.com/login/oauth/access_token", [
            "client_id": clientID, "grant_type": "refresh_token", "refresh_token": refresh,
        ])
        guard body["error"] == nil else { throw Failure.signInAgain }
        try save(body, previous: token)
        return body["access_token"] as? String ?? ""
    }

    private func api(_ method: String, _ path: String, _ body: [String: Any]?) async throws -> (Int, [String: Any]) {
        var request = URLRequest(url: URL(string: "https://api.github.com" + path)!, timeoutInterval: 60)
        request.httpMethod = method
        request.setValue("Bearer " + (try await accessToken()), forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.httpBody = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let answer = try await send(request)
        if answer.0 == 401 { throw Failure.signInAgain }
        return answer
    }

    private func form(_ url: String, _ fields: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: url)!, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        return try await send(request).1
    }

    private func send(_ request: URLRequest) async throws -> (Int, [String: Any]) {
        let data: Data, response: URLResponse
        do { (data, response) = try await load(request) } catch {
            try Task.checkCancellation()
            throw Failure.network
        }
        let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, body ?? [:])
    }

    private static func reason(_ body: [String: Any], _ status: Int? = nil) -> String {
        body["error_description"] as? String ?? body["error"] as? String ?? body["message"] as? String
            ?? status.map { "HTTP \($0)" } ?? "unexpected answer"
    }
}
