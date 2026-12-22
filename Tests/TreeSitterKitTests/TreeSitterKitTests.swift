import CTreeSitterRust
import CTreeSitterPython
import CTreeSitterTypeScript
import Testing
import TreeSitterKit

@Test
func parsesRustSource() throws {
    let source = """
        use std::fmt;

        fn run() {
            let closure = |value: i32| value + 1;
            let _ = closure(41);
        }

        struct Reader;

        impl Reader {
            fn format(&self) -> String {
                format!("{}", 42)
            }
        }
        """

    let parser = try #require(makeRustParser())
    let tree = try #require(parser.parse(Array(source.utf8)))

    #expect(tree.rootNode.kind == "source_file")
    #expect(tree.rootNode.hasError == false)
    #expect(tree.rootNode.namedChildren.map(\.kind) == [
        "use_declaration",
        "function_item",
        "struct_item",
        "impl_item",
    ])
}

@Test
func returnsTreeForInvalidRustSource() throws {
    let parser = try #require(makeRustParser())
    let tree = try #require(parser.parse(Array("fn broken( {".utf8)))

    #expect(tree.rootNode.hasError)
}

@Test
func findsPythonFunctionNamedFields() throws {
    let source = """
        def add(a, b):
            return a + b
        """

    let parser = try #require(makePythonParser())
    let tree = try #require(parser.parse(Array(source.utf8)))

    #expect(tree.rootNode.kind == "module")
    #expect(tree.rootNode.hasError == false)

    let definition = try #require(tree.rootNode.namedChildren.first {
        $0.kind == "function_definition"
    })
    let name = try #require(definition.child(namedField: "name"))
    let parameters = try #require(definition.child(namedField: "parameters"))
    let body = try #require(definition.child(namedField: "body"))

    #expect(name.kind == "identifier")
    #expect(text(of: name, in: source) == "add")
    #expect(parameters.kind == "parameters")
    #expect(parameters.namedChildren.count == 2)
    #expect(body.kind == "block")
    #expect(body.namedChildren.count == 1)
}

@Test
func returnsTreeForInvalidPythonSource() throws {
    let parser = try #require(makePythonParser())
    let tree = try #require(parser.parse(Array("def broken(:".utf8)))

    #expect(tree.rootNode.hasError)
}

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
func exposesFrozenTypeScriptAndTsxParsers() throws {
    let typescript = try #require(tree_sitter_typescript())
    let tsx = try #require(tree_sitter_tsx())

    let tsParser = ts_parser_new()
    let tsxParser = ts_parser_new()
    defer {
        ts_parser_delete(tsParser)
        ts_parser_delete(tsxParser)
    }
    #expect(ts_parser_set_language(tsParser, typescript))
    #expect(ts_parser_set_language(tsxParser, tsx))
    #expect([typescript, tsx].map { ts_language_version($0) } == [14, 14])
}

@Test
func findsTypeScriptFunctionNamedFields() throws {
    let source = """
        function add(a: number, b: number): number {
            return a + b
        }
        """

    let parser = try #require(makeTypeScriptParser())
    let tree = try #require(parser.parse(Array(source.utf8)))

    #expect(tree.rootNode.kind == "program")
    #expect(tree.rootNode.hasError == false)

    let declaration = try #require(tree.rootNode.namedChildren.first {
        $0.kind == "function_declaration"
    })
    let name = try #require(declaration.child(namedField: "name"))
    let body = try #require(declaration.child(namedField: "body"))

    #expect(name.kind == "identifier")
    #expect(text(of: name, in: source) == "add")
    #expect(body.kind == "statement_block")
}

@Test
func parsesTypeScriptJsxAndRejectsItWithTypeScriptGrammar() throws {
    let source = "export const view = <Component />;"

    let tsxParser = try #require(makeTsxParser())
    let tsxTree = try #require(tsxParser.parse(Array(source.utf8)))
    #expect(tsxTree.rootNode.kind == "program")
    #expect(tsxTree.rootNode.hasError == false)

    let tsParser = try #require(makeTypeScriptParser())
    let tsTree = try #require(tsParser.parse(Array(source.utf8)))
    #expect(tsTree.rootNode.hasError)
}

private func makeTypeScriptParser() -> Parser? {
    guard let language = tree_sitter_typescript() else { return nil }
    return Parser(language: language)
}

private func makeTsxParser() -> Parser? {
    guard let language = tree_sitter_tsx() else { return nil }
    return Parser(language: language)
}

private func text(of node: Node, in source: String) -> String {
    let range = node.byteRange
    return String(
        decoding: Array(source.utf8)[Int(range.lowerBound)..<Int(range.upperBound)],
        as: UTF8.self
    )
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
