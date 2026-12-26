import CTreeSitterPython
import CodeInsightPythonExtractor
import CodeInsightCore
import TreeSitterKit

private let pythonKeywords: Set<String> = [
    "and", "as", "assert", "async", "await", "break", "case", "class",
    "continue", "def", "del", "elif", "else", "except", "False", "finally",
    "for", "from", "global", "if", "import", "in", "is", "lambda", "None",
    "nonlocal", "not", "or", "pass", "raise", "return", "True", "try",
    "while", "with", "yield",
]

func pythonReaderIsKeyword(_ value: String) -> Bool {
    pythonKeywords.contains(value)
}

func pythonReaderHighlightWithFolds(bytes: [UInt8], shouldCancel: (() -> Bool)? = nil) throws -> ReaderSyntax {
    #if DEBUG
    DocumentLoader.pythonParseObserver?()
    #endif
    let tree = try readerTree(tree_sitter_python(), bytes, shouldCancel: shouldCancel)
    var walk = ReaderWalk(bytes: bytes)
    walk.visitPython(tree.rootNode, depth: 0, directClassMember: false)
    try checkReaderCancellation(shouldCancel)
    var moduleVariableNames: Set<String> = []
    walk.facets.removeAll { $0.kind == .variable && !moduleVariableNames.insert($0.name).inserted }
    return try walk.finish(pythonLocalReferences(in: tree, bytes: bytes), shouldCancel: shouldCancel)
}

private extension ReaderWalk {
    mutating func visitPython(_ node: Node, depth: Int, directClassMember: Bool, role: HighlightKind? = nil) {
        if !node.isNamed, pythonKeywords.contains(node.kind) {
            mark(node, .keyword)
            return
        }
        if let region = contentRegionKind(nodeKind: node.kind, language: .python) {
            mark(node, region == .comment ? .comment : .string)
            return
        }
        switch node.kind {
        case "identifier":
            if let role { mark(node, role) }
            return
        case "true", "false", "none":
            mark(node, .keyword)
            return
        case "integer", "float":
            mark(node, .number)
            return
        case "decorated_definition":
            for decorator in node.namedChildren where decorator.kind == "decorator" {
                visitPython(decorator, depth: depth, directClassMember: false)
            }
            if let definition = node.child(namedField: "definition"),
               definition.kind == "function_definition" || definition.kind == "class_definition"
            {
                visitPythonDefinition(definition, depth: depth, directClassMember: directClassMember, decorated: node)
            }
            return
        case "function_definition", "class_definition":
            visitPythonDefinition(node, depth: depth, directClassMember: directClassMember)
            return
        case "assignment" where directClassMember || depth == 0:
            appendPythonVariable(node, depth: depth, directClassMember: directClassMember)
        default:
            break
        }
        candidates.visitPython(node: node, foldDepth: depth)
        let childDirect = directClassMember && (node.kind == "block" || node.kind == "expression_statement")
        /// The child a field names takes `named`; the others have no role.
        func fieldRole(of child: Node, field: String, _ named: HighlightKind?) -> HighlightKind? {
            child.byteRange == node.child(namedField: field)?.byteRange ? named : nil
        }
        for index in 0..<node.childCount {
            guard let child = node.child(at: index) else { continue }
            let childRole: HighlightKind? = switch node.kind {
            case "decorator": .attribute
            case "parenthesized_expression": role
            case "call": fieldRole(of: child, field: "function", role ?? .functionCall)
            case "attribute": fieldRole(of: child, field: "attribute", role ?? .property)
            case "assignment": directClassMember ? fieldRole(of: child, field: "left", .property) : nil
            case "type", "generic_type", "member_type", "union_type": .typeName
            default: role == .typeName ? role : nil
            }
            visitPython(child, depth: depth, directClassMember: childDirect, role: childRole)
        }
    }

    mutating func appendPythonVariable(_ node: Node, depth: Int, directClassMember: Bool) {
        guard let name = node.child(namedField: "left"), name.kind == "identifier",
              let nameText = text(name, in: bytes)
        else { return }
        var range = coreRange(node)
        if !directClassMember, let right = node.child(namedField: "right"), right.kind == "assignment" {
            // Chained module targets are peers in the outline.
            range = CodeInsightCore.ByteRange(lowerBound: range.lowerBound, upperBound: right.byteRange.lowerBound)
        }
        facets.append(OutlineFacet(
            kind: directClassMember ? .field : .variable, name: nameText, range: range,
            nameRange: coreRange(name), depth: depth,
            detail: node.child(namedField: "type").map { ": " + flatText($0) } ?? ""
        ))
    }

    mutating func visitPythonDefinition(
        _ node: Node, depth: Int, directClassMember: Bool, decorated: Node? = nil
    ) {
        let isClass = node.kind == "class_definition"
        let name = node.child(namedField: "name")
        let body = node.child(namedField: "body")
        if let name {
            mark(name, isClass ? .declarationTitle : .functionName)
            if let nameText = text(name, in: bytes) {
                var detail = node.child(namedField: "parameters").map(flatText) ?? ""
                if !detail.isEmpty, let type = node.child(namedField: "return_type") {
                    detail += " -> " + flatText(type)
                }
                facets.append(OutlineFacet(
                    kind: isClass ? .class : (directClassMember ? .method : .fn), name: nameText,
                    range: coreRange(decorated ?? node), nameRange: coreRange(name), depth: depth, detail: detail
                ))
            }
        }
        candidates.visitPython(node: node, foldDepth: depth, headerOwner: decorated)
        for index in 0..<node.childCount {
            guard let child = node.child(at: index),
                  child.byteRange != name?.byteRange, child.byteRange != body?.byteRange
            else { continue }
            visitPython(child, depth: depth, directClassMember: false)
        }
        if let body {
            candidates.visitPython(node: body, foldDepth: depth)
            for child in body.namedChildren {
                visitPython(child, depth: depth + 1, directClassMember: isClass)
            }
        }
    }
}
