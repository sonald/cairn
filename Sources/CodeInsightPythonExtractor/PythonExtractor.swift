import CTreeSitterPython
import CodeInsightCore
import Foundation
import TreeSitterKit

public struct PythonExtractor: LanguageExtractor, Sendable {
    public static let grammarVersion: UInt32 = 1
    public static let extractorVersion: UInt32 = 8

    public init() {}

    public var language: LanguageID { .python }
    public var grammarVersion: UInt32 { Self.grammarVersion }
    public var extractorVersion: UInt32 { Self.extractorVersion }

    public func extractWithDiagnostics(
        bytes: [UInt8],
        key: ContentIndexKey,
        interner: ExtractionInterners
    ) throws -> (index: ContentIndex, containsErrorNodes: Bool) {
        try requireSupported(key.languageMode)
        guard let tree = parse(bytes) else {
            throw extractionError("Python parser unavailable or parse failed")
        }
        let index = PythonIndexBuilder(bytes: bytes, interner: interner).build(key: key, root: tree.rootNode)
        return (index, tree.rootNode.hasError)
    }

    public func identifierRanges(
        named name: String,
        in bytes: [UInt8],
        mode: LanguageMode
    ) throws -> [CodeInsightCore.ByteRange] {
        try requireSupported(mode)
        guard let tree = parse(bytes) else { return [] }
        return TreeSitterKit.identifierRanges(named: name, under: tree.rootNode, in: bytes) {
            $0.contains("identifier")
        }
    }

    public func identifierRanges(
        named name: String,
        in bytes: [UInt8]
    ) throws -> [CodeInsightCore.ByteRange] {
        try identifierRanges(
            named: name,
            in: bytes,
            mode: LanguageMode(language: .python)
        )
    }

    private func parse(_ bytes: [UInt8]) -> Tree? {
        guard let grammar = tree_sitter_python(), let parser = Parser(language: grammar) else { return nil }
        return parser.parse(bytes)
    }

    private func requireSupported(_ mode: LanguageMode) throws {
        guard mode.language == .python, mode.variant == nil else {
            throw extractionError("PythonExtractor only supports Python; got \(mode.language) \(mode.variant ?? "")")
        }
    }
}

/// R1.4 (P4) Python head-type stripping: Optional[T], T | None, and the
/// builtin containers peel to their element; string annotations unwrap their
/// quotes (the range points inside the quotes); paths peel to the last
/// segment; everything else (user generics like dict[K, V]) is its own head.
func pythonTypeHead(_ node: Node, bytes: [UInt8]) -> Node? {
    switch node.kind {
    case "identifier", "type_identifier":
        return node
    case "type", "type_parameter":
        // Annotation wrappers; the expression is inside.
        return node.namedChildren.first.flatMap { pythonTypeHead($0, bytes: bytes) }
    case "string":
        // `Optional["Repository"]` — the annotation inside the quotes. The
        // range must point inside the quote characters (R1.4).
        return node
    case "subscript", "generic_type":
        // tree-sitter-python spells `Optional[T]` / `list[T]` as
        // generic_type with the head name first and the argument last.
        let headName = node.namedChildren.first.flatMap { text($0, in: bytes) }
        if let headName,
           ["Optional", "List", "list", "Sequence", "sequence", "Iterable",
            "Iterable", "Set", "set", "FrozenSet"].contains(headName),
           node.namedChildren.count > 1
        {
            return node.namedChildren.last.flatMap { pythonTypeHead($0, bytes: bytes) }
        }
        return node.namedChildren.first.flatMap { pythonTypeHead($0, bytes: bytes) }
    case "union_type", "binary_operator":
        // `T | None` — the non-None member.
        let members = node.namedChildren.filter { member in
            text(member, in: bytes) != "None"
        }
        return members.first.flatMap { pythonTypeHead($0, bytes: bytes) }
    case "attribute":
        // `module.Type` — the last segment.
        return node.child(namedField: "attribute").flatMap { pythonTypeHead($0, bytes: bytes) }
    default:
        return nil
    }
}

/// Python primitive types never hop (R1.5).
let pythonPrimitiveNames: Set<String> = [
    "int", "str", "float", "bool", "bytes", "None", "object",
]

private final class PythonIndexBuilder: ContentIndexBuilder {
    private var moduleVariableNames: Set<String> = []

    func build(key: ContentIndexKey, root: Node) -> ContentIndex {
        build(key: key, root: root) {
            walk(root, directClassMember: false)
            // A literal `__all__` decides which module-level names are public;
            // dunders stay public.
            guard let exported = literalDunderAll(root, bytes: bytes) else { return }
            for (offset, facet) in symbols.enumerated() where facet.parentFacetIndex == nil {
                let name = names.resolve(facet.nameID)
                guard !isDunder(name) else { continue }
                symbols[offset] = facet.with(visibility: exported.contains(name) ? .public : .private)
            }
        }
    }

    /// The innermost function or lambda scope.
    private var functionScope: ScopeID? {
        scopeStack.last { [.function, .closure].contains(kind(of: $0)) }
    }

    /// R1.2 (P4): a parameter's TypeRef. `self`, `cls` and `Self` mean the
    /// enclosing class (Q6/Q11).
    private func parameterTypeRef(_ parameter: Node, name: Node) -> TypeRef? {
        if isSelf(name, bytes: bytes) { return selfType(.pythonClass) }
        guard let annotation = pythonAnnotation(of: parameter) else { return nil }
        if text(annotation) == "Self" || pythonTypeHead(annotation, bytes: bytes).flatMap(text) == "Self" {
            return selfType(.pythonClass)
        }
        return pythonAnnotationTypeRef(annotation, bytes: bytes)
    }

    /// `_name` is private by convention, `__name__` is not; anything
    /// declared inside a function is private to it.
    private func visibility(of name: String, parent: UInt32?) -> DeclarationVisibility {
        if let parent, symbols[Int(parent)].kind == .pythonFunction { return .private }
        return name.hasPrefix("_") && !isDunder(name) ? .private : .public
    }

    private func isDunder(_ name: String) -> Bool {
        name.hasPrefix("__") && name.hasSuffix("__") && name.count > 4
    }

    /// `wrapper` is the declaration with its decorators.
    private func walkDefinition(_ node: Node, wrapper: Node, directClassMember: Bool) {
        let isClass = node.kind == "class_definition"
        guard let name = node.child(namedField: "name"),
              let nameString = text(name),
              let body = node.child(namedField: "body")
        else { return }
        let parent = isClass || directClassMember || functionScope != nil ? facetStack.last : nil
        guard let facet = appendFacet(
            isClass ? .pythonClass : .pythonFunction, name: name, range: wrapper, body: body, parent: parent,
            visibility: visibility(of: nameString, parent: parent)
        ) else { return }
        if isClass {
            // `class A(Base, mod.Mixin, Generic[T], metaclass=M)`: keyword
            // arguments, splats and calls name no base.
            for var base in node.child(namedField: "superclasses")?.namedChildren ?? [] {
                if base.kind == "subscript", let value = base.child(namedField: "value") { base = value }
                if base.kind == "attribute", let attribute = base.child(namedField: "attribute") { base = attribute }
                if base.kind == "identifier" { appendSupertype(base, facet: facet) }
            }
        }
        facetStack.append(facet)
        let bodyScope = pushScope(
            body, kind: isClass ? .class : .function,
            parent: isClass ? scope : scopeStack.last { kind(of: $0) != .class }
        )
        pushRegion(
            body, kind: isClass ? .classBody : directClassMember ? .method : .function, scope: bodyScope, facet: facet
        )
        for child in node.namedChildren { walk(child, directClassMember: isClass) }
        popRegion()
        popScope()
        facetStack.removeLast()
    }

    private func walk(_ node: Node, directClassMember: Bool) {
        switch node.kind {
        case "decorated_definition":
            guard let definition = node.child(namedField: "definition") else { return }
            // Decorators run in the enclosing scope, before the definition.
            for child in node.namedChildren where child.kind == "decorator" {
                walk(child, directClassMember: false)
            }
            walkDefinition(definition, wrapper: node, directClassMember: directClassMember)
            return
        case "function_definition", "class_definition":
            walkDefinition(node, wrapper: node, directClassMember: directClassMember)
            return
        case "lambda":
            let closure = pushScope(node, kind: .closure, parent: scope)
            pushRegion(node, kind: .closure, scope: closure, facet: nil)
            if let parameters = node.child(namedField: "parameters") {
                bindParameters(parameters, scope: closure)
            }
            if let body = node.child(namedField: "body") {
                walk(body, directClassMember: false)
            }
            popRegion()
            popScope()
            return
        case "parameters", "lambda_parameters":
            bindParameters(node, scope: functionScope ?? scope)
        case "assignment":
            walkAssignment(node)
            return
        case "call":
            recordCall(node)
        case "import_statement":
            node.namedChildren.forEach(recordModuleImport)
        case "import_from_statement":
            recordFromImport(node)
        default:
            break
        }
        for child in node.namedChildren {
            walk(child, directClassMember: directClassMember && node.kind == "block")
        }
    }

    private func bindParameters(_ parameters: Node, scope: ScopeID) {
        for child in parameters.namedChildren {
            // A bare `*` or `/` separator names nothing.
            guard let name = parameterName(child) else { continue }
            appendBinding(name, scope: scope, kind: .param, typeRef: parameterTypeRef(child, name: name))
        }
    }

    private func walkAssignment(_ node: Node) {
        if let right = node.child(namedField: "right") {
            walk(right, directClassMember: false)
        }
        guard let left = node.child(namedField: "left") else { return }
        guard let name = simpleIdentifier(left) else {
            // `obj.attr[f()] = …`: a target that is not a plain name can
            // hold calls.
            walk(left, directClassMember: false)
            return
        }
        appendBinding(
            name, scope: scope, kind: .assignment, typeRef: pythonAssignmentTypeRef(node, bytes: bytes)
        )
        if isAtModuleLevel, let nameString = text(name), moduleVariableNames.insert(nameString).inserted {
            appendFacet(
                .pythonVariable, name: name, range: node, parent: nil, hasFingerprint: false,
                visibility: visibility(of: nameString, parent: nil)
            )
        }
    }

    private func recordCall(_ node: Node) {
        guard let function = node.child(namedField: "function") else { return }
        switch function.kind {
        case "identifier":
            appendCall(node, name: function, kind: .directCall)
        case "attribute":
            guard let name = function.child(namedField: "attribute") else { return }
            appendCall(node, name: name, kind: .methodCall, receiver: function.child(namedField: "object"))
        case "dotted_name":
            guard let name = function.namedChildren.last else { return }
            appendCall(node, name: name, kind: .methodCall, receiver: function.namedChildren.dropLast().last)
        default:
            break
        }
    }

    private func recordModuleImport(_ child: Node) {
        if child.kind == "dotted_name" {
            let path = text(child) ?? ""
            appendImport(child, from: path, local: path.split(separator: ".").first.map(String.init), kind: .module)
        } else if child.kind == "aliased_import",
                  let name = child.child(namedField: "name"),
                  let local = child.child(namedField: "alias").flatMap(text)
        {
            appendImport(child, from: text(name) ?? "", local: local, kind: .module)
        }
    }

    private func recordFromImport(_ node: Node) {
        guard let module = node.child(namedField: "module_name"), let specifier = text(module) else { return }
        for child in node.namedChildren where child.byteRange != module.byteRange {
            switch child.kind {
            case "wildcard_import":
                appendImport(child, from: specifier, kind: .namespace, flags: [.wildcard])
            case "aliased_import":
                guard let imported = child.child(namedField: "name").flatMap(text) else { continue }
                let alias = child.child(namedField: "alias").flatMap(text)
                appendImport(child, from: specifier, imported: imported, local: alias ?? imported, kind: .named)
            case "dotted_name":
                let imported = text(child) ?? ""
                appendImport(child, from: specifier, imported: imported, local: imported, kind: .named)
            default:
                continue
            }
        }
    }
}

private func isSelf(_ name: Node, bytes: [UInt8]) -> Bool {
    ["self", "cls"].contains(text(name, in: bytes))
}

private func pythonAnnotation(of parameter: Node) -> Node? {
    // Annotated parameters parse as `typed_parameter` (name + annotation
    // children); plain `parameter` exposes the annotation via `type`.
    if parameter.kind == "typed_parameter" {
        return parameter.namedChildren.count > 1 ? parameter.namedChildren.last : nil
    }
    return parameter.child(namedField: "type") ?? parameter.child(namedField: "annotation")
}

/// `x: S` / `x: S = …` (R1.2): tree-sitter-python keeps the annotation in
/// the assignment's own `type` field, not on its left side.
func pythonAssignmentTypeRef(_ assignment: Node, bytes: [UInt8]) -> TypeRef? {
    assignment.child(namedField: "type").flatMap {
        pythonAnnotationTypeRef($0, bytes: bytes)
    }
}

/// The head type an annotation spells: primitives stay primitive, quoted
/// annotations point inside the quotes.
func pythonAnnotationTypeRef(_ annotation: Node, bytes: [UInt8]) -> TypeRef? {
    guard let head = pythonTypeHead(annotation, bytes: bytes) else { return nil }
    if let name = text(head, in: bytes), pythonPrimitiveNames.contains(name) {
        return .primitive(coreRange(head))
    }
    if head.kind == "string" {
        let range = coreRange(head)
        guard range.upperBound - range.lowerBound > 2 else { return nil }
        return .named(CodeInsightCore.ByteRange(
            lowerBound: range.lowerBound + 1,
            upperBound: range.upperBound - 1
        ))
    }
    return .named(coreRange(head))
}

/// The names of a module-level `__all__ = [...]` (plus `+=` additions)
/// written as string literals; nil when absent or computed.
private func literalDunderAll(_ root: Node, bytes: [UInt8]) -> Set<String>? {
    var names: Set<String>?
    for statement in root.namedChildren where statement.kind == "expression_statement" {
        guard let assignment = statement.namedChildren.first,
              ["assignment", "augmented_assignment"].contains(assignment.kind),
              let left = assignment.child(namedField: "left"),
              text(left, in: bytes) == "__all__"
        else { continue }
        guard let right = assignment.child(namedField: "right"),
              ["list", "tuple"].contains(right.kind)
        else { return nil }
        var listed = assignment.kind == "assignment" ? Set<String>() : names ?? []
        for element in right.namedChildren {
            guard element.kind == "string",
                  let content = element.namedChildren.first(where: { $0.kind == "string_content" }),
                  let name = text(content, in: bytes)
            else { return nil }
            listed.insert(name)
        }
        names = listed
    }
    return names
}

private func parameterName(_ node: Node) -> Node? {
    if node.kind == "identifier" { return node }
    if node.kind == "list_splat_pattern" || node.kind == "dictionary_splat_pattern" {
        return node.namedChildren.first
    }
    if let name = node.child(namedField: "name") { return name }
    if let pattern = node.child(namedField: "pattern") { return parameterName(pattern) }
    let child = node.namedChildren.first
    return child.flatMap { parameterName($0) } ?? child
}

private func simpleIdentifier(_ node: Node) -> Node? {
    if node.kind == "identifier" { return node }
    if node.kind == "pattern" {
        return node.namedChildren.first.flatMap(simpleIdentifier)
    }
    return nil
}

package func pythonLocalReferences(
    in tree: Tree,
    bytes: [UInt8]
) -> (
    bindings: [BindingRecord],
    referencesByBinding: [[CodeInsightCore.ByteRange]]
) {
    let names = Interner<NameID>()
    var bindings: [BindingRecord] = []
    var referencesByBinding: [[CodeInsightCore.ByteRange]] = []
    var scopeStack: [Int] = []
    var scopeKinds: [ScopeKind] = []
    var scopeParents: [Int?] = []
    var scopeBindings: [[String: Int]] = []
    var classStack: [CodeInsightCore.ByteRange] = []

    func enterScope(_ kind: ScopeKind) -> Int {
        let parent: Int?
        switch kind {
        case .function, .closure:
            parent = scopeStack.last(where: { scopeKinds[$0] != .class })
        default:
            parent = scopeStack.last
        }
        let id = scopeKinds.count
        scopeKinds.append(kind)
        scopeParents.append(parent)
        scopeBindings.append([:])
        scopeStack.append(id)
        return id
    }

    func leaveScope(_ id: Int) {
        if scopeStack.last == id {
            scopeStack.removeLast()
        }
    }

    func appendBinding(_ nameNode: Node, kind: BindingKind, typeRef: TypeRef? = nil) {
        guard let scopeID = scopeStack.last,
              let name = text(nameNode, in: bytes)
        else { return }
        let index = bindings.count
        bindings.append(BindingRecord(
            scopeID: ScopeID(rawValue: UInt32(scopeID)),
            localNameID: names.intern(name),
            space: .value,
            kind: kind,
            declarationRange: coreRange(nameNode),
            targetHint: nil,
            typeRef: typeRef
        ))
        referencesByBinding.append([])
        scopeBindings[scopeID][name] = index
    }

    func bindingIndex(_ name: String) -> Int? {
        var id = scopeStack.last
        while let current = id {
            if let index = scopeBindings[current][name] {
                return index
            }
            id = scopeParents[current]
        }
        return nil
    }

    func recordReference(_ node: Node) {
        guard node.kind == "identifier",
              let name = text(node, in: bytes),
              let index = bindingIndex(name)
        else { return }
        referencesByBinding[index].append(coreRange(node))
    }

    func walkParameter(_ node: Node) {
        if let type = node.child(namedField: "type") {
            walk(type)
        }
        if let value = node.child(namedField: "value") {
            walk(value)
        }
        if let nameNode = parameterName(node)
            ?? (node.kind == "identifier" ? node : nil)
        {
            // `self`/`cls` → the enclosing class; annotated params carry
            // their TypeRef (P4). `Self` stays a plain name here.
            let typeRef = isSelf(nameNode, bytes: bytes)
                ? classStack.last.map(TypeRef.selfType)
                : pythonAnnotation(of: node).flatMap { pythonAnnotationTypeRef($0, bytes: bytes) }
            appendBinding(nameNode, kind: .param, typeRef: typeRef)
        }
    }

    func walk(_ node: Node) {
        switch node.kind {
        case "decorated_definition":
            if let definition = node.child(namedField: "definition") {
                for child in node.namedChildren where child.byteRange != definition.byteRange {
                    walk(child)
                }
                walk(definition)
            }
            return
        case "function_definition":
            guard let name = node.child(namedField: "name"),
                  let parameters = node.child(namedField: "parameters"),
                  let body = node.child(namedField: "body")
            else { return }
            appendBinding(name, kind: .letBinding)
            let scopeID = enterScope(.function)
            for parameter in parameters.namedChildren {
                walkParameter(parameter)
            }
            for child in node.namedChildren where child.byteRange != name.byteRange
                && child.byteRange != parameters.byteRange
                && child.byteRange != body.byteRange
            {
                walk(child)
            }
            walk(body)
            leaveScope(scopeID)
            return
        case "class_definition":
            guard let name = node.child(namedField: "name"),
                  let body = node.child(namedField: "body")
            else { return }
            appendBinding(name, kind: .letBinding)
            let scopeID = enterScope(.class)
            classStack.append(coreRange(name))
            for child in node.namedChildren where child.byteRange != name.byteRange
                && child.byteRange != body.byteRange
            {
                walk(child)
            }
            walk(body)
            classStack.removeLast()
            leaveScope(scopeID)
            return
        case "lambda":
            let scopeID = enterScope(.closure)
            if let parameters = node.child(namedField: "parameters") {
                for parameter in parameters.namedChildren {
                    walkParameter(parameter)
                }
            }
            if let body = node.child(namedField: "body") {
                walk(body)
            }
            leaveScope(scopeID)
            return
        case "assignment":
            if let right = node.child(namedField: "right") {
                walk(right)
            }
            if let left = node.child(namedField: "left"),
               let name = simpleIdentifier(left)
            {
                appendBinding(
                    name,
                    kind: .assignment,
                    typeRef: pythonAssignmentTypeRef(node, bytes: bytes)
                )
            }
            return
        case "import_statement", "import_from_statement",
             "global_statement", "nonlocal_statement",
             "string", "concatenated_string", "comment":
            return
        case "attribute":
            if let object = node.child(namedField: "object") {
                walk(object)
            }
            return
        case "keyword_argument":
            if let value = node.child(namedField: "value") {
                walk(value)
            }
            return
        default:
            recordReference(node)
        }
        for child in node.namedChildren {
            walk(child)
        }
    }

    let moduleScope = enterScope(.module)
    walk(tree.rootNode)
    leaveScope(moduleScope)
    return (bindings, referencesByBinding)
}
