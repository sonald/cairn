import CodeInsightCore
import Foundation
import Testing
@testable import CodeInsightReaderCore

private func load(_ source: String, _ mode: LanguageMode, name: String) throws -> ReaderDocument {
    try DocumentLoader(source: { _ in Array(source.utf8) })
        .load(file: URL(fileURLWithPath: "/" + name), languageMode: mode).document
}

private func header(_ guide: IndentGuide, in document: ReaderDocument) -> String {
    String(decoding: document.bytes[Int(guide.headerRange.lowerBound)..<Int(guide.headerRange.upperBound)], as: UTF8.self)
}

@Test
func indentGuidesFollowRustBlocksAtTheirHeaderColumn() throws {
    let source = """
        impl Log {
            fn append(&mut self) {
                if self.full {

                    self.flush();
                }
            }
        }

        """
    let document = try load(source, .init(language: .rust), name: "lib.rs")
    let guides = IndentGuides.compute(for: document, tabWidth: 4)
    let byHeader = Dictionary(guides.map { (header($0, in: document), $0) }, uniquingKeysWith: { a, _ in a })
    let impl = try #require(byHeader["impl Log"])
    #expect((impl.column, impl.headerLine, impl.lastLine) == (0, 1, 7))
    let function = try #require(byHeader["fn append(&mut self)"])
    #expect((function.column, function.headerLine, function.lastLine) == (4, 2, 6))
    let branch = try #require(byHeader["if self.full"])
    #expect((branch.column, branch.headerLine, branch.lastLine) == (8, 3, 5), "ends at the last statement, not the `}`")
    #expect(IndentGuides.active(in: guides, line: 4) == branch, "the innermost block holds the blank line")
    #expect(IndentGuides.active(in: guides, line: 7) == impl)
}

@Test
func indentGuidesCoverPythonBlocksAndBreakAtColumnZeroText() throws {
    let source = """
        class Pool:
            def acquire(self):
                doc = \"\"\"
        flush left
        \"\"\"
                return doc

        x = 1

        """
    let document = try load(source, .init(language: .python), name: "pool.py")
    let guides = IndentGuides.compute(for: document, tabWidth: 4)
    let function = try #require(guides.first { header($0, in: document) == "def acquire(self)" })
    #expect((function.column, function.headerLine, function.lastLine) == (4, 2, 6))
    let starts = document.lineTable.lineStarts
    let passes = (3...6).map {
        IndentGuides.passes(
            column: function.column,
            lineIndent: IndentGuides.indent(ofLine: $0, starts: starts, bytes: document.bytes, tabWidth: 4)
        )
    }
    #expect(passes == [true, false, false, true], "the flush-left string lines break the guide")
    #expect(guides.contains { header($0, in: document) == "class Pool" && $0.lastLine == 6 })
}

@Test
func indentGuidesExpandGoTabsToTheConfiguredWidth() throws {
    let source = "package p\n\nfunc f() {\n\tif ok {\n\t\tg()\n\t}\n}\n"
    let document = try load(source, .init(language: .go), name: "p.go")
    for width in [4, 8] {
        let guides = IndentGuides.compute(for: document, tabWidth: width)
        let branch = try #require(guides.first { header($0, in: document) == "if ok" })
        #expect(branch.column == width)
    }
    #expect(IndentGuides.indent(ofLine: 5, starts: document.lineTable.lineStarts, bytes: document.bytes, tabWidth: 4) == 8)
    #expect(IndentGuides.indent(ofLine: 2, starts: document.lineTable.lineStarts, bytes: document.bytes, tabWidth: 4) == nil)
}
