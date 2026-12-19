import CodeInsightCore
@testable import CodeInsightEngine
import Foundation
import Testing

@Test
func swiftIndexResolvesExtensionCallsWithoutChoosingAnOverload() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try """
    struct Reader { let title: String }
    extension Reader {
        func show(_ text: String) {}
        func show(_ number: Int) {}
    }
    """.write(to: root.appendingPathComponent("Reader.swift"), atomically: true, encoding: .utf8)
    try """
    /* func hidden() { /* nested */ } */
    func open(reader: Reader) { reader.show("func fake() {}") }
    """.write(to: root.appendingPathComponent("Open.swift"), atomically: true, encoding: .utf8)
    let session = try ProjectIndexer().index(root: root, language: .swift)
    let context = QueryContext(snapshotID: session.snapshotID, analysisProfileID: session.analysisProfile.id, generation: 1)
    let listing = try session.projectSymbols(context: context)
    #expect(listing.symbols.filter { $0.name == "show" && $0.parentFacetIndex != nil }.count == 2)
    #expect(!listing.symbols.contains { ["fake", "hidden"].contains($0.name) })
    let file = try #require(session.manifest.files.first { session.paths.resolve($0.pathID) == "Open.swift" })
    let call = try #require(session.content(at: file.pathID)?.1.calls.first)
    let targets = try session.resolve(file: file.pathID, offset: call.nameRange.lowerBound, context: context)
    #expect(targets.map(\.certainty) == [.possible, .possible])
    #expect(targets.allSatisfy { session.paths.resolve($0.target.pathID) == "Reader.swift" })
}
