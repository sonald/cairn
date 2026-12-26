import CTreeSitterTypeScript
import CodeInsightCore
import CodeInsightTypeScriptExtractor
import Foundation
import TreeSitterKit

private let typeScriptKeywords: Set<String> = [
    "abstract", "as", "async", "await", "break", "case", "catch", "class",
    "const", "continue", "debugger", "default", "delete", "do", "else", "enum",
    "export", "extends", "finally", "for", "from", "function", "get", "if",
    "implements", "import", "in", "instanceof", "interface", "keyof", "let",
    "module", "namespace", "new", "of", "private", "protected", "public",
    "readonly", "return", "satisfies", "set", "static", "super", "switch",
    "throw", "type", "typeof", "var", "void", "while", "with", "yield",
]

func typeScriptReaderIsKeyword(_ value: String) -> Bool {
    typeScriptKeywords.contains(value)
}

func typeScriptReaderHighlightWithFolds(
    bytes: [UInt8],
    mode: LanguageMode,
    shouldCancel: (() -> Bool)? = nil
) throws -> ReaderSyntax {
    try requireSupportedTypeScriptReaderMode(mode)
    // A UTF-8 BOM is fine: the grammar skips U+FEFF, ranges stay in file bytes.
    guard String(bytes: bytes, encoding: .utf8) != nil else { throw CocoaError(.fileReadCorruptFile) }
    #if DEBUG
    TypeScriptExtractor.parseObserver?()
    #endif
    let tree = try readerTree(typeScriptGrammar(for: mode), bytes, shouldCancel: shouldCancel)
    var walk = ReaderWalk(bytes: bytes)
    walk.visitTypeScript(tree.rootNode, depth: 0)
    try checkReaderCancellation(shouldCancel)
    return try walk.finish(typeScriptLocalReferences(in: tree, bytes: bytes), shouldCancel: shouldCancel)
}

func requireSupportedTypeScriptReaderMode(_ mode: LanguageMode) throws {
    guard mode.language == .typescript,
          mode.variant == nil || mode.variant == "tsx"
    else {
        throw ReaderSyntaxError.unsupportedLanguage(mode.language)
    }
}

private func typeScriptTokenKind(_ node: Node) -> HighlightKind? {
    if let kind = contentRegionKind(nodeKind: node.kind, language: .typescript) {
        return kind == .comment ? .comment : .string
    }
    switch node.kind {
    case "number": return .number
    case "true", "false", "null", "undefined": return .keyword
    case "type_identifier", "predefined_type": return .typeName
    case "property_identifier", "private_property_identifier": return .property
    default:
        return !node.isNamed && typeScriptKeywords.contains(node.kind) ? .keyword : nil
    }
}

private let typeScriptClasses: Set<String> = ["class_declaration", "abstract_class_declaration"]
private let typeScriptFunctions: Set<String> = [
    "function_declaration", "generator_function_declaration", "method_definition",
]

private extension ReaderWalk {
    mutating func visitTypeScript(_ node: Node, depth: Int, role: HighlightKind? = nil) {
        let kind = node.kind
        if let role, ["identifier", "property_identifier", "private_property_identifier"].contains(kind) {
            mark(node, role)
            return
        }
        if let token = typeScriptTokenKind(node) {
            mark(node, token)
            return
        }
        visitTypeScriptFold(node, foldDepth: depth)
        // Same kinds the index assigns (`OutlineKind.init(_:isMethod:)`).
        let declared: OutlineKind? = switch kind {
        case "function_declaration", "generator_function_declaration": .fn
        case "class_declaration", "abstract_class_declaration": .class
        case "method_definition", "abstract_method_signature": .method
        case "public_field_definition": .field
        case "enum_declaration": .enum
        case "interface_declaration": .trait
        case "type_alias_declaration": .typeAlias
        default: nil
        }
        /// A name the declaration already marked.
        var markedName: TreeSitterKit.ByteRange?
        if let declared, let name = node.child(namedField: "name") {
            if name.kind != "computed_property_name",
               contentRegionKind(nodeKind: name.kind, language: .typescript) == nil
            {
                markedName = name.byteRange
                mark(name, declared == .field ? .property
                    : [.class, .enum, .trait, .typeAlias].contains(declared) ? .declarationTitle : .functionName)
            }
            appendTypeScriptFacet(declared, name: name, node: node, depth: depth, detail: typeScriptDetail(node))
        } else if kind == "enum_body" {
            for member in node.namedChildren where member.kind != "comment" {
                let name = member.kind == "enum_assignment" ? member.child(namedField: "name") : member
                if let name { appendTypeScriptFacet(.enumMember, name: name, node: member, depth: depth) }
            }
        } else if kind == "lexical_declaration" || kind == "variable_declaration" {
            for declarator in node.namedChildren where declarator.kind == "variable_declarator" {
                guard let name = declarator.child(namedField: "name"),
                      let value = declarator.child(namedField: "value"),
                      value.kind == "arrow_function" || value.kind == "function_expression"
                else { continue }
                mark(name, .functionName)
                appendTypeScriptFacet(.fn, name: name, node: value, depth: depth, detail: typeScriptDetail(value))
            }
        }

        let bodyRange = typeScriptFunctions.contains(kind) ? node.child(namedField: "body")?.byteRange : nil
        let childDepth = depth + (typeScriptClasses.contains(kind) || kind == "enum_declaration" ? 1 : 0)
        /// The child a field names takes `named`; the others have no role.
        func fieldRole(of child: Node, field: String, _ named: HighlightKind) -> HighlightKind? {
            child.byteRange == node.child(namedField: field)?.byteRange ? named : nil
        }
        for index in 0..<node.childCount {
            guard let child = node.child(at: index), child.byteRange != markedName else { continue }
            let childRole: HighlightKind? = switch kind {
            case "decorator": .attribute
            case "parenthesized_expression": role
            case "call_expression": fieldRole(of: child, field: "function", role ?? .functionCall)
            case "member_expression": fieldRole(of: child, field: "property", role ?? .property)
            case "enum_body": .enumMember
            case "enum_assignment": fieldRole(of: child, field: "name", .enumMember)
            default: nil
            }
            visitTypeScript(child, depth: child.byteRange == bodyRange ? depth + 1 : childDepth, role: childRole)
        }
    }

    mutating func appendTypeScriptFacet(
        _ kind: OutlineKind, name: Node, node: Node, depth: Int, detail: String = ""
    ) {
        guard let nameText = text(name, in: bytes) else { return }
        facets.append(OutlineFacet(
            kind: kind, name: nameText, range: coreRange(node), nameRange: coreRange(name), depth: depth, detail: detail
        ))
    }

    func typeScriptDetail(_ node: Node) -> String {
        ["type_parameters", "parameters", "parameter", "return_type", "type"]
            .compactMap { node.child(namedField: $0).map(flatText) }.joined()
    }

    mutating func visitTypeScriptFold(_ node: Node, foldDepth: Int) {
        var body: Node?
        var kind = FoldKind.block
        switch node.kind {
        case "function_declaration", "generator_function_declaration",
             "method_definition", "class_declaration", "abstract_class_declaration",
             "arrow_function", "function_expression", "class":
            body = node.child(namedField: "body")
            kind = node.kind.contains("class") ? .container : .declaration
        case "statement_block", "class_body", "switch_body":
            body = node
            kind = node.kind == "class_body" ? .container : .block
        case "if_statement", "for_statement", "for_in_statement",
             "while_statement", "switch_statement", "try_statement",
             "catch_clause", "finally_clause", "else_clause":
            body = node.child(namedField: "consequence")
                ?? node.child(namedField: "body")
                ?? node.namedChildren.first { $0.kind == "statement_block" || $0.kind == "switch_body" }
        case "program", "source_file":
            let children = node.namedChildren
            candidates.appendRuns(in: children, of: ["import_statement"], kind: .imports, foldDepth: foldDepth)
            candidates.appendRuns(
                in: children, of: ["comment"], kind: .comment, foldDepth: foldDepth, trimming: false
            )
        default:
            break
        }
        if let body {
            candidates.appendBraced(kind, from: node.byteRange.lowerBound, body: body.byteRange, foldDepth: foldDepth)
        }
    }
}

private func typeScriptLocalReferences(
    in tree: Tree,
    bytes: [UInt8]
) -> (bindings: [BindingRecord], referencesByBinding: [[CodeInsightCore.ByteRange]]) {
    var locals = LocalScopes(bytes: bytes)

    func visitScope(_ body: Node) {
        locals.enter()
        body.namedChildren.forEach(visit)
        locals.leave()
    }

    func visit(_ node: Node) {
        switch node.kind {
        case "function_declaration", "generator_function_declaration",
             "method_definition", "arrow_function", "function_expression":
            guard let body = node.child(namedField: "body") else { return }
            locals.enter()
            typeScriptParameterNames(of: node).forEach { locals.declare($0, kind: .param) }
            if body.kind == "statement_block" {
                body.namedChildren.forEach(visit)
            } else {
                visit(body) // expression body: `x => x`, `a => b => a + b`
            }
            locals.leave()
        case "class_declaration", "abstract_class_declaration", "class":
            guard let body = node.child(namedField: "body") else { return }
            if let name = node.child(namedField: "name") { locals.declare(name, kind: .letBinding) }
            visitScope(body)
        case "statement_block":
            visitScope(node)
        case "lexical_declaration", "variable_declaration":
            for declarator in node.namedChildren where declarator.kind == "variable_declarator" {
                if let value = declarator.child(namedField: "value") { visit(value) }
                if let name = declarator.child(namedField: "name"), name.kind == "identifier" {
                    locals.declare(name, kind: .letBinding)
                }
            }
        case "identifier":
            locals.reference(node)
        default:
            node.namedChildren.forEach(visit)
        }
    }

    visit(tree.rootNode)
    return (locals.bindings, locals.referencesByBinding)
}

private func typeScriptParameterNames(of node: Node) -> [Node] {
    guard let formal = node.child(namedField: "parameters") ?? node.child(namedField: "parameter") else { return [] }
    if formal.kind == "identifier" { return [formal] }
    return formal.namedChildren.compactMap { parameter in
        let name = parameter.child(namedField: "name")
            ?? (parameter.kind == "identifier" ? parameter : parameter.child(namedField: "pattern"))
        return name?.kind == "identifier" ? name : nil
    }
}
