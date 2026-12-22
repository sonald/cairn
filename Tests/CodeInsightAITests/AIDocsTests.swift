@testable import CodeInsightAI
@testable import CodeInsightAppModel
import CodeInsightCore
import Foundation
import Testing

/// Looking a name up in the documentation installed on this Mac: the model
/// gives names and numbers, never addresses, and gets one entry's text.
struct AIDocsTests {
    // The addresses and the markup around the anchors follow Dash 8.1.1's own
    // pages (2026-12-22).
    private static let pages = "http://127.0.0.1:60813/Dash"

    private static func entry(_ name: String, _ kind: String, _ docset: String, _ page: String,
                              platform: String = "") -> DocumentationCandidate {
        DocumentationCandidate(name: name, kind: kind, docset: docset, loadURL: URL(string: "\(pages)/\(page)")!,
                               sourceName: "Dash", platform: platform)
    }

    private static let mutex = """
        <html><body><nav>Crates</nav><main><div class="main-heading"><h1>Struct Mutex</h1></div>
        <details class="toggle method-toggle" open="true"><summary><a class="dashAnchor" name="//dash_ref_1/Method/new/0"></a>\
        <section id="method.new"><h4 class="code-header">pub const fn new(t: T)</h4></section></summary>
        <div class="docblock"><p>Creates a new mutex.</p></div></details>
        <details class="toggle method-toggle" open="true"><summary><a class="dashAnchor" name="//dash_ref_2/Method/lock/0"></a>\
        <a name="dash_method_5"></a><section id="method.lock" class="method"><a class="src" href="x">Source</a>\
        <a href="#method.lock" class="anchor">§</a><h4 class="code-header">pub fn <a>lock</a>(&amp;self) -&gt; LockResult</h4></section></summary>
        <div class="docblock"><p>Acquires a mutex, blocking <code>the</code> thread.</p>
        <pre><code>let a = 1;

          lock();</code></pre></div></details></main></body></html>
        """

    private actor Library: DocumentationSource {
        nonisolated let name = "Dash"
        let state: DocumentationAvailability
        let results: [DocumentationCandidate]
        let html: String
        private(set) var languages: [LanguageID?] = []

        init(_ results: [DocumentationCandidate], html: String = "", state: DocumentationAvailability = .available) {
            self.results = results
            self.html = html
            self.state = state
        }

        func availability() async -> DocumentationAvailability { state }
        func search(_ query: String, language: LanguageID?) async throws -> [DocumentationCandidate] {
            languages.append(language)
            return DashDocumentationSource.ranked(results, language: language)
        }
        nonisolated func isExactMatch(_ candidate: DocumentationCandidate, for query: String) -> Bool {
            DashDocumentationSource.isExactMatch(name: candidate.name, loadURL: candidate.loadURL, query: query)
        }
        func page(_ candidate: DocumentationCandidate) async throws -> Data { Data(html.utf8) }
    }

    private func snapshot(_ source: (any DocumentationSource)?, language: LanguageID? = nil) -> AISnapshot {
        var snapshot = AISnapshot(root: URL(fileURLWithPath: "/project"), revision: nil, id: nil, files: [],
                                  source: { _ in [] }, sessions: [])
        snapshot.sources = AISources()
        snapshot.docs = source.map { AIDocs(source: $0, language: language) }
        return snapshot
    }

    private func call(_ arguments: String, in snapshot: AISnapshot) async -> (output: String, step: AIToolStep, evidence: [AIEvidence]) {
        await AITools.run(AIToolCall(callID: "1", name: "docs", arguments: Data(arguments.utf8)), step: 1, in: snapshot)
    }

    @Test func theOneExactEntryComesBackAsNumberedText() async throws {
        let snapshot = snapshot(Library([
            Self.entry("lock", "Method", "Rust", "a/doc.rust-lang.org/1.100.0/std/sync/struct.Mutex.html#//dash_ref_2/Method/lock/0", platform: "rust"),
            Self.entry("try_lock", "Method", "Rust", "a/doc.rust-lang.org/1.100.0/std/sync/struct.Mutex.html#//dash_ref_3/Method/try_lock/0", platform: "rust"),
        ], html: Self.mutex), language: .rust)
        let answer = await call(#"{"query":"Mutex::lock"}"#, in: snapshot)
        #expect(answer.output == """
            lock (Method) in the Rust documentation, doc.rust-lang.org/1.100.0/std/sync/struct.Mutex.html; its version may differ from the one the project uses
            @1 · lines 1–7 of 7 · documentation: Mutex::lock · Rust
            1\t#### pub fn lock(&self) -> LockResult
            2\tAcquires a mutex, blocking `the` thread.
            3\t```
            4\tlet a = 1;
            5\t
            6\t  lock();
            7\t```
            """, "\(answer.output)")
        #expect(answer.step == AIToolStep(kind: .docs, subject: "Mutex::lock", count: 1))
        #expect(answer.evidence.first?.source == 1)
        // Read on, and cited, like any other source; never judged out of date.
        let source = try #require(snapshot.sources?[1])
        #expect(source.docset == "Rust" && source.query == "Mutex::lock" && !source.hasChanged)
        #expect(try AITools.read("@1", from: 6, to: nil, step: 2, in: snapshot).output.contains("6\t  lock();"))
        #expect(AIGuideModel.checkSources(in: "Blocks (`@1:2`).", against: snapshot.sources).sources == [source])
        #expect(try JSONDecoder().decode(AISource.self, from: JSONEncoder().encode(source)) == source)
        _ = await call(#"{"query":"Mutex::lock"}"#, in: snapshot)
        #expect(snapshot.sources?[2] == nil)
    }

    @Test func severalEntriesAreListedAndOneIsOpenedByNumber() async throws {
        let library = Library((1...12).map {
            Self.entry("acquire_\($0)", "Method", "Python", "p/doc/library/m\($0).html#//apple_ref/Method/m.acquire_\($0)")
        } + [
            Self.entry("acquire", "Method", "tokio", "t/docs/tokio/sync/struct.Semaphore.html#//dash_ref_7/Method/acquire/0"),
            Self.entry("acquire", "Method", "Py\nthon", "p/doc/library/threading.html#//apple_ref/Method/threading.Lock.acquire"),
        ], html: "<p>before</p><dl><a name='//apple_ref/Method/threading.Lock.acquire'></a><dt>acquire()</dt><dd>Takes it.</dd><dt>release()</dt><dd>No.</dd></dl>")
        let snapshot = snapshot(library)
        let list = await call(#"{"query":"acquire"}"#, in: snapshot)
        #expect(list.output.hasPrefix("""
            14 entries for "acquire", 2 of exactly that name
              1. acquire (Method) · tokio · docs/tokio/sync/struct.Semaphore.html
              2. acquire (Method) · Py thon · doc/library/threading.html
              3. acquire_1 (Method) · Python · doc/library/m1.html

            """), "\(list.output)")
        #expect(list.output.contains("… 4 more") && !list.output.contains("127.0.0.1"))
        #expect(list.step.count == 14 && list.evidence.isEmpty)

        let opened = await call(#"{"result":2}"#, in: snapshot)
        #expect(opened.output.hasSuffix("1\tacquire()\n2\t  Takes it."), "\(opened.output)")
        #expect(opened.step.subject == "acquire")
        // The numbers go on: an earlier list stays valid.
        #expect(await call(#"{"query":"acquire"}"#, in: snapshot).output.contains("  11. acquire "))
        for wrong in [#"{"result":99}"#, #"{"result":0}"#, #"{"result":\#(Int.min)}"#, "{}", #"{"query":"a","result":1}"#, #"{"query":" "}"#,
                      #"{"url":"http://127.0.0.1:1/"}"#] {
            #expect(await call(wrong, in: snapshot).output.hasPrefix("error: "), "\(wrong)")
        }
    }

    /// Copies within one docset are one entry; two libraries' are not.
    @Test func namesakesInTwoLibrariesAreListed() async {
        let std = ["sync", "sync/poison"].map {
            Self.entry("lock", "Method", "Rust", "a/std/\($0)/struct.Mutex.html#//dash_ref_2/Method/lock/0", platform: "rust")
        }
        let tokio = Self.entry("lock", "Method", "tokio", "t/tokio/sync/struct.Mutex.html#//dash_ref_2/Method/lock/0", platform: "crate")
        let copies = await call(#"{"query":"Mutex::lock"}"#, in: snapshot(Library(std, html: Self.mutex), language: .rust))
        #expect(copies.output.hasPrefix("lock (Method) in the Rust documentation, std/sync/struct.Mutex.html;"), "\(copies.output)")
        let both = await call(#"{"query":"Mutex::lock"}"#, in: snapshot(Library(std + [tokio], html: Self.mutex), language: .rust))
        #expect(both.output.hasPrefix("3 entries for \"Mutex::lock\", 3 of exactly that name"), "\(both.output)")
    }

    /// A lone hit of another name is not what was asked for.
    @Test func aFuzzyHitIsOnlyListed() async {
        let answer = await call(#"{"query":"FilesystemPermission"}"#, in: snapshot(Library([
            Self.entry("permissions", "Function", "C++", "c/en.cppreference.com/cpp/filesystem/permissions.html"),
        ])))
        #expect(answer.output.hasPrefix("1 entries for \"FilesystemPermission\", none of exactly that name"))
        #expect(await call(#"{"query":"x"}"#, in: snapshot(Library([]))).output.contains("has no entry"))
    }

    @Test func whyThereIsNoAnswerIsSaid() async {
        for (state, reason) in [(DocumentationAvailability.notRunning, "is not running"), (.apiDisabled, "API server is off"),
                                (.notInstalled, "no longer installed")] {
            let answer = await call(#"{"query":"x"}"#, in: snapshot(Library([], state: state)))
            #expect(answer.output.hasPrefix("error: ") && answer.output.contains(reason))
            #expect(answer.step.count == nil)
        }
        #expect(await call(#"{"query":"x"}"#, in: snapshot(nil)).output.hasPrefix("error: "))
        // Journeys do not offer it.
        #expect(await call(#"{"query":"x"}"#, in: snapshot(Library([])).forJourney()).output.hasPrefix("error: "))
    }

    @Test func aRunStartsItsOwnNumbersInItsLanguage() async {
        let library = Library([])
        let docs = AIDocs(source: library, language: .python).fresh(for: .go)
        var snapshot = snapshot(library)
        snapshot.docs = docs
        _ = await call(#"{"query":"x"}"#, in: snapshot)
        #expect(await library.languages == [.go])
    }

    // MARK: Page text

    private func text(_ html: String, _ fragment: String? = nil) -> String? {
        DocumentationText.extract(Data(html.utf8), fragment: fragment)?.text
    }

    @Test func anEntryIsCutFromItsPage() {
        // Sphinx: the anchor stands before the term.
        let sphinx = """
            <section id="os"><h1>os</h1><dl><a class="dashAnchor" name="//apple_ref/Function/os.getenv"></a>
            <dt id="os.getenv">os.getenv(<em>key</em>)<a class="headerlink" href="#x">¶</a></dt><dd><p>Returns it.</p>
            <dl><dt>key</dt><dd>The name.</dd></dl></dd></dl><dl><dt id="os.getenvb">os.getenvb</dt><dd>Bytes.</dd></dl></section>
            """
        #expect(text(sphinx, "//apple_ref/Function/os.getenv") == "os.getenv(key)\n  Returns it.\n  key\n    The name.\n")
        #expect(text(sphinx, "os.getenvb") == "os.getenvb\n  Bytes.\n")
        // Go: a heading and what follows; an example's anchor does not end it.
        let go = """
            <div><a name="//dash_ref_Getenv/Function/Getenv/0"></a><h4 id="Getenv">func Getenv</h4><pre>func Getenv(key string)</pre>
            <p>Getenv retrieves it.</p><a name="//dash_ref_example%2DGetenv/Sample/Getenv/0"></a><details><summary>Example</summary></details>
            <h4>func Getpid</h4><p>No.</p></div>
            """
        #expect(text(go, "//dash_ref_Getenv/Function/Getenv/0")
            == "#### func Getenv\n```\nfunc Getenv(key string)\n```\nGetenv retrieves it.\nExample\n")
        // Dash writes the anchor encoded, so it is compared as written.
        #expect(text(go, "//dash_ref_example%2DGetenv/Sample/Getenv/0") == "Example\n")
        // A wrapped heading's text follows its wrapper.
        #expect(text("<div><div><h2 id='s'>Syntax</h2></div><p>a</p><div><h3>b</h3></div><div><h2>c</h2></div></div>", "s")
            == "## Syntax\na\n### b\n")
        // rustdoc fields and variants have their description after them.
        #expect(text("<span id='structfield.a'><code>a: u8</code></span><div class='docblock'>First.</div><span>b</span>", "structfield.a")
            == "`a: u8`\nFirst.\n")
        // The page's title stands for the page.
        #expect(text("<main><a name='x'></a><h1>T</h1><p>a</p></main><p>b</p>", "x") == "# T\na\n")
    }

    @Test func aPageWithoutTheAnchorIsReadWhole() async {
        let page = DocumentationText.extract(Data("<header>Site</header><nav>n</nav><p>All</p>".utf8), fragment: "gone")
        #expect(page?.text == "All\n" && page?.isMissing == true)
        #expect(DocumentationText.extract(Data("<p>All</p>".utf8), fragment: nil)?.isMissing == false)
        #expect(DocumentationText.extract(Data(), fragment: nil) == nil)
        let answer = await call(#"{"query":"a"}"#, in: snapshot(Library([Self.entry("a", "Class", "X", "d/a.html#gone")], html: "<p>All</p>")))
        #expect(answer.output.contains("does not mark where this entry is") && answer.output.hasSuffix("1\tAll"))
    }

    /// The model gets what the panel shows: nothing hidden, run or fetched.
    @Test func hiddenAndActivePartsAreLeftOut() {
        #expect(text("""
            <p>a<script>s</script><style>s</style><img src="x" alt="i"><span style="display: none">h</span><b hidden>h</b>\
            <iframe src="x">f</iframe><button>Copy</button>\u{200B}\u{202E}b &lt;c&gt;</p><!-- comment -->
            """) == "ab <c>\n")
        #expect(text("<!DOCTYPE html [<!ENTITY x SYSTEM \"file:///etc/hosts\">]><p>[&x;]</p>")?.contains("localhost") == false)
        #expect(text("<table><tr><th>A</th><th>B</th></tr><tr><td><p>1</p></td><td>2</td></tr></table><ul><li>x<ul><li>y</li></ul></li></ul>")
            == "A | B\n1 | 2\n- x\n  - y\n")
        // Long lines wrap, code does not; absurd nesting ends quietly.
        let words = Array(repeating: "word", count: 60).joined(separator: " ")
        #expect(text("<p>\(words)</p>")?.split(separator: "\n").allSatisfy { $0.count <= DocumentationText.columns } == true)
        #expect(text("<pre>\(words)</pre>")?.contains(words) == true)
        _ = text(String(repeating: "<div>", count: 20_000) + "x")
    }

    // MARK: Fetching from Dash

    private func reply(_ body: String, status: String = "200 OK") -> FakeProvider.Reply {
        .init(body: body, contentType: "text/html", status: status)
    }

    @Test func pagesComeOnlyFromWhereDashServesThemNow() async throws {
        let api = try FakeProvider(replies: []), pages = try FakeProvider(replies: []), other = try FakeProvider(replies: [])
        defer { api.stop(); pages.stop(); other.stop() }
        let status = FileManager.default.temporaryDirectory.appendingPathComponent("dash-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: status) }
        try #"{"port":\#(api.port)}"#.write(to: status, atomically: true, encoding: .utf8)
        let dash = DashDocumentationSource(isInstalled: { true }, isRunning: { true }, statusFile: status)
        func page(_ url: String) async throws -> String {
            String(decoding: try await dash.page(DocumentationCandidate(
                name: "a", kind: "", docset: "", loadURL: URL(string: url)!, sourceName: "Dash")), as: UTF8.self)
        }
        let address = "http://127.0.0.1:\(pages.port)/Dash/x/a.html"
        // Nothing is known of the pages' port before a search.
        await #expect(throws: DocumentationSourceError.outdatedPage) { try await page(address) }
        api.enqueue(reply(#"{"docsets":[{"identifier":"x"}]}"#))
        api.enqueue(reply(#"{"results":[{"name":"a","load_url":"\#(address)#//dash_ref_a%2Db/Method/a/0"}]}"#))
        let found = try #require(try await dash.search("a", language: nil).first)
        #expect(found.loadURL.fragment(percentEncoded: true) == "//dash_ref_a%2Db/Method/a/0")
        pages.enqueue(reply("<p>a</p>"))
        #expect(try await page(address).contains("<p>a</p>"))

        for url in ["http://127.0.0.1:\(other.port)/Dash/x/a.html", "http://localhost:\(pages.port)/Dash/x/a.html",
                    "https://127.0.0.1:\(pages.port)/Dash/x/a.html", "http://me@127.0.0.1:\(pages.port)/Dash/x/a.html",
                    "http://127.0.0.1.example.com:\(pages.port)/a.html", "file:///etc/hosts"] {
            await #expect(throws: DocumentationSourceError.outdatedPage, "\(url)") { try await page(url) }
        }
        #expect(other.requests.isEmpty && pages.requests.count == 1)

        // A redirect stays on the server that was asked.
        pages.enqueue(reply("", status: "302 Found\r\nLocation: http://127.0.0.1:\(pages.port)/Dash/x/b.html"))
        pages.enqueue(reply("<p>b</p>"))
        #expect(try await page(address).contains("<p>b</p>"))
        pages.enqueue(reply("", status: "302 Found\r\nLocation: http://127.0.0.1:\(other.port)/b.html"))
        await #expect(throws: DocumentationSourceError.http(302)) { try await page(address) }
        #expect(other.requests.isEmpty)
        pages.enqueue(reply(String(repeating: "a", count: DashDocumentationSource.maxPageBytes + 1)))
        await #expect(throws: DocumentationSourceError.tooLarge) { try await page(address) }

        // A search that names no page leaves none known.
        api.enqueue(reply(#"{"results":[{}]}"#))
        api.enqueue(reply(#"{"docsets":[{"identifier":"x"}]}"#))
        api.enqueue(reply(#"{"results":[{}]}"#))
        #expect(try await dash.search("b", language: nil).isEmpty)
        await #expect(throws: DocumentationSourceError.outdatedPage) { try await page(address) }
        api.enqueue(reply(#"{"results":[{"name":"a","load_url":"\#(address)"}]}"#))
        _ = try await dash.search("a", language: nil)
        pages.enqueue(reply("<p>c</p>"))
        #expect(try await page(address).contains("<p>c</p>"))

        // Once Dash has restarted, its old page port may be anyone's.
        try #"{"port":\#(other.port)}"#.write(to: status, atomically: true, encoding: .utf8)
        await #expect(throws: DocumentationSourceError.outdatedPage) { try await page(address) }
    }
}
