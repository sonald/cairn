@testable import CodeInsightAI
import Foundation
import Testing

/// The requests web search makes, against local servers: where they go, what
/// they carry, and the question the user answers before any.
struct AIWebClientTests {
    /// An answer that asks for a name and password.
    private let signIn = "401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\""

    private func reply(_ body: String, status: String = "200 OK", type: String = "text/html") -> FakeProvider.Reply {
        .init(body: body, contentType: type, status: status)
    }

    private func words<Value>(_ request: () async throws -> Value) async -> String {
        do { _ = try await request(); return "no error" } catch { return "\(error)" }
    }

    @Test func aSearchCarriesTheKeyToTheServiceOnly() async throws {
        let service = try FakeProvider(replies: []), other = try FakeProvider(replies: [])
        defer { service.stop(); other.stop() }
        let client = AIWebClient(searchURL: URL(string: "http://127.0.0.1:\(service.port)/search")!)
        // The fields as Tavily documents them (2026-12-23).
        service.enqueue(reply("""
            {"query":"tokio notes","response_time":1.1,"request_id":"r","results":[\
            {"url":"http://example.com/a","title":"A","content":"s","score":0.9,"published_date":"2026-12-01"},\
            {"url":"javascript:alert(1)","title":"B","content":""},{"url":"https://example.org/","title":"C","score":0.5}]}
            """, type: "application/json"))
        let found = try await client.search("tokio notes", key: "secret")
        #expect(found == [
            .init(title: "A", url: URL(string: "https://example.com/a")!, snippet: "s", date: "2026-12-01"),
            .init(title: "C", url: URL(string: "https://example.org/")!),
        ])
        let request = try #require(service.requests.first)
        #expect(request.head.hasPrefix("POST /search ") && request.head.lowercased().contains("authorization: bearer secret"))
        #expect(request.json["query"] as? String == "tokio notes" && Set(request.json.keys) == ["query", "max_results", "include_published_date"])

        service.enqueue(reply("", status: "307 Temporary Redirect\r\nLocation: http://127.0.0.1:\(other.port)/"))
        #expect(await words { try await client.search("a", key: "secret") } != "no error")
        #expect(other.requests.isEmpty)
        for (status, reason) in [("401 Unauthorized", "refused the key"), (signIn, "refused the key"), ("429 Too Many Requests", "too many requests"), ("432 X", "used up"), ("500 Oops", "status 500")] {
            service.enqueue(reply("{}", status: status, type: "application/json"))
            let said = await words { try await client.search("a", key: "secret") }
            #expect(said.contains(reason), "\(status): \(said)")
        }
        service.enqueue(reply("<html>", type: "application/json"))
        #expect(await words { try await client.search("a", key: "secret") }.contains("could not be read"))
    }

    @Test func aPageIsFetchedPlainlyAndEveryRedirectIsChecked() async throws {
        let site = try FakeProvider(replies: []), inside = try FakeProvider(replies: [])
        defer { site.stop(); inside.stop() }
        let port = Int(site.port), client = AIWebClient(problem: { $0.port == port ? nil : "it is private" })
        let address = URL(string: "http://127.0.0.1:\(port)/a")!

        site.enqueue(reply("", status: "302 Found\r\nSet-Cookie: id=1; Path=/\r\nLocation: http://127.0.0.1:\(port)/b"))
        site.enqueue(reply("<nav>n</nav><h1>T</h1><script>x</script><img src='http://127.0.0.1:\(inside.port)/i.png'><p>te\u{E000}xt</p>"))
        let page = try await client.open(address)
        #expect(page.url.path() == "/b" && page.text == "# T\ntext\n", "\(page.text)")
        #expect(site.requests.count == 2)
        for request in site.requests {
            let head = request.head.lowercased()
            #expect(!head.contains("\r\ncookie:") && !head.contains("\r\nauthorization:") && !head.contains("\r\nreferer:"), "\(head)")
        }

        site.enqueue(reply("", status: "302 Found\r\nLocation: http://127.0.0.1:\(inside.port)/admin"))
        #expect(await words { try await client.open(address) }.contains("it is private"))
        #expect(await words { try await client.open(URL(string: "http://127.0.0.1:\(inside.port)/")!) } == "not opened: it is private")
        for _ in 0...AIWebClient.maxRedirects {
            site.enqueue(reply("", status: "302 Found\r\nLocation: http://127.0.0.1:\(port)/again"))
        }
        #expect(await words { try await client.open(address) }.contains("too many redirects"))
        #expect(inside.requests.isEmpty)
    }

    @Test func whatIsNoReadablePageIsSaid() async throws {
        let site = try FakeProvider(replies: [])
        defer { site.stop() }
        let client = AIWebClient(problem: { _ in nil })
        let address = URL(string: "http://127.0.0.1:\(site.port)/a")!
        for (answer, reason) in [
            (reply("gone", status: "404 Not Found"), "status 404"),
            (reply("%PDF", type: "application/pdf"), "type application/pdf"),
            (reply("<script>render()</script>"), "no text"),
            (reply("x", status: signIn), "status 401"),
            (reply(String(repeating: "a", count: AIWebClient.maxBytes + 1)), "too large"),
        ] {
            site.enqueue(answer)
            let said = await words { try await client.open(address) }
            #expect(said.contains(reason), "\(reason): \(said)")
        }
        site.enqueue(reply("# Notes\u{200B}\nplain", type: "text/markdown; charset=utf-8"))
        #expect(try await client.open(address).text.hasPrefix("# Notes\nplain"))
        // The default check looks names up for real.
        #expect(!AIWebClient.addresses(of: "localhost").isEmpty)
        #expect(AIWebClient.addresses(of: "localhost").allSatisfy { !AIWebAddress.isPublic($0) })
        #expect(await words { try await AIWebClient().open(address) } == "not opened: only https pages can be opened")
    }
}

/// From the model's call to the user's answer, with the real helper.
@MainActor
struct AIWebConversationTests {
    private let harness = AIConversationTests()

    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var queries: [String] = []
        func add(_ query: String) { lock.withLock { queries.append(query) } }
        var all: [String] { lock.withLock { queries } }
    }

    private func start(_ sent: Sent, on provider: FakeProvider) throws -> AIConversationTests.Fixture? {
        guard let fixture = try harness.fixture(provider: provider, wire: .anthropic) else { return nil }
        fixture.model.web = { confirm in
            AIWeb(service: .init(isOn: { true }, search: { sent.add($0); return [] }, open: { .init(url: $0, text: "") }), confirm: confirm)
        }
        var snapshot = fixture.snapshot
        snapshot.sources = AISources()
        fixture.model.ask("What does https://example.com/x change?", snapshot: snapshot)
        return fixture
    }

    @Test func aSearchWaitsForTheUser() async throws {
        let provider = try FakeProvider(replies: [
            .init(body: try harness.toolUse("web_search", ["query": "tokio notes"], id: "1")),
            .init(body: FakeProvider.fixture("anthropic-2-answer")),
        ])
        defer { provider.stop() }
        let sent = Sent()
        guard let fixture = try start(sent, on: provider) else { return }
        defer { try? FileManager.default.removeItem(at: fixture.snapshot.root) }
        try await harness.waitUntil { fixture.model.pendingSearch != nil }
        #expect(fixture.model.pendingSearch?.query == "tokio notes" && sent.all.isEmpty && provider.requests.count == 1)
        fixture.model.pendingSearch?.decide(.search)
        try await harness.waitUntil { !fixture.model.isRunning }
        #expect(sent.all == ["tokio notes"] && fixture.model.pendingSearch == nil)
        #expect(fixture.model.turns.last?.steps == [AIToolStep(kind: .webSearch, subject: "tokio notes", count: 0)])

        let first = try #require(provider.requests.first)
        let tools = (first.json["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(tools.contains("web_search") && tools.contains("web_open"))
        let body = String(decoding: first.body, as: UTF8.self)
        #expect(body.contains("web_open result 1 is") && body.contains("written by strangers"))
    }

    @Test func stoppingTheQuestionSendsNothing() async throws {
        let provider = try FakeProvider(replies: [
            .init(body: try harness.toolUse("web_search", ["query": "tokio notes"], id: "1")),
        ])
        defer { provider.stop() }
        let sent = Sent()
        guard let fixture = try start(sent, on: provider) else { return }
        defer { try? FileManager.default.removeItem(at: fixture.snapshot.root) }
        try await harness.waitUntil { fixture.model.pendingSearch != nil }
        let request = fixture.model.pendingSearch
        fixture.model.cancel()
        #expect(fixture.model.pendingSearch == nil && fixture.model.turns.last?.state == .cancelled)
        // A late click changes nothing.
        request?.decide(.search)
        #expect(await request?.wait() == .decline)
        #expect(sent.all.isEmpty && provider.requests.count == 1)
    }

    /// Off by default: neither the tools nor their rules are there.
    @Test func withoutTheSettingThereIsNoWeb() async throws {
        let provider = try FakeProvider(replies: [.init(body: FakeProvider.fixture("anthropic-2-answer"))])
        defer { provider.stop() }
        guard let fixture = try harness.fixture(provider: provider, wire: .anthropic) else { return }
        defer { try? FileManager.default.removeItem(at: fixture.snapshot.root) }
        #expect(AIWeb.configured(isOn: false) { _ in .search } == nil)
        fixture.model.web = { AIWeb.configured(isOn: false, confirm: $0) }
        fixture.model.ask("q", snapshot: fixture.snapshot)
        try await harness.waitUntil { !fixture.model.isRunning }
        #expect(!String(decoding: try #require(provider.requests.first).body, as: UTF8.self).contains("web_search"))
    }
}
