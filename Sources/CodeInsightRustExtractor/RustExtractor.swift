import CodeInsightCore
import CTreeSitterRust
import Foundation
import TreeSitterKit

public struct RustExtractor: LanguageExtractor, Sendable {
    #if DEBUG
    @TaskLocal public static var parseObserver: (@Sendable () -> Void)?
    #endif

    public init() {}

    public var language: LanguageID { .rust }
    public var grammarVersion: UInt32 { RustExtractorInfo.grammarVersion }
    public var extractorVersion: UInt32 { RustExtractorInfo.extractorVersion }

    public func extractWithDiagnostics(
        bytes: [UInt8],
        key: ContentIndexKey,
        interner: ExtractionInterners
    ) throws -> (index: ContentIndex, containsErrorNodes: Bool) {
        let (parser, tree) = try parsed(bytes, mode: key.languageMode)
        return extractWithDiagnostics(tree: tree, parser: parser, bytes: bytes, key: key, interner: interner)
    }

    public func extractWithDiagnostics(
        tree: Tree,
        parser: Parser,
        bytes: [UInt8],
        key: ContentIndexKey,
        interner: ExtractionInterners
    ) -> (index: ContentIndex, containsErrorNodes: Bool) {
        let builder = RustIndexBuilder(bytes: bytes, interner: interner) { observedParse(parser, bytes: $0) }
        return (builder.index(key: key, root: tree.rootNode), tree.rootNode.hasError)
    }

    /// The parameters and `let`s of the file, each with where it is used.
    public func localReferences(
        tree: Tree,
        bytes: [UInt8]
    ) -> (bindings: [BindingRecord], referencesByBinding: [[CodeInsightCore.ByteRange]]) {
        let builder = RustIndexBuilder(
            bytes: bytes, interner: ExtractionInterners(names: Interner(), strings: Interner()), parseMacro: nil
        )
        builder.visit(tree.rootNode)
        let locals = zip(builder.bindings, builder.referencesByBinding).filter { [.param, .letBinding].contains($0.0.kind) }
        return (locals.map(\.0), locals.map(\.1))
    }

    public func identifierRanges(
        named name: String,
        in bytes: [UInt8],
        mode: LanguageMode
    ) throws -> [CodeInsightCore.ByteRange] {
        TreeSitterKit.identifierRanges(named: name, under: try parsed(bytes, mode: mode).tree.rootNode, in: bytes) {
            $0.contains("identifier")
        }
    }

    public func identifierRanges(named name: String, in bytes: [UInt8]) throws -> [CodeInsightCore.ByteRange] {
        try identifierRanges(named: name, in: bytes, mode: LanguageMode(language: .rust))
    }

    private func parsed(_ bytes: [UInt8], mode: LanguageMode) throws -> (parser: Parser, tree: Tree) {
        guard mode.language == language else {
            throw extractionError("RustExtractor does not support \(mode.language)")
        }
        guard let grammar = tree_sitter_rust(), let parser = Parser(language: grammar),
              let tree = observedParse(parser, bytes: bytes)
        else { throw extractionError("Rust parser unavailable or parse failed") }
        return (parser, tree)
    }

    private func observedParse(_ parser: Parser, bytes: [UInt8]) -> Tree? {
        #if DEBUG
        Self.parseObserver?()
        #endif
        return parser.parse(bytes)
    }
}

/// Walks the tree with a stack of its own: a long `+` chain nests thousands deep.
private final class RustIndexBuilder: ContentIndexBuilder {
    /// A node the walk is inside, and what ends with it.
    private struct Frame {
        let node: Node
        let kind: String
        let children: [Node]
        var next = 0
        var opensScope = false
        var opensRegion = false
        var opensFacet = false
        var opensPattern = false
        /// The locals a `let` declares, in scope only after it.
        var locals: [Int] = []

        func child(_ kinds: String...) -> Node? { children.first { kinds.contains($0.kind) } }
    }

    /// What names mean inside a scope, beside `scopeStack`.
    private struct Context {
        /// The type of the enclosing impl, which `Self` and `self` mean.
        var selfType: (name: NameID, range: CodeInsightCore.ByteRange)?
        var generics: Set<NameID> = []
        /// K-R1.5: the bound of each generic parameter that has exactly one
        /// constraint across `<T: Read>` and `where T: Read`.
        var bounds: [NameID: CodeInsightCore.ByteRange] = [:]
        /// The locals declared in this very scope.
        var locals: [NameID: Int] = [:]
    }

    /// A pattern whose names are being, or will be, bound.
    private struct Pattern {
        let scope: ScopeID
        let kind: BindingKind
        var hint: UnresolvedSymbolRef?
        var typeRef: TypeRef?
        /// The frame of the `let` its names wait for.
        var letFrame: Int?
    }

    private struct NodeKey: Hashable {
        let kind: String
        let range: CodeInsightCore.ByteRange
    }

    private static let maxMacroDepth = 3

    private(set) var referencesByBinding: [[CodeInsightCore.ByteRange]] = []
    /// Parses a macro's body as items; nil when only local references are wanted.
    private let parseMacro: (([UInt8]) -> Tree?)?
    private var frames: [Frame] = []
    private var contexts: [Context] = []
    private var pendingPatterns: [NodeKey: Pattern] = [:]
    private var patterns: [Pattern] = []

    private var collectsReferences: Bool { parseMacro == nil }

    init(bytes: [UInt8], interner: ExtractionInterners, parseMacro: (([UInt8]) -> Tree?)?) {
        self.parseMacro = parseMacro
        super.init(bytes: bytes, interner: interner)
    }

    func index(key: ContentIndexKey, root: Node) -> ContentIndex {
        visit(root)
        return makeIndex(key: key, root: root)
    }

    // MARK: Walking

    /// `macroDepth`: how many macro calls `root` was lifted out of.
    func visit(_ root: Node, macroDepth: Int = 0) {
        let base = frames.count
        open(root, macroDepth: macroDepth, isLifted: macroDepth > 0)
        while frames.count > base {
            let top = frames.count - 1
            if frames[top].next < frames[top].children.count {
                frames[top].next += 1
                open(frames[top].children[frames[top].next - 1], macroDepth: macroDepth, isLifted: false)
            } else {
                close(frames.removeLast())
            }
        }
    }

    private func open(_ node: Node, macroDepth: Int, isLifted: Bool) {
        let frame = enter(node, isLifted: isLifted)
        switch frame.kind {
        case "macro_invocation":
            if macroDepth < Self.maxMacroDepth,
               ["source_file", "declaration_list", "block", "expression_statement"].contains(frames.last?.kind),
               let (items, start) = macroItems(of: frame)
            {
                let outer = offset
                offset = start
                for item in items { visit(item, macroDepth: macroDepth + 1) }
                offset = outer
            }
            close(frame)
        case "macro_definition", "use_declaration", "extern_crate_declaration":
            close(frame)
        default:
            frames.append(frame)
        }
    }

    private func enter(_ node: Node, isLifted: Bool) -> Frame {
        var frame = Frame(node: node, kind: node.kind, children: node.namedChildren)
        var facet: UInt32?
        var selfType: (NameID, CodeInsightCore.ByteRange)?
        if !collectsReferences { (facet, selfType) = declare(&frame, isLifted: isLifted) }
        // A damaged file can have an ERROR root with valid declarations inside.
        // It still needs a file scope for imports and constant initializers.
        if let kind = scopeKind(of: frame) ?? (contexts.isEmpty ? .module : nil) {
            openScope(kind, of: frame, selfType: selfType)
            frame.opensScope = true
        }

        if let pattern = pendingPatterns.removeValue(forKey: key(node)) {
            patterns.append(pattern)
            frame.opensPattern = true
        }
        if let pattern = patterns.last {
            if binds(frame, in: pattern) { bind(node, pattern) }
        } else if collectsReferences {
            recordReference(frame)
        }
        findPatterns(in: frame)
        guard !collectsReferences else { return frame }

        frame.opensRegion = openRegion(for: frame, facet: facet)
        switch frame.kind {
        case "macro_invocation", "call_expression":
            recordCall(frame)
        case "use_declaration":
            if let argument = frame.children.first(where: { $0.kind != "visibility_modifier" }) {
                recordUse(argument, flags: frame.child("visibility_modifier") == nil ? [] : [.reexport])
            }
        case "extern_crate_declaration":
            let names = frame.children.filter { $0.kind == "identifier" }.map(text)
            if let first = names.first, let name = first {
                appendImport(node, from: name, imported: name, local: names.last! ?? name, kind: .module, scope: importScope)
            }
        default:
            break
        }
        return frame
    }

    private func close(_ frame: Frame) {
        frame.locals.forEach(activate)
        if frame.opensPattern { patterns.removeLast() }
        if frame.opensRegion { popRegion() }
        if frame.opensScope {
            popScope()
            contexts.removeLast()
        }
        if frame.opensFacet { facetStack.removeLast() }
    }

    /// The items a macro call's `{ … }` spells, and where they start; nil
    /// when it holds anything else.
    private func macroItems(of call: Frame) -> (items: [Node], start: UInt32)? {
        guard let body = call.child("token_tree").map(coreRange) else { return nil }
        let lower = Int(body.lowerBound), upper = Int(body.upperBound)
        guard lower < upper, upper <= bytes.count, bytes[lower] == UInt8(ascii: "{"), bytes[upper - 1] == UInt8(ascii: "}"),
              let root = parseMacro?(Array(bytes[(lower + 1)..<(upper - 1)]))?.rootNode,
              root.kind == "source_file", !root.hasError
        else { return nil }
        let nodes = root.namedChildren.filter { !["line_comment", "block_comment", "attribute_item"].contains($0.kind) }
        let isItems = nodes.allSatisfy {
            $0.kind == "use_declaration" || $0.kind == "macro_invocation"
                || Self.declarations[$0.kind]?.isMacroItem == true
        }
        return isItems ? (nodes, UInt32(lower + 1)) : nil
    }

    // MARK: Declarations

    private struct Declaration {
        let kind: DeclarationKind
        var space = SymbolSpace.value
        var name = "identifier"
        /// Whether it is recorded from a macro's body too.
        var isMacroItem = true
        /// The declaration it must be directly in.
        var container: DeclarationKind?
    }

    private static let declarations: [String: Declaration] = [
        "function_item": Declaration(kind: .rustFn),
        "function_signature_item": Declaration(kind: .rustMethod, isMacroItem: false, container: .rustTrait),
        "struct_item": Declaration(kind: .rustStruct, space: .type, name: "type_identifier"),
        "enum_item": Declaration(kind: .rustEnum, space: .type, name: "type_identifier"),
        "trait_item": Declaration(kind: .rustTrait, space: .type, name: "type_identifier"),
        "type_item": Declaration(kind: .rustTypeAlias, space: .type, name: "type_identifier"),
        "impl_item": Declaration(kind: .rustImpl, space: .type),
        "mod_item": Declaration(kind: .rustMod, space: .module),
        "const_item": Declaration(kind: .rustConst),
        "static_item": Declaration(kind: .rustStatic),
        "enum_variant": Declaration(kind: .rustEnumVariant, isMacroItem: false, container: .rustEnum),
        "macro_definition": Declaration(kind: .rustMacro, space: .macro, isMacroItem: false),
        "field_declaration": Declaration(kind: .rustField, name: "field_identifier", isMacroItem: false, container: .rustStruct),
    ]

    private var containerKind: DeclarationKind? { facetStack.last.map { symbols[Int($0)].kind } }

    /// Records what `frame` declares, and says what `Self` means in an impl.
    private func declare(
        _ frame: inout Frame, isLifted: Bool
    ) -> (facet: UInt32?, selfType: (NameID, CodeInsightCore.ByteRange)?) {
        let node = frame.node
        guard let declaration = Self.declarations[frame.kind],
              declaration.container == nil || declaration.container == containerKind
        else { return (nil, nil) }
        var kind = declaration.kind
        if kind == .rustFn, frames.last?.kind == "declaration_list",
           let container = containerKind, container == .rustImpl || container == .rustTrait
        {
            kind = .rustMethod
        }
        let isFunction = kind == .rustFn || kind == .rustMethod
        // `impl Trait for Type`: the last of these is the type.
        let implemented = kind == .rustImpl ? frame.children.filter {
            !["type_parameters", "where_clause", "declaration_list"].contains($0.kind)
        } : []
        let name = kind == .rustImpl ? implemented.last.flatMap(typeName)
            : isFunction ? frame.child("identifier", "metavariable") : frame.child(declaration.name)
        // Attributes are an item's preceding siblings, with comments in
        // between. An item lifted out of a macro has none.
        let siblings = isLifted ? [] : frames.last.map { $0.children[..<($0.next - 1)] } ?? []
        let attributes = kind == .rustFn || kind == .rustMacro
            ? siblings.reversed().prefix { ["attribute_item", "line_comment", "block_comment"].contains($0.kind) }
                .filter { $0.kind == "attribute_item" }
            : []
        let body = isFunction ? frame.child("block") : nil
        guard let name, let facet = appendFacet(
            kind, space: declaration.space, name: name, range: node, body: body, parent: facetStack.last,
            hasFingerprint: isFunction, typeRef: kind == .rustField ? fieldType(node) : nil,
            visibility: visibility(of: frame, kind: kind, attributes: attributes)
        ) else { return (nil, nil) }

        var selfType: (NameID, CodeInsightCore.ByteRange)?
        switch kind {
        case .rustFn:
            // A proc-macro function also declares the macro it exports.
            if let macro = procMacroName(of: name, attributes: attributes) {
                appendFacet(.rustMacro, space: .macro, name: macro, range: node, body: body, parent: facetStack.last, visibility: .public)
            }
        case .rustTrait:
            // `trait Sub: Base + mod::Other<T>`, and `where Self: Base` too;
            // `?Sized` and lifetimes are not recorded.
            let predicates = frame.child("where_clause")?.namedChildren.filter {
                $0.kind == "where_predicate" && $0.child(namedField: "left").flatMap(text) == "Self"
            } ?? []
            for bounds in [frame.child("trait_bounds")] + predicates.map({ $0.child(namedField: "bounds") }) {
                for bound in bounds?.namedChildren ?? [] where bound.kind != "removed_trait_bound" {
                    if let base = typeName(in: bound) { appendSupertype(base, facet: facet) }
                }
            }
        case .rustImpl:
            let trait = implemented.count > 1 ? typeName(in: implemented[0]) : nil
            let traitName = trait.flatMap(text)
            guard trait == nil || traitName != nil else { break }
            let type = symbols[Int(facet)]
            implRelations.append(ImplRelation(
                implFacetIndex: facet, traitNameID: traitName.map(names.intern), traitNameRange: trait.map(coreRange),
                typeNameID: type.nameID
            ))
            selfType = (type.nameID, type.nameRange)
        default:
            break
        }
        if [.rustStruct, .rustEnum, .rustTrait, .rustImpl].contains(kind)
            || kind == .rustMod && frame.child("declaration_list") != nil
        {
            facetStack.append(facet)
            frame.opensFacet = true
        }
        return (facet, selfType)
    }

    /// The written modifier. Impl blocks, enum variants, trait members and
    /// the members of a trait impl have none of their own; a `macro_rules!`
    /// is public only under `#[macro_export]`.
    private func visibility(of frame: Frame, kind: DeclarationKind, attributes: [Node]) -> DeclarationVisibility? {
        switch kind {
        case .rustImpl, .rustEnumVariant:
            return nil
        case .rustMacro:
            return attributes.contains { text($0)?.contains("macro_export") == true } ? .public : .private
        default:
            switch containerKind {
            case .rustTrait: return nil
            case .rustImpl where implRelations.last(where: { $0.implFacetIndex == facetStack.last })?.traitNameID != nil: return nil
            default: break
            }
            switch frame.child("visibility_modifier").flatMap(text)?.filter({ !$0.isWhitespace }) {
            case "pub": return .public
            case nil, "pub(self)": return .private
            default: return .restricted
            }
        }
    }

    /// `#[proc_macro]` / `#[proc_macro_attribute]` name the function itself;
    /// `#[proc_macro_derive(Name, …)]` names `Name`.
    private func procMacroName(of function: Node, attributes: [Node]) -> Node? {
        for case let attribute? in attributes.map({ $0.namedChildren.first { $0.kind == "attribute" } }) {
            switch attribute.namedChildren.first.flatMap(text) {
            case "proc_macro", "proc_macro_attribute":
                return function
            case "proc_macro_derive":
                return attribute.child(namedField: "arguments")?.namedChildren.first { $0.kind == "identifier" }
            default:
                continue
            }
        }
        return nil
    }

    private func typeName(in node: Node) -> Node? {
        switch node.kind {
        case "lifetime": return nil
        case "identifier", "type_identifier", "primitive_type": return node
        case "scoped_type_identifier": return node.namedChildren.reversed().lazy.compactMap(typeName).first
        default: return node.namedChildren.lazy.compactMap(typeName).first
        }
    }

    // MARK: Scopes and regions

    private func scopeKind(of frame: Frame) -> ScopeKind? {
        switch frame.kind {
        case "block", "for_expression": .block
        case "function_item": .function
        case "closure_expression": .closure
        case "impl_item": .impl
        case "match_arm": .matchArm
        case "mod_item": frame.child("declaration_list") == nil ? nil : .module
        case "if_expression", "while_expression": frame.child("let_condition", "let_chain") == nil ? nil : .block
        default: nil
        }
    }

    private func openScope(_ kind: ScopeKind, of frame: Frame, selfType: (NameID, CodeInsightCore.ByteRange)?) {
        // The names of `if let`, `while let` and `for` are seen in the body.
        let body = ["if_expression", "while_expression", "for_expression"].contains(frame.kind) ? frame.child("block") : nil
        pushScope(body ?? frame.node, kind: kind, parent: contexts.isEmpty ? nil : scope)
        var context = contexts.last ?? Context()
        context.locals = [:]
        if let selfType { context.selfType = selfType }
        if !collectsReferences { addGenerics(of: frame, to: &context) }
        contexts.append(context)
    }

    private func addGenerics(of frame: Frame, to context: inout Context) {
        var bounds: [NameID: [CodeInsightCore.ByteRange]] = [:]
        func add(_ name: NameID, _ parent: Node) {
            for bound in parent.namedChildren.first(where: { $0.kind == "trait_bounds" })?.namedChildren ?? [] {
                bounds[name, default: []].append(coreRange(bound))
            }
        }
        for parameter in frame.child("type_parameters")?.namedChildren ?? [] where parameter.kind == "type_parameter" {
            guard let name = parameter.namedChildren.first(where: { $0.kind == "type_identifier" }).flatMap(nameID) else { continue }
            context.generics.insert(name)
            add(name, parameter)
        }
        for predicate in frame.child("where_clause")?.namedChildren ?? [] where predicate.kind == "where_predicate" {
            if let left = predicate.namedChildren.first, left.kind == "type_identifier", let name = nameID(left) {
                add(name, predicate)
            }
        }
        for (name, ranges) in bounds where ranges.count == 1 { context.bounds[name] = ranges[0] }
    }

    private func openRegion(for frame: Frame, facet: UInt32?) -> Bool {
        switch frame.kind {
        case "function_item":
            pushRegion(frame.node, kind: isMethod ? .method : .function, scope: scope, facet: facet)
        case "closure_expression":
            pushRegion(frame.node, kind: .closure, scope: scope, facet: nil)
        case "const_item", "static_item":
            guard let facet, let value = child(after: "=", in: frame.node) else { return false }
            pushRegion(value, kind: .constantInitializer, scope: scope, facet: facet)
        default:
            return false
        }
        return true
    }

    /// Whether the function being entered is in an `impl` or a trait.
    private var isMethod: Bool {
        guard frames.last?.kind == "declaration_list" else { return false }
        let owner = frames.last { ["impl_item", "trait_item", "mod_item", "source_file"].contains($0.kind) }?.kind
        return owner == "impl_item" || owner == "trait_item"
    }

    /// `use` in a function's own block is seen in the whole function.
    private var importScope: ScopeID {
        guard scopeStack.count >= 2, kind(of: scope) == .block,
              case let outer = scopeStack[scopeStack.count - 2], kind(of: outer) == .function
        else { return scope }
        return outer
    }

    // MARK: Bindings

    /// Notes the patterns `frame` holds, to bind their names once the walk is there.
    private func findPatterns(in frame: Frame) {
        let node = frame.node
        func note(_ pattern: Node?, _ kind: BindingKind, hint: UnresolvedSymbolRef? = nil, typeRef: TypeRef? = nil, letFrame: Int? = nil) {
            guard let pattern else { return }
            let isName = pattern.kind == "identifier" || pattern.kind == "self"
            pendingPatterns[key(pattern)] = Pattern(
                scope: scope, kind: kind, hint: isName ? hint : nil, typeRef: isName ? typeRef : nil, letFrame: letFrame
            )
        }
        // A body-less signature (`fn area(&self);`) or a `fn(x: T)` type
        // declares no binding in the surrounding scope.
        var isInSignature: Bool {
            frames.count > 1 && ["function_signature_item", "function_type"].contains(frames[frames.count - 2].kind)
        }
        switch frame.kind {
        case "parameter" where !isInSignature:
            // `mut x: T` — the pattern, not the `mut`.
            let pattern = node.child(namedField: "pattern")
            if collectsReferences { return note(pattern, .param) }
            note(pattern, .param, hint: annotatedHint(node), typeRef: annotatedType(node))
        case "self_parameter" where !isInSignature:
            let type = collectsReferences ? nil : contexts.last?.selfType
            note(frame.child("self"), .param, hint: type.map { UnresolvedSymbolRef(nameID: $0.name, hintKind: .unqualified) },
                 typeRef: type.map { .selfType($0.range) })
        case "closure_parameters":
            for child in frame.children where child.kind != "parameter" && child.kind != "self_parameter" { note(child, .param) }
        case "let_declaration":
            let pattern = frame.children.first { $0.kind != "mutable_specifier" }
            if collectsReferences { return note(pattern, .letBinding, letFrame: frames.count) }
            note(pattern, .letBinding, hint: annotatedHint(node) ?? constructedHint(node),
                 typeRef: annotatedType(node) ?? constructedType(node).map { .constructed(coreRange($0)) })
        case "match_arm":
            note(frame.child("match_pattern")?.namedChildren.first, .patternBinding)
        case "let_condition":
            note(frame.children.first, .patternBinding)
        case "for_expression":
            note(frame.children.first { $0.kind != "label" }, .patternBinding)
        default:
            break
        }
    }

    /// Whether `frame` is a name that `pattern` binds, not one it mentions.
    private func binds(_ frame: Frame, in pattern: Pattern) -> Bool {
        switch frame.kind {
        case "shorthand_field_identifier": return true
        case "self": return pattern.kind == .param
        case "identifier": break
        default: return false
        }
        switch frames.last?.kind {
        case nil, "scoped_identifier", "scoped_type_identifier", "generic_pattern", "range_pattern", "struct_pattern": return false
        case "tuple_struct_pattern": return frames[frames.count - 1].next != 1
        default: return true
        }
    }

    private func bind(_ node: Node, _ pattern: Pattern) {
        guard text(node) != nil else { return }
        let index = bindings.count
        appendBinding(node, scope: pattern.scope, kind: pattern.kind, typeRef: pattern.typeRef, hint: pattern.hint)
        guard collectsReferences else { return }
        referencesByBinding.append([])
        if let frame = pattern.letFrame { frames[frame].locals.append(index) } else { activate(index) }
    }

    private func activate(_ index: Int) {
        let binding = bindings[index]
        guard binding.kind == .param || binding.kind == .letBinding,
              let at = scopeStack.lastIndex(of: binding.scopeID) else { return }
        contexts[at].locals[binding.localNameID] = index
    }

    private func recordReference(_ frame: Frame) {
        guard ["identifier", "self", "shorthand_field_identifier"].contains(frame.kind),
              !frames.contains(where: { $0.kind == "attribute_item" }) else { return }
        switch frames.last?.kind {
        case "scoped_identifier": return
        case "function_item", "function_signature_item", "mod_item", "const_item", "static_item":
            // The declared name itself.
            if frames[frames.count - 1].next == 1 { return }
        default: break
        }
        guard let name = nameID(frame.node),
              let binding = contexts.reversed().lazy.compactMap({ $0.locals[name] }).first else { return }
        referencesByBinding[binding].append(coreRange(frame.node))
    }

    // MARK: Types

    private func annotatedHint(_ node: Node) -> UnresolvedSymbolRef? {
        guard let type = child(after: ":", in: node), !holdsDynamicType(type) else { return nil }
        return supportedTypeName(in: type).flatMap(concreteName).map { UnresolvedSymbolRef(nameID: $0, hintKind: .unqualified) }
    }

    private func constructedHint(_ node: Node) -> UnresolvedSymbolRef? {
        constructedType(node).flatMap(supportedTypeName).flatMap(concreteName)
            .map { UnresolvedSymbolRef(nameID: $0, hintKind: .member) }
    }

    /// The name, unless it is a generic parameter's.
    private func concreteName(_ node: Node) -> NameID? {
        nameID(node).flatMap { contexts.last?.generics.contains($0) == true ? nil : $0 }
    }

    /// R1.2 item 3: `S` of an un-annotated `let` initialized from `S::new()`
    /// or `S { .. }`, one certainty notch weaker downstream.
    private func constructedType(_ node: Node) -> Node? {
        guard let value = child(after: "=", in: node), let first = value.namedChildren.first else { return nil }
        switch value.kind {
        case "struct_expression": return first
        case "call_expression" where first.kind == "scoped_identifier":
            let path = first.namedChildren
            return path.last.flatMap(text) == "new" ? path.first : nil
        default: return nil
        }
    }

    /// R1.2/R1.4: the type spelled in a `:` annotation, reduced to a
    /// primitive, a generic parameter (with its single bound when there is
    /// exactly one), the enclosing impl's type for `Self`, or the named head.
    private func annotatedType(_ node: Node) -> TypeRef? {
        guard let type = child(after: ":", in: node) else { return nil }
        if type.kind == "type_identifier", text(type) == "Self", let selfType = contexts.last?.selfType {
            return .selfType(selfType.range)
        }
        guard let head = typeHead(type) else { return nil }
        let range = coreRange(head)
        if head.kind == "primitive_type" { return .primitive(range) }
        guard let name = nameID(head) else { return nil }
        if let bound = contexts.last?.bounds[name] { return .genericBound(parameter: range, bound: bound) }
        return contexts.last?.generics.contains(name) == true ? .genericUnbounded(parameter: range) : .named(range)
    }

    private func fieldType(_ node: Node) -> TypeRef? {
        child(after: ":", in: node).flatMap(typeHead).map {
            $0.kind == "primitive_type" ? .primitive(coreRange($0)) : .named(coreRange($0))
        }
    }

    private static let peeledTypes: Set<String> = [
        "Box", "Rc", "Arc", "RefCell", "Cell", "Mutex", "RwLock", "Option", "Vec",
    ]

    /// R1.4 head-type stripping: the name the type hop should land on.
    /// Wrappers (`&`, `*const`, `dyn`, `impl` and `peeledTypes`) peel to
    /// their first type argument, paths to their last segment.
    private func typeHead(_ type: Node) -> Node? {
        switch type.kind {
        case "reference_type", "pointer_type", "scoped_type_identifier":
            // `&mut Box<S>` carries a named `mutable_specifier`; the type is
            // the last named child.
            return type.namedChildren.last.flatMap(typeHead)
        case "dynamic_type", "abstract_type":
            return type.namedChildren.first.flatMap(typeHead)
        case "generic_type":
            // Paths peel first, so `std::boxed::Box<S>` is a `Box` too.
            guard let outer = type.namedChildren.first.flatMap(typeHead), let name = text(outer) else { return nil }
            guard Self.peeledTypes.contains(name),
                  let argument = type.namedChildren.first(where: { $0.kind == "type_arguments" })?.namedChildren.first
            else { return outer }
            return typeHead(argument)
        case "identifier", "type_identifier", "primitive_type":
            return type
        default:
            return nil
        }
    }

    private func supportedTypeName(in node: Node) -> Node? {
        switch node.kind {
        case "identifier", "type_identifier", "primitive_type": node
        case "generic_type": node.namedChildren.first.flatMap(supportedTypeName)
        case "reference_type", "scoped_type_identifier":
            node.namedChildren.reversed().lazy.compactMap(supportedTypeName).first
        default: nil
        }
    }

    private func holdsDynamicType(_ node: Node) -> Bool {
        node.kind == "dynamic_type" || node.namedChildren.contains(where: holdsDynamicType)
    }

    // MARK: Calls and imports

    private func recordCall(_ frame: Frame) {
        guard var callee = frame.children.first else { return }
        if frame.kind == "macro_invocation" {
            switch callee.kind {
            case "identifier", "self", "super": appendCall(frame.node, name: callee, kind: .macroInvocation)
            case "scoped_identifier":
                if let name = callee.namedChildren.last { appendCall(frame.node, name: name, kind: .macroInvocation) }
            default: break
            }
            return
        }
        if callee.kind == "generic_function" {
            guard let function = callee.namedChildren.first else { return }
            callee = function
        }
        if callee.kind == "identifier" { return appendCall(frame.node, name: callee, kind: .directCall) }
        let parts = callee.namedChildren
        guard parts.count >= 2 else { return }
        if callee.kind == "scoped_identifier" {
            appendCall(frame.node, name: parts[parts.count - 1], kind: .qualifiedCall, qualifier: parts[0])
        } else if callee.kind == "field_expression" {
            appendCall(frame.node, name: parts[parts.count - 1], kind: .methodCall, receiver: parts[0])
        }
    }

    private func recordUse(_ node: Node, prefix: String = "", flags: ImportFlags) {
        let children = node.namedChildren
        func joined(_ path: String) -> String { prefix.isEmpty ? path : "\(prefix)::\(path)" }
        func last(_ path: String) -> String { path.split(separator: "::").last.map(String.init) ?? path }
        func add(_ path: String, imported: String?, local: String?, isWildcard: Bool = false) {
            guard !path.isEmpty else { return }
            appendImport(node, from: path, imported: imported, local: local, kind: isWildcard ? .namespace : .named,
                         flags: isWildcard ? flags.union(.wildcard) : flags, scope: importScope)
            if flags.contains(.reexport), let local { appendExport(local, at: node, reexportsLast: true) }
        }
        switch node.kind {
        case "use_list":
            for child in children { recordUse(child, prefix: prefix, flags: flags) }
        case "scoped_use_list":
            guard let path = children.first.flatMap(text), let list = children.last, list.kind == "use_list" else { return }
            recordUse(list, prefix: joined(path), flags: flags)
        case "use_as_clause":
            guard children.count >= 2, let path = text(children[0]), let alias = text(children[children.count - 1]) else { return }
            add(path == "self" ? prefix : joined(path), imported: last(path == "self" ? prefix : path), local: alias)
        case "use_wildcard":
            add(children.first.flatMap(text).map(joined) ?? prefix, imported: nil, local: nil, isWildcard: true)
        case "self" where !prefix.isEmpty:
            add(prefix, imported: last(prefix), local: last(prefix))
        case "identifier", "scoped_identifier", "crate", "self", "super", "metavariable":
            guard let path = text(node) else { return }
            add(joined(path), imported: last(path), local: last(path))
        default:
            break
        }
    }

    // MARK: Nodes

    private func key(_ node: Node) -> NodeKey { NodeKey(kind: node.kind, range: coreRange(node)) }

    private func nameID(_ node: Node) -> NameID? { text(node).map(names.intern) }

    /// The named child after the first `token`, such as the type after `:`.
    private func child(after token: String, in node: Node) -> Node? {
        var isAfter = false
        for index in 0..<node.childCount {
            guard let child = node.child(at: index) else { continue }
            if child.kind == token { isAfter = true } else if isAfter, child.isNamed { return child }
        }
        return nil
    }
}
