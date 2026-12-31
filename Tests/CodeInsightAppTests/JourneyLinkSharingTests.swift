import Foundation
import Testing
@testable import CodeInsightAI
@testable import CodeInsightApp

@MainActor
struct JourneyLinkSharingTests {
    private static let id = "0123456789abcdef0123"

    private final class GitHub: @unchecked Sendable {
        private let lock = NSLock()
        private var token: String?
        private var replies: [(Int, String)]
        private var lines: [String] = []
        private var bodies: [String] = []
        private var waits = false
        init(token: String?, _ replies: [(Int, String)], waits: Bool = false) { (self.token, self.replies, self.waits) = (token, replies, waits) }
        var sent: [String] { lock.withLock { lines } }
        var lastBody: String { lock.withLock { bodies.last ?? "" } }
        func approve() { lock.withLock { waits = false } }

        var gist: GitHubGist {
            GitHubGist(clientID: "test", exists: { self.lock.withLock { self.token != nil } }, read: { self.lock.withLock { self.token } },
                       write: { text in self.lock.withLock { self.token = text.isEmpty ? nil : text }; return true },
                       load: { request in
                           try self.lock.withLock {
                               self.lines.append("\(request.httpMethod ?? "") \(request.url!.path)")
                               self.bodies.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
                               guard !self.replies.isEmpty else { throw URLError(.timedOut) }
                               let reply = self.replies.removeFirst()
                               return (Data(reply.1.utf8), HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: nil, headerFields: nil)!)
                           }
                       },
                       pause: { _ in while self.lock.withLock({ self.waits }) { try await Task.sleep(for: .milliseconds(5)) } })
        }
    }

    private static let made = (201, #"{"id":"0123456789abcdef0123","owner":{"login":"me"}}"#)
    private static let code = (200, """
        {"device_code":"device","user_code":"ABCD-1234","verification_uri":"https://github.com/login/device","interval":5}
        """)

    private func defaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: NSTemporaryDirectory() + "cairn-links-\(UUID().uuidString)"))
    }

    @Test func aLinkIsCopiedKeptAndTakenBack() async throws {
        let defaults = try defaults(), route = UUID()
        var copied: [String] = []
        let github = GitHub(token: nil, [
            Self.code, (200, #"{"access_token":"new","scope":"gist"}"#), Self.made, (200, "{}"), (204, ""),
        ])
        let link = JourneyLinkSharing(route: route, gist: github.gist, defaults: defaults) { copied.append($0) }
        #expect(link.address == nil && !link.isSignedIn)
        link.publish(title: "Why?", page: { "<p>" })
        await link.task?.value
        #expect(link.phase == .idle && link.isSignedIn && link.copied && !link.isBusy)
        #expect(copied == ["https://cairn.sonald.me/j/#me/\(Self.id)"])

        // Another run of the app writes over the same gist.
        let later = JourneyLinkSharing(route: route, gist: github.gist, defaults: defaults) { copied.append($0) }
        #expect(later.address == link.address)
        #expect(JourneyLinkSharing(route: UUID(), gist: github.gist, defaults: defaults).address == nil)
        later.publish(title: "Why?", page: { "<p>" })
        await later.task?.value
        #expect(copied.count == 2 && copied[0] == copied[1])
        later.delete()
        await later.task?.value
        #expect(later.address == nil && !later.copied)
        #expect(JourneyLinkSharing(route: route, gist: github.gist, defaults: defaults).address == nil)
        #expect(github.sent == ["POST /login/device/code", "POST /login/oauth/access_token", "POST /gists",
                                "PATCH /gists/\(Self.id)", "DELETE /gists/\(Self.id)"])
    }

    @Test func anEditDuringTheSignInIsNotUploaded() async throws {
        let github = GitHub(token: nil, [Self.code, (200, #"{"access_token":"new","scope":"gist"}"#), Self.made], waits: true)
        let link = JourneyLinkSharing(route: UUID(), gist: github.gist, defaults: try defaults()) { _ in }
        let draft = JourneyShareDraft(journey: SharedJourney(
            question: "Agreed title", steps: [], model: "fixture", createdAt: Date(timeIntervalSince1970: 0)))
        draft.origin = .uncommitted
        draft.journey.note = "Agreed note."
        link.publish(title: draft.journey.question, page: draft.page)
        let task = try #require(link.task)
        while link.phase == .working { await Task.yield() }
        draft.journey.question = "Later title"
        draft.journey.note = "Later note."
        github.approve()
        await task.value
        #expect(link.address != nil && github.sent.last == "POST /gists")
        #expect(github.lastBody.contains("Agreed title") && github.lastBody.contains("Agreed note."))
        #expect(!github.lastBody.contains("Later"))
    }

    @Test func aFailureKeepsTheLinkAndASignInCanBeGivenUp() async throws {
        let defaults = try defaults(), route = UUID()
        defaults.set([route.uuidString: "me/\(Self.id)"], forKey: JourneyLinkSharing.defaultsKey)
        let failing = JourneyLinkSharing(route: route, gist: GitHub(token: #"{"access":"old"}"#, []).gist, defaults: defaults) { _ in }
        failing.delete()
        await failing.task?.value
        #expect(failing.phase == .failed(localized("journey.link.network")) && failing.address != nil)

        let waiting = JourneyLinkSharing(route: UUID(), gist: GitHub(token: nil, [Self.code], waits: true).gist, defaults: defaults) { _ in }
        waiting.publish(title: "", page: { "" })
        let task = try #require(waiting.task)
        while waiting.phase == .working { await Task.yield() }
        guard case .signingIn(let code) = waiting.phase else { return #expect(Bool(false), "no code shown") }
        #expect(code.text == "ABCD-1234")
        waiting.cancelSignIn()
        await task.value
        #expect(waiting.phase == .idle && waiting.address == nil && !waiting.isBusy)
    }
}
