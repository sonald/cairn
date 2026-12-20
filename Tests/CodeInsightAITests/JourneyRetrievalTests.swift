#if os(macOS)
@testable import CodeInsightAI
import CodeInsightAppModel
import CodeInsightCore
@testable import CodeInsightEngine
import Foundation
import Testing

struct JourneyRetrievalTests {
    @Test func conclusionReadsStayInTheSameFunctionAndRejectChangedBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let code = """
        def previous():
            return "previous"

        def answer(request):
            if request.expired:
                raise Expired()
            if request.ready:
                return "yes"
            else:
                return "pending"

        def next_function():
            return "next"
        """
        let path = "answer.py"
        let url = root.appendingPathComponent(path)
        try code.write(to: url, atomically: true, encoding: .utf8)
        let snapshot = AISnapshot(root: root, revision: nil, id: nil, files: [path], source: nil, sessions: [])
        let digest = ContentID.sha256(of: Array(code.utf8))
        let data = try JSONSerialization.data(withJSONObject: [
            "id": UUID().uuidString, "question": "What happens?", "model": "test",
            "createdAt": 1, "lastOpened": 1, "index": 0,
            "contentIDs": [path: try JSONSerialization.jsonObject(with: JSONEncoder().encode(digest))],
            "steps": [["title": "Success", "path": path, "startLine": 8, "endLine": 8,
                       "explanation": "The branch returns yes.", "connection": "The operation completes."]]
        ])
        let route = try JSONDecoder().decode(Journey.self, from: data)
        let reads = try await counterexampleReads(for: route, in: snapshot)
        let text = reads.map(\.output).joined(separator: "\n")
        #expect(text.contains("raise Expired") && text.contains("pending"))
        #expect(!text.contains("previous") && !text.contains("next_function"))
        #expect(!text.contains("return \"yes\""))
        #expect(reads.flatMap(\.evidence).allSatisfy { $0.readContentID == digest })
        #expect(reads.count <= 6 && text.utf8.count <= 8192)
        try "def answer(request): return False".write(to: url, atomically: true, encoding: .utf8)
        await #expect(throws: (any Error).self) {
            _ = try await counterexampleReads(for: route, in: snapshot)
        }
    }

    @Test func strongClaimsRecognizeExclusivityWithoutMatchingIdentifierFragments() {
        #expect(strongJourneyClaim("只会触发一次"))
        #expect(strongJourneyClaim("The task ALWAYS succeeds."))
        #expect(!strongJourneyClaim("The caller invokes detectAllFrames when ready."))
    }

    @Test func gapReadsFindGuardsCallEdgesAndAssertionsWithoutDuplicatingSource() async throws {
        let files = [
            "entry.swift": """
            func forwardFrame(_ frame: Frame) {
                guard frame.ready else { return }
                let result = dispatchFrame(frame)
                return result
            }
            func unrelated() { return }
            """,
            "transport.swift": "func dispatchFrame(_ frame: Frame) {\n    consume(frame)\n}\n",
            "caller.swift": "func receiveMessage() {\n    forwardFrame(message)\n}\n",
            "tests.py": "def test_ready():\n    assert forwardFrame(message)\n",
            "noise.swift": "func dispatchFrameLegacy() { return }",
        ]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (name, code) in files {
            try code.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let snapshot = AISnapshot(root: root, revision: nil, id: nil, files: Array(files.keys), source: nil, sessions: []).forJourney()
        let queries = [JourneyQuery(claim: "dispatch", terms: ["forwardFrame", "dispatchFrame"])]
        let initial = try [1, 3].map { try AITools.read("entry.swift", from: $0, to: $0, step: $0, in: snapshot) }
        let reads = try await journeyGapReads(in: snapshot, queries: queries, initial: initial)
        let text = reads.map(\.output).joined(separator: "\n")
        #expect(text.contains("guard frame.ready"))
        #expect(text.contains("return result"))
        #expect(text.contains("func dispatchFrame("))
        #expect(text.contains("forwardFrame(message)"))
        #expect(text.contains("assert forwardFrame"))
        #expect(!text.contains("unrelated") && !text.contains("Legacy"))
        let spans = reads.flatMap(\.evidence)
        #expect(spans.contains { $0.path == "caller.swift" })
        #expect(spans.allSatisfy { $0.readContentID != nil })
        #expect(spans.filter { $0.path == "entry.swift" }.allSatisfy {
            $0.startLine == 2 && $0.endLine == 2 || $0.startLine >= 4
        })
        #expect(reads.count <= 8 && text.utf8.count <= 12 * 1024)

        // Changing the file after the initial read must never extend old
        // evidence with adjacent lines from the new version.
        try "func forwardFrame() { return }".write(
            to: root.appendingPathComponent("entry.swift"), atomically: true, encoding: .utf8)
        let changed = try await journeyGapReads(in: snapshot, queries: queries, initial: initial)
        #expect(!changed.flatMap(\.evidence).contains { $0.path == "entry.swift" })
    }

    @MainActor
    @Test func remoteRankingSkipsCacheMissesAndCannotAuthorizeChangedSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("dispatch.py")
        try "def dispatchFrame():\n    return 1\n".write(to: file, atomically: true, encoding: .utf8)

        // Supply an actual RemoteSnapshot backed by a local shell, without
        // creating a user-visible remote project or requiring a network.
        let model = AppModel()
        await model.openProject(root: root).value
        let link = try SSHTransport(remotePath: root.path,
                                    commandPrefix: ["/bin/sh", "-c", "exec /bin/zsh -c \"$*\"", "ssh"])
        defer { link.close() }
        let queries = [JourneyQuery(claim: "entry", terms: ["dispatchFrame"])]
        model.projectSearch.setTextSnapshot(try RemoteSnapshot(transport: link))
        let cold = try #require(AISnapshot(model: model)).forJourney()
        let coldRanges = try await journeyRanges(in: cold, queries: queries, excluding: [])
        #expect(coldRanges.isEmpty)
        // Direct reads still work, even when there is no speculative cache.
        #expect(try AITools.read("dispatch.py", from: 1, to: 2, step: 1, in: cold).count == 2)

        model.projectSearch.setTextSnapshot(try RemoteSnapshot(transport: link, sourceBytes: SourceByteCache()))
        let warm = try #require(AISnapshot(model: model)).forJourney()
        let reads = try await journeyReads(in: warm, queries: queries, excluding: [])
        #expect(reads.first?.evidence.first?.path == "dispatch.py")
        try "def replacement():\n    return 2\n".write(to: file, atomically: true, encoding: .utf8)
        let hints = try await journeyIndexHints(in: warm, question: "dispatchFrame")
        #expect(hints.contains("dispatch.py:1"))
        #expect(!hints.contains("dispatchFrame"))
        let stale = try await journeyReads(in: warm, queries: queries, excluding: [])
        #expect(stale.isEmpty)
    }

    @Test func crossLanguagePlanIncludesBranchesTestsAndAnUnpredictedHelper() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = [
            "Inbox.swift": "// 消息 🌐\r\n\r\nfunc sendEvent() {\r\n    dispatchFrame()\r\n}\r\n\r\nfunc unrelated() {}\r\n",
            "event.rs": "match command {\n    Event::Ready => {\n        acknowledge();\n    }\n}\n",
            "helper.swift": "func dispatchFrame() {\n    flush()\n}\n",
            "tests.py": "def test_ready():\n    assert sendEvent()\n",
            "outside.swift": "func sendEvent() { fatalError() }"
        ]
        for (name, code) in files {
            try code.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let visible = files.keys.filter { $0 != "outside.swift" }
        let snapshot = AISnapshot(root: root, revision: nil, id: nil, files: visible, source: nil, sessions: [])
        let queries = [JourneyQuery(claim: "entry", terms: ["sendEvent"]),
                       JourneyQuery(claim: "protocol", terms: ["Event::Ready"])]
        let initial = try await journeyRanges(in: snapshot, queries: queries, excluding: [])
        let entry = try #require(initial.first { $0.path == "Inbox.swift" })
        #expect(entry.first == 3 && entry.last == 5)
        #expect(initial.contains { $0.path == "event.rs" && $0.first <= 2 && $0.last >= 4 })
        #expect(initial.contains { $0.path == "tests.py" })
        #expect(!initial.contains { $0.path == "outside.swift" || $0.path == "helper.swift" })
        let extra = try await journeyRanges(in: snapshot, queries: queries, excluding: initial)
        #expect(extra.map(\.path) == ["helper.swift"])
        let hints = try await journeyIndexHints(in: snapshot, question: "sendEvent")
        #expect(hints.contains("Inbox.swift:3"))
        #expect(!hints.contains("outside.swift"))
    }

    @Test func broadMatchesRespectBothBudgetsAndDoNotStarveTheRareGoal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = (0..<48).map { "event\($0).swift" }
        for file in files {
            let name = file == files.last ? "rareTrigger" : "sendEvent"
            let code = "func \(name)() {\n" + String(repeating: "    // " + String(repeating: "x", count: 280) + "\n", count: 9) + "}\n"
            try code.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let snapshot = AISnapshot(root: root, revision: nil, id: nil, files: files, source: nil, sessions: []).forJourney()
        let queries = [JourneyQuery(claim: "common", terms: ["sendEvent"]),
                       JourneyQuery(claim: "rare", terms: ["rareTrigger"])]
        let first = try await journeyRanges(in: snapshot, queries: queries, excluding: [])
        #expect(first.contains { $0.path == files.last })
        let more = try await journeyRanges(in: snapshot, queries: queries, excluding: first)
        #expect(Set(first.map(\.path)).isDisjoint(with: more.map(\.path)))
        for (locations, maxReads, maxBytes) in [(first, 16, 28_672), (more, 6, 10_240)] {
            let total = try locations.reduce(0) { size, location in
                let read = try AITools.read(location.path, from: location.first, to: location.last, step: 1, in: snapshot)
                return size + read.output.utf8.count
            }
            #expect(locations.count <= maxReads)
            #expect(total > 0 && total <= maxBytes)
        }
        let hints = try await journeyIndexHints(in: snapshot, question: "sendEvent")
        #expect(hints.utf8.count <= 4096)
    }
}
#endif
