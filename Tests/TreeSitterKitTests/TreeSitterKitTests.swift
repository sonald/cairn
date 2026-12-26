import CTreeSitterRust
import CTreeSitterPython
import Testing
import TreeSitterKit

/// The Python scanner stores its indents in a 1024-byte buffer. A string open
/// at 511 levels makes the stored size odd, so one more indent used to overflow.
@Test
func parsesPythonNestedPastTheScannerStateBuffer() throws {
    func nestedSource(depth: Int) -> String {
        let blocks = (0..<depth).map { String(repeating: " ", count: $0) + "if x:\n" }
        return blocks.joined() + String(repeating: " ", count: depth) + "y = 'a'\n"
    }

    let parser = try #require(makePythonParser())
    let fitting = try #require(parser.parse(Array(nestedSource(depth: 510).utf8)))
    #expect(fitting.rootNode.hasError == false)

    // Indents that do not fit are dropped, so only the absence of a crash and a
    // usable parser afterwards are guaranteed.
    for depth in [511, 512, 600] {
        _ = try #require(parser.parse(Array(nestedSource(depth: depth).utf8)))
    }
    let next = try #require(parser.parse(Array("x = 1\n".utf8)))
    #expect(next.rootNode.hasError == false)
}

private func makeRustParser() -> Parser? {
    guard let language = tree_sitter_rust() else { return nil }
    return Parser(language: language)
}

private func makePythonParser() -> Parser? {
    guard let language = tree_sitter_python() else { return nil }
    return Parser(language: language)
}

@Test
func cancellableParseMatchesPlainParseWhenNotCancelled() throws {
    let rust = try #require(makeRustParser())
    let python = try #require(makePythonParser())
    let inputs: [(Parser, String)] = [
        (rust, ""),
        (rust, "fn main() { let s = \"héllo — 你好 🎉\"; }\n"),
        (rust, String(repeating: "fn f() { g(1, 2); }\n", count: 2_000)),
        (python, "def f(x):\n    return x  # ünïcode\n"),
    ]
    for (parser, source) in inputs {
        let bytes = Array(source.utf8)
        let plain = try #require(parser.parse(bytes))
        let cancellable = try #require(parser.parse(bytes, shouldCancel: { false }))
        #expect(cancellable.rootNode.sExpression == plain.rootNode.sExpression)
        #expect(cancellable.rootNode.byteRange == plain.rootNode.byteRange)
    }
}

@Test
func cancellableParseHaltsAtTheFirstCancelledPoll() throws {
    let parser = try #require(makeRustParser())
    let bytes = Array(String(repeating: "fn f() { g(1, 2); }\n", count: 20_000).utf8)

    var completePolls = 0
    _ = try #require(parser.parse(bytes, shouldCancel: {
        completePolls += 1
        return false
    }))

    var cancelledPolls = 0
    let cancelled = parser.parse(bytes, shouldCancel: {
        cancelledPolls += 1
        return cancelledPolls == 3
    })
    #expect(cancelled == nil)
    #expect(cancelledPolls == 3)
    #expect(completePolls > 3, "a complete parse keeps polling beyond the cancelled point")

    let next = Array("struct Other;".utf8)
    let reused = try #require(parser.parse(next))
    let fresh = try #require(makeRustParser()?.parse(next))
    #expect(reused.rootNode.sExpression == fresh.rootNode.sExpression)
    #expect(reused.rootNode.byteRange == fresh.rootNode.byteRange)
}
