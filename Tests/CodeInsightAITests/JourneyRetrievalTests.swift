#if os(macOS)
@testable import CodeInsightAI
import Foundation
import Testing

struct JourneyRetrievalTests {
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
