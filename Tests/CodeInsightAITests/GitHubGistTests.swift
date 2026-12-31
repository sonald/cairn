import Foundation
import Testing
@testable import CodeInsightAI

struct GitHubGistTests {
    /// Answers each request with the next reply and keeps what was sent and stored.
    private final class GitHub: @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [(Int, String)?]
        private(set) var sent: [(line: String, token: String?, body: [String: Any])] = []
        private(set) var stored: String?
        private(set) var pauses: [Int] = []

        init(_ replies: [(Int, String)?], token: String? = nil) { (self.replies, stored) = (replies, token) }

        var gist: GitHubGist {
            GitHubGist(
                clientID: "test-client", exists: { self.lock.withLock { self.stored != nil } },
                read: { self.lock.withLock { self.stored } },
                write: { text in self.lock.withLock { self.stored = text.isEmpty ? nil : text }; return true },
                load: { request in
                    try self.lock.withLock {
                        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                        self.sent.append(("\(request.httpMethod ?? "") \(request.url!.absoluteString)",
                                          request.value(forHTTPHeaderField: "Authorization"), body ?? [:]))
                        guard !self.replies.isEmpty, let reply = self.replies.removeFirst() else { throw URLError(.notConnectedToInternet) }
                        return (Data(reply.1.utf8), HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: nil, headerFields: nil)!)
                    }
                },
                pause: { seconds in self.lock.withLock { self.pauses.append(seconds) } })
        }
    }

    private static let signedIn = #"{"access":"old"}"#
    private static let id = "0123456789abcdef0123"
    private static let made = #"{"id":"0123456789abcdef0123","owner":{"login":"some-one"}}"#
    private static let code = """
        {"device_code":"device","user_code":"ABCD-1234","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}
        """

    @Test func signingInWaitsForTheAuthorAndAsksOnlyForGists() async throws {
        let github = GitHub([
            (200, Self.code), (200, #"{"error":"authorization_pending"}"#), (200, #"{"error":"slow_down","interval":10}"#),
            (200, #"{"access_token":"new","token_type":"bearer","scope":"gist"}"#), (201, Self.made),
        ])
        let gist = github.gist
        await #expect(throws: GitHubGist.Failure.signInAgain) { try await gist.publish("<p>", title: "Why?") }
        #expect(github.sent.isEmpty)

        let code = try await gist.requestCode()
        #expect(code.text == "ABCD-1234" && code.page.absoluteString == "https://github.com/login/device")
        #expect(github.sent[0].body as? [String: String] == ["client_id": "test-client", "scope": "gist"])
        try await gist.signIn(with: code)
        #expect(github.pauses == [5, 5, 10])
        #expect(gist.isSignedIn)

        let address = try await gist.publish("<p>", title: "Why?")
        #expect(address.link.absoluteString == "https://cairn.sonald.me/j/#some-one/\(Self.id)")
        let upload = try #require(github.sent.last)
        #expect(upload.line == "POST https://api.github.com/gists" && upload.token == "Bearer new")
        #expect(upload.body["public"] as? Bool == false && upload.body["description"] as? String == "Why?")
        #expect((upload.body["files"] as? [String: [String: String]]) == ["cairn-journey.html": ["content": "<p>"]])

        #expect(gist.signOut() && !gist.isSignedIn)
    }

    @Test(arguments: [
        (#"{"error":"access_denied"}"#, GitHubGist.Failure.declined),
        (#"{"error":"expired_token"}"#, .expired),
        (#"{"error":"device_flow_disabled","error_description":"Off."}"#, .refused("Off.")),
        // Granted, but without gists.
        (#"{"access_token":"new","scope":""}"#, .refused("unexpected answer")),
    ])
    func aSignInThatFailsStoresNothing(reply: String, failure: GitHubGist.Failure) async throws {
        let github = GitHub([(200, Self.code), (200, reply)])
        let code = try await github.gist.requestCode()
        await #expect(throws: failure) { try await github.gist.signIn(with: code) }
        #expect(github.stored == nil)
    }

    @Test func theCodeIsOnlyTypedOnGitHub() async {
        let elsewhere = Self.code.replacingOccurrences(of: "https://github.com/", with: "https://github.example/")
        await #expect(throws: GitHubGist.Failure.self) { try await GitHub([(200, elsewhere)]).gist.requestCode() }
    }

    @Test func updatingKeepsTheLinkUnlessTheGistIsGone() async throws {
        let address = try #require(GitHubGist.Address("me/" + String(repeating: "a", count: 32)))
        var github = GitHub([(200, "{}")], token: Self.signedIn)
        #expect(try await github.gist.publish("<p>", title: "Why?", over: address) == address)
        #expect(github.sent.map(\.line) == ["PATCH https://api.github.com/gists/\(address.id)"])

        github = GitHub([(404, "{}"), (201, Self.made)], token: Self.signedIn)
        #expect(try await github.gist.publish("<p>", title: "Why?", over: address).id == Self.id)

        github = GitHub([(404, "{}")], token: Self.signedIn)
        try await github.gist.delete(address)
        #expect(github.sent.map(\.line) == ["DELETE https://api.github.com/gists/\(address.id)"])
    }

    @Test func failuresSayWhatHappened() async throws {
        func failure(_ replies: [(Int, String)?], token: String = Self.signedIn) async -> GitHubGist.Failure? {
            do { _ = try await GitHub(replies, token: token).gist.publish("<p>", title: ""); return nil } catch { return error as? GitHubGist.Failure }
        }
        #expect(await failure([(401, #"{"message":"Bad credentials"}"#)]) == .signInAgain)
        #expect(await failure([(422, #"{"message":"Validation Failed"}"#)]) == .refused("Validation Failed"))
        #expect(await failure([(502, "<html>")]) == .refused("HTTP 502"))
        #expect(await failure([nil]) == .network)
        // An answer that could point the link elsewhere.
        #expect(await failure([(201, #"{"id":"../x","owner":{"login":"me"}}"#)]) != nil)
    }

    @Test func anExpiringTokenIsRenewedOnce() async throws {
        let old = #"{"access":"old","refresh":"again","expiresAt":0}"#
        var github = GitHub([(200, #"{"access_token":"new","refresh_token":"next","expires_in":28800,"scope":""}"#), (201, Self.made)], token: old)
        _ = try await github.gist.publish("<p>", title: "")
        #expect(github.sent[0].body["refresh_token"] as? String == "again" && github.sent[1].token == "Bearer new")
        #expect(github.stored?.contains("next") == true)

        github = GitHub([(200, #"{"error":"bad_refresh_token"}"#)], token: old)
        await #expect(throws: GitHubGist.Failure.signInAgain) { try await github.gist.publish("<p>", title: "") }
    }

    @Test(arguments: ["", "me", "me/xyz", "-me/0123456789abcdef0123", "me/0123456789abcdef0123/2", "a/b/0123456789abcdef0123", "me/0123456789ABCDEF0123"])
    func onlyAnOwnerAndAGistMakeALink(text: String) {
        #expect(GitHubGist.Address(text) == nil)
    }
}
