import CTreeSitterTypeScript
import CodeInsightCore
import Foundation
import TreeSitterKit

public struct TypeScriptExtractor: LanguageExtractor, Sendable {
    public static let grammarVersion: UInt32 = 1
    public static let extractorVersion: UInt32 = 7

    #if DEBUG
    @TaskLocal
    package static var parseObserver: (@Sendable () -> Void)?
    #endif

    public init() {}

    public var language: LanguageID { .typescript }
    public var grammarVersion: UInt32 { Self.grammarVersion }
    public var extractorVersion: UInt32 { Self.extractorVersion }

    public func extractWithDiagnostics(
        bytes: [UInt8],
        key: ContentIndexKey,
        interner: ExtractionInterners
    ) throws -> (index: ContentIndex, containsErrorNodes: Bool) {
        try requireSupported(key.languageMode)
        try requireSupportedBytes(bytes)
        #if DEBUG
        Self.parseObserver?()
        #endif
        guard let tree = parse(bytes, mode: key.languageMode) else {
            throw extractionError("TypeScript parser unavailable or parse failed")
        }
        let index = TypeScriptIndexBuilder(bytes: bytes, interner: interner).build(key: key, root: tree.rootNode)
        return (index, tree.rootNode.hasError)
    }

    public func identifierRanges(
        named name: String,
        in bytes: [UInt8],
        mode: LanguageMode
    ) throws -> [CodeInsightCore.ByteRange] {
        try requireSupported(mode)
        try requireSupportedBytes(bytes)
        guard let tree = parse(bytes, mode: mode) else { return [] }
        let name = Array(name.utf8)
        var hits: [CodeInsightCore.ByteRange] = []
        // Explicit stack, not recursion: project search runs this on a
        // cooperative thread, and a long `+` chain nests thousands deep.
        // A `property_identifier` counts only as a member access property
        // (`obj.foo`) or an enum member name, never as an object key or
        // property/field declaration. Shorthand `{ foo }` in a literal or a
        // destructuring pattern names the binding itself.
        var pending = [(node: tree.rootNode, isMemberProperty: false)]
        while let (node, isMemberProperty) = pending.popLast() {
            if node.kind == "identifier" || node.kind == "type_identifier"
                || node.kind == "shorthand_property_identifier"
                || node.kind == "shorthand_property_identifier_pattern"
                || (isMemberProperty && node.kind == "property_identifier"),
               spells(node, name, in: bytes)
            {
                hits.append(coreRange(node))
            }
            let skippedTagName = ["jsx_opening_element", "jsx_self_closing_element", "jsx_closing_element"]
                .contains(node.kind) ? node.child(namedField: "name")?.byteRange : nil
            let memberField = switch node.kind {
            case "member_expression": "property"
            case "enum_assignment": "name"
            default: ""
            }
            let memberProperty = memberField.isEmpty ? nil : node.child(namedField: memberField)?.byteRange
            let enumBody = node.kind == "enum_body"
            for child in node.namedChildren.reversed()
                where child.byteRange != skippedTagName
            {
                pending.append((child, enumBody || child.byteRange == memberProperty))
            }
        }
        return hits
    }

    private func parse(_ bytes: [UInt8], mode: LanguageMode) -> Tree? {
        guard let grammar = typeScriptGrammar(for: mode), let parser = Parser(language: grammar) else { return nil }
        return parser.parse(bytes)
    }
}

package func typeScriptGrammar(for mode: LanguageMode) -> OpaquePointer? {
    mode.variant == "tsx" ? tree_sitter_tsx() : tree_sitter_typescript()
}

private func requireSupported(_ mode: LanguageMode) throws {
    guard mode.language == .typescript else {
        throw extractionError("TypeScriptExtractor only supports TypeScript; got \(mode.language)")
    }
    guard mode.variant == nil || mode.variant == "tsx" else {
        throw extractionError("TypeScriptExtractor does not support variant '\(mode.variant ?? "")'")
    }
}

/// A UTF-8 BOM is fine: the grammar skips U+FEFF, ranges stay in file bytes.
private func requireSupportedBytes(_ bytes: [UInt8]) throws {
    guard String(bytes: bytes, encoding: .utf8) != nil else {
        throw extractionError(
            "TypeScriptExtractor rejected invalid UTF-8 before parsing", code: .fileReadCorruptFile
        )
    }
}

private let tsPrimitiveNames: Set<String> = [
    "string", "number", "boolean", "any", "unknown", "void", "never",
    "object", "bigint", "symbol", "undefined", "null",
]

private final class TypeScriptIndexBuilder: ContentIndexBuilder {
    /// Module-level names an `export` makes public, by their local name
    /// (`export { a as b }` exports the local `a`). Read after the walk,
    /// since a trailing `export { x }` follows its declaration.
    private var exportedLocalNames: Set<String> = []

    func build(key: ContentIndexKey, root: Node) -> ContentIndex {
        build(key: key, root: root) {
            walk(root)
            // Module-level declarations are public when exported; members already
            // carry their own modifier.
            for (offset, facet) in symbols.enumerated() where facet.parentFacetIndex == nil {
                let exported = exportedLocalNames.contains(names.resolve(facet.nameID))
                symbols[offset] = facet.with(visibility: exported ? .public : .private)
            }
        }
    }

    // MARK: Types

    /// R1.2/R1.4 (P4): the head TypeRef of a node's `: type` annotation; a
    /// union with two or more named members keeps each member's head.
    func annotatedTypeRef(_ node: Node) -> TypeRef? {
        guard let annotation = node.child(namedField: "type") ?? node.child(namedField: "annotation")
        else { return nil }
        func isPrimitive(_ head: Node) -> Bool { tsPrimitiveNames.contains(text(head) ?? "") }
        let named = unionMembers(annotation).compactMap(tsTypeHead).filter { !isPrimitive($0) }
        if named.count > 1 { return .union(named.map(coreRange)) }
        return tsTypeHead(annotation).map { isPrimitive($0) ? .primitive(coreRange($0)) : .named(coreRange($0)) }
    }

    /// The non-null members of the union an annotation spells, flattening
    /// `A | B | C`; empty when it is not a union.
    func unionMembers(_ node: Node) -> [Node] {
        switch node.kind {
        case "union_type":
            return node.namedChildren.flatMap { member in
                member.kind == "union_type" ? unionMembers(member)
                    : ["undefined", "null"].contains(text(member) ?? "") ? [] : [member]
            }
        case "type_annotation", "parenthesized_type":
            return node.namedChildren.count == 1 ? unionMembers(node.namedChildren[0]) : []
        default:
            return []
        }
    }

    func tsTypeHead(_ node: Node) -> Node? {
        switch node.kind {
        case "type_identifier", "identifier", "generic_type", "predefined_type":
            if node.kind == "generic_type" {
                // Array<T> / Promise<T> / Readonly<T> peel to the element;
                // user generics (HashMap<K, V>) keep their own head.
                if let name = node.child(namedField: "name").flatMap(text),
                   ["Array", "Readonly", "Promise", "Set"].contains(name),
                   let arguments = node.child(namedField: "type_arguments")
                {
                    return arguments.namedChildren.first.flatMap(tsTypeHead)
                }
                return node.child(namedField: "name")
            }
            return node
        case "union_type":
            // `T | undefined | null` — the informative member.
            let members = node.namedChildren.filter { member in
                !["undefined", "null"].contains(text(member) ?? "")
            }
            return members.first.flatMap(tsTypeHead)
        case "array_type":
            // `T[]` → T.
            return node.namedChildren.first.flatMap(tsTypeHead)
        case "nested_type_identifier":
            return node.child(namedField: "identifier") ?? node.namedChildren.last.flatMap(tsTypeHead)
        default:
            return node.namedChildren.count == 1
                ? node.namedChildren.first.flatMap(tsTypeHead)
                : nil
        }
    }

    // MARK: Declarations

    func bindParameters(of node: Node, scope: ScopeID) {
        guard let parameters = node.child(namedField: "parameters") ?? node.child(namedField: "parameter")
        else { return }
        if parameters.kind == "identifier" {
            appendBinding(parameters, scope: scope, kind: .param)
            return
        }
        for child in parameters.namedChildren {
            let pattern = child.child(namedField: "pattern")
            // `this` maps to the enclosing class (Q6); annotated parameters
            // carry their TypeRef (P4).
            let isThis = text(child) == "this" || pattern.flatMap(text) == "this"
            let bound = [child.child(namedField: "name"), pattern].compactMap { $0 }.first { $0.kind == "identifier" }
            guard let bound else { continue }
            appendBinding(
                bound, scope: scope, kind: .param,
                typeRef: isThis ? selfType(.typescriptClass) : annotatedTypeRef(child)
            )
        }
    }

    func enterClosure(_ node: Node) -> Bool {
        guard let body = node.child(namedField: "body") else { return false }
        let closure = pushScope(node, kind: .closure, parent: scope)
        pushRegion(node, kind: .closure, scope: closure, facet: facetStack.last)
        bindParameters(of: node, scope: closure)
        walkDirectBody(body)
        popRegion()
        popScope()
        return true
    }

    func walkDirectBody(_ body: Node) {
        if body.kind == "statement_block" {
            body.namedChildren.forEach(walk)
        } else {
            walk(body)
        }
    }

    /// A function, method or class with a body. Only module-level ones and
    /// the methods of a recorded class get a facet.
    func walkDeclaration(_ node: Node, kind: ScopeKind, isMethod: Bool = false) {
        guard let body = node.child(namedField: "body") else { return }
        guard let name = node.child(namedField: "name"), text(name) != nil else {
            walk(body)
            return
        }
        let isClass = kind == .class
        let facet = (isMethod ? isInRecordedClass : isAtModuleLevel)
            ? appendFacet(
                isClass ? .typescriptClass : .typescriptFunction, name: name, range: node, body: body,
                parent: facetStack.last, visibility: isMethod ? memberVisibility(node, name: name) : nil
            ) : nil
        if let facet {
            if isClass { recordSupertypes(of: node, facetIndex: facet) }
            facetStack.append(facet)
        }
        let bodyScope = pushScope(body, kind: kind, parent: scope)
        pushRegion(
            // Nested functions deliberately have no facet. Retain their header
            // here for same:fn queries without widening the lexical body scope.
            isClass || facet != nil ? body : node,
            kind: isClass ? .classBody : isMethod ? .method : .function, scope: bodyScope, facet: facet
        )
        if !isClass { bindParameters(of: node, scope: bodyScope) }
        walkDirectBody(body)
        for child in node.namedChildren where child.byteRange != body.byteRange { walk(child) }
        if facet != nil { facetStack.removeLast() }
        popRegion()
        popScope()
    }

    var isInRecordedClass: Bool {
        guard let id = regionStack.last else { return false }
        let region = regions[Int(id.rawValue)]
        return region.kind == .classBody && region.associatedFacetIndex != nil
    }

    /// A class member's `public`/`protected`/`private` or `#name`; no
    /// modifier is public.
    func memberVisibility(_ node: Node, name: Node) -> DeclarationVisibility {
        if name.kind == "private_property_identifier" { return .private }
        let modifier = node.namedChildren
            .first { $0.kind == "accessibility_modifier" }
            .flatMap(text)
        switch modifier {
        case "private": return .private
        case "protected": return .restricted
        default: return .public
        }
    }

    /// `interface`, `type` and `enum` at module level: a facet without a
    /// scope or region of its own; the walk continues into the body. Enum
    /// members and interface method signatures become its child facets.
    func emitTypeDeclaration(_ node: Node, kind: DeclarationKind) {
        let body = node.child(namedField: "body")
        guard isAtModuleLevel,
              let name = node.child(namedField: "name"),
              let index = appendFacet(
                  kind, space: kind == .typescriptEnum ? .value : .type, name: name, range: node, body: body,
                  parent: facetStack.last
              )
        else { return }
        if kind == .typescriptInterface { recordSupertypes(of: node, facetIndex: index) }
        for member in body?.namedChildren ?? [] {
            let memberKind: DeclarationKind
            let memberName: Node?
            switch member.kind {
            case "property_identifier" where kind == .typescriptEnum:
                (memberKind, memberName) = (.typescriptEnumMember, member)
            case "enum_assignment" where kind == .typescriptEnum:
                (memberKind, memberName) = (.typescriptEnumMember, member.child(namedField: "name"))
            case "method_signature" where kind == .typescriptInterface:
                (memberKind, memberName) = (.typescriptFunction, member.child(namedField: "name"))
            default:
                continue
            }
            guard let memberName, memberName.kind == "property_identifier" else { continue }
            appendFacet(memberKind, name: memberName, range: member, parent: index)
        }
    }

    /// `extends`/`implements` names of a class or interface; `ns.Base<T>`
    /// records `Base`, computed bases such as `mixin(Base)` record nothing.
    func recordSupertypes(of node: Node, facetIndex: UInt32) {
        func baseName(_ node: Node) -> Node? {
            switch node.kind {
            case "identifier", "type_identifier": node
            case "member_expression": node.child(namedField: "property")
            case "nested_type_identifier", "generic_type": node.child(namedField: "name").flatMap(baseName)
            default: nil
            }
        }
        for child in node.namedChildren {
            switch child.kind {
            case "class_heritage":
                recordSupertypes(of: child, facetIndex: facetIndex)
            case "extends_clause", "implements_clause", "extends_type_clause":
                child.namedChildren.compactMap(baseName).forEach { appendSupertype($0, facet: facetIndex) }
            default:
                break
            }
        }
    }

    func walkVariables(_ node: Node) {
        for child in node.namedChildren where child.kind == "variable_declarator" {
            guard let name = child.child(namedField: "name"), name.kind == "identifier" else {
                // A destructuring pattern binds nothing here, but its
                // defaults and initialiser still run.
                walk(child)
                continue
            }
            // `const s: Snapshot[] | undefined = …` — the declarator's
            // annotation rides its type field (P4).
            appendBinding(name, scope: scope, kind: .letBinding, typeRef: annotatedTypeRef(child))
            guard let value = child.child(namedField: "value") else { continue }
            let facet = isAtModuleLevel && ["arrow_function", "function_expression"].contains(value.kind)
                ? appendFacet(
                    .typescriptFunction, name: name, range: value, body: value.child(namedField: "body"),
                    parent: facetStack.last
                ) : nil
            if let facet { facetStack.append(facet) }
            walk(value)
            if facet != nil { facetStack.removeLast() }
        }
    }

    // MARK: Calls

    func recordCall(_ node: Node) {
        guard let function = node.child(namedField: "function") else { return }
        if function.kind == "identifier" {
            appendCall(node, name: function, kind: .directCall)
        } else if function.kind == "member_expression",
                  let property = function.child(namedField: "property"), property.kind != "computed_property_name"
        {
            let object = function.child(namedField: "object")
            appendCall(node, name: property, kind: .methodCall, qualifier: object, receiver: object)
        }
    }

    // MARK: Imports and exports

    func child(of node: Node, kind: String) -> Node? {
        node.namedChildren.first { $0.kind == kind }
    }

    /// `import type`, `export type` and `{ type T }`.
    func typeOnly(_ node: Node) -> ImportFlags {
        (0..<node.childCount).contains { node.child(at: $0).flatMap(text) == "type" } ? [.typeOnly] : []
    }

    /// The module a `from` clause names, without its quotes.
    func source(of node: Node) -> String? {
        guard let raw = node.child(namedField: "source").flatMap(text) else { return nil }
        let isQuoted = raw.count >= 2 && ["\"", "'"].contains { raw.hasPrefix($0) && raw.hasSuffix($0) }
        return isQuoted ? String(raw.dropFirst().dropLast()) : raw
    }

    func recordImport(_ node: Node) {
        guard let specifier = source(of: node) else { return }
        let flags = typeOnly(node)
        guard let clause = child(of: node, kind: "import_clause") else {
            appendImport(node, from: specifier, kind: .sideEffect, flags: flags)
            return
        }
        for child in clause.namedChildren {
            switch child.kind {
            case "namespace_import":
                guard let alias = child.namedChildren.first, let local = text(alias) else { continue }
                appendImport(
                    child, from: specifier, local: local, kind: .namespace, flags: flags.union(.wildcard)
                )
                appendBinding(alias, scope: scope, kind: .importBinding)
            case "named_imports":
                for item in child.namedChildren where item.kind == "import_specifier" {
                    guard let name = item.child(namedField: "name"), let imported = text(name) else { continue }
                    let localNode = item.child(namedField: "alias") ?? name
                    guard let local = text(localNode) else { continue }
                    appendImport(
                        item, from: specifier, imported: imported, local: local, kind: .named,
                        flags: flags.union(typeOnly(item))
                    )
                    appendBinding(localNode, scope: scope, kind: .importBinding)
                }
            case "identifier":
                guard let local = text(child) else { continue }
                appendImport(child, from: specifier, local: local, kind: .default, flags: flags)
                appendBinding(child, scope: scope, kind: .importBinding)
            default:
                continue
            }
        }
    }

    func walkExport(_ node: Node) {
        for child in node.namedChildren where child.kind == "decorator" { walk(child) }
        if let declaration = node.child(namedField: "declaration") {
            walk(declaration)
            let isVariable = ["lexical_declaration", "variable_declaration"].contains(declaration.kind)
            let exported = isVariable
                ? declaration.namedChildren.filter { $0.kind == "variable_declarator" } : [declaration]
            for item in exported {
                guard let name = item.child(namedField: "name").flatMap(text) else { continue }
                appendExport(name, at: item)
                exportedLocalNames.insert(name)
            }
            return
        }
        if let value = node.child(namedField: "value") {
            // `export default name;` makes the local declaration public.
            if value.kind == "identifier", let name = text(value) { exportedLocalNames.insert(name) }
            walk(value)
        }
        let specifier = source(of: node)
        guard let clause = child(of: node, kind: "export_clause") else {
            if let specifier {
                appendImport(node, from: specifier, kind: .namespace, flags: [.reexport, .wildcard])
            }
            return
        }
        for child in clause.namedChildren where child.kind == "export_specifier" {
            guard let name = child.child(namedField: "name").flatMap(text) else { continue }
            let exported = child.child(namedField: "alias").flatMap(text) ?? name
            if let specifier {
                appendImport(
                    child, from: specifier, imported: name, local: exported, kind: .named,
                    flags: typeOnly(node).union(typeOnly(child)).union(.reexport)
                )
            } else {
                exportedLocalNames.insert(name)
            }
            appendExport(exported, at: child, reexportsLast: specifier != nil)
        }
    }

    // MARK: Walk

    func walk(_ node: Node) {
        if node.byteRange.upperBound == node.byteRange.lowerBound { return }
        switch node.kind {
        case "function_declaration", "generator_function_declaration":
            walkDeclaration(node, kind: .function)
            return
        case "class_declaration", "abstract_class_declaration":
            walkDeclaration(node, kind: .class)
            return
        case "method_definition":
            walkDeclaration(node, kind: .function, isMethod: true)
            return
        case "abstract_method_signature":
            // A bodyless class member (`abstract area(): number;`): a facet, no scope.
            if isInRecordedClass, let name = node.child(namedField: "name") {
                appendFacet(
                    .typescriptFunction, name: name, range: node, parent: facetStack.last,
                    visibility: memberVisibility(node, name: name)
                )
            }
            return
        case "interface_declaration":
            emitTypeDeclaration(node, kind: .typescriptInterface)
        case "type_alias_declaration":
            emitTypeDeclaration(node, kind: .typescriptTypeAlias)
        case "enum_declaration":
            emitTypeDeclaration(node, kind: .typescriptEnum)
        case "lexical_declaration", "variable_declaration":
            walkVariables(node)
            return
        case "call_expression":
            recordCall(node)
        case "new_expression":
            if let constructor = node.child(namedField: "constructor"), constructor.kind == "identifier" {
                appendCall(node, name: constructor, kind: .directCall)
            }
        case "import_statement":
            recordImport(node)
            return
        case "export_statement":
            walkExport(node)
            return
        case "arrow_function", "function_expression":
            if enterClosure(node) { return }
        case "statement_block", "internal_module", "module":
            pushScope(node, kind: node.kind == "statement_block" ? .block : .module, parent: scope)
            node.namedChildren.forEach(walk)
            popScope()
            return
        default:
            break
        }
        node.namedChildren.forEach(walk)
    }
}
