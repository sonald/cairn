import CodeInsightCore
import Darwin
import TreeSitterKit

struct RustDeclarationSite {
    let facetIndex: UInt32?
    let initializerRange: CodeInsightCore.ByteRange?
    let implTypeNameID: NameID?
    let implTypeRange: CodeInsightCore.ByteRange?

    static let none = RustDeclarationSite(
        facetIndex: nil,
        initializerRange: nil,
        implTypeNameID: nil,
        implTypeRange: nil
    )
}

struct RustDeclarations {
    private struct Container {
        let owner: RustNodeKey
        let facetIndex: UInt32
        let kind: DeclarationKind
        /// `impl Trait for T`: its methods take the trait's visibility.
        let implementsTrait: Bool
    }

    let bytes: [UInt8]
    let names: Interner<NameID>
    private(set) var facets: [DeclarationFacet] = []
    private(set) var implRelations: [ImplRelation] = []
    private(set) var supertypes: [SupertypeRelation] = []
    private var containers: [Container] = []
    // ponytail: spares every file that cannot export a proc macro. A file that
    // does mention one still lists its parent's children for each free
    // function, quadratic in siblings per call; walk previous siblings instead
    // if such a file is ever slow.
    private let mentionsProcMacro: Bool

    init(bytes: [UInt8], names: Interner<NameID>) {
        self.bytes = bytes
        self.names = names
        let needle = Array("proc_macro".utf8)
        mentionsProcMacro = bytes.withUnsafeBytes {
            memmem($0.baseAddress, $0.count, needle, needle.count) != nil
        }
    }

    mutating func enter(
        _ node: Node,
        parent: Node?,
        ancestors: [Node],
        byteOffset: UInt32
    ) -> RustDeclarationSite {
        _ = ancestors

        let declaration: (DeclarationKind, SymbolSpace, Node)?
        switch node.kind {
        case "function_item":
            let kind: DeclarationKind = isMember(parent: parent)
                ? .rustMethod
                : .rustFn
            declaration = nameChild(of: node).map { (kind, .value, $0) }
        case "function_signature_item" where containers.last?.kind == .rustTrait:
            declaration = nameChild(of: node).map { (.rustMethod, .value, $0) }
        case "struct_item":
            declaration = directChild(of: node, kinds: ["type_identifier"])
                .map { (.rustStruct, .type, $0) }
        case "enum_item":
            declaration = directChild(of: node, kinds: ["type_identifier"])
                .map { (.rustEnum, .type, $0) }
        case "trait_item":
            declaration = directChild(of: node, kinds: ["type_identifier"])
                .map { (.rustTrait, .type, $0) }
        case "impl_item":
            declaration = implementedTypeName(in: node)
                .map { (.rustImpl, .type, $0) }
        case "mod_item":
            declaration = directChild(of: node, kinds: ["identifier"])
                .map { (.rustMod, .module, $0) }
        case "const_item":
            declaration = directChild(of: node, kinds: ["identifier"])
                .map { (.rustConst, .value, $0) }
        case "static_item":
            declaration = directChild(of: node, kinds: ["identifier"])
                .map { (.rustStatic, .value, $0) }
        case "type_item":
            declaration = directChild(of: node, kinds: ["type_identifier"])
                .map { (.rustTypeAlias, .type, $0) }
        case "enum_variant" where containers.last?.kind == .rustEnum:
            declaration = directChild(of: node, kinds: ["identifier"])
                .map { (.rustEnumVariant, .value, $0) }
        case "macro_definition":
            declaration = directChild(of: node, kinds: ["identifier"])
                .map { (.rustMacro, .macro, $0) }
        case "field_declaration" where containers.last?.kind == .rustStruct:
            declaration = directChild(of: node, kinds: ["field_identifier"])
                .map { (.rustField, .value, $0) }
        default:
            declaration = nil
        }

        guard let (kind, space, nameNode) = declaration,
              let name = nameNode.text(in: bytes, byteOffset: byteOffset),
              let facetIndex = UInt32(exactly: facets.count)
        else {
            return .none
        }

        let fingerprints = fingerprints(
            for: node,
            kind: kind,
            byteOffset: byteOffset
        )
        let fieldTypeRef: TypeRef?
        if kind == .rustField,
           let type = RustTypeHead.annotatedType(in: node),
           let head = RustTypeHead.head(
               in: type, bytes: bytes, byteOffset: byteOffset
           ) {
            fieldTypeRef = head.kind == "primitive_type"
                ? .primitive(head.coreByteRange(byteOffset: byteOffset))
                : .named(head.coreByteRange(byteOffset: byteOffset))
        } else {
            fieldTypeRef = nil
        }
        facets.append(DeclarationFacet(
            symbolGroupID: SymbolGroupID(rawValue: facetIndex),
            space: space,
            kind: kind,
            nameID: names.intern(name),
            range: node.coreByteRange(byteOffset: byteOffset),
            nameRange: nameNode.coreByteRange(byteOffset: byteOffset),
            parentFacetIndex: parentFacetIndex(for: kind),
            signatureFingerprint: fingerprints.signature,
            bodyFingerprint: fingerprints.body,
            typeRef: fieldTypeRef,
            visibility: visibility(of: node, parent: parent, kind: kind, byteOffset: byteOffset)
        ))

        // A proc-macro function also declares the macro it exports: its own
        // name, or the derive's name in `#[proc_macro_derive(Name)]`.
        if kind == .rustFn, let macroName = procMacroName(of: node, parent: parent, byteOffset: byteOffset),
           let macroString = macroName.text(in: bytes, byteOffset: byteOffset)
        {
            facets.append(DeclarationFacet(
                symbolGroupID: SymbolGroupID(rawValue: UInt32(facets.count)),
                space: .macro,
                kind: .rustMacro,
                nameID: names.intern(macroString),
                range: node.coreByteRange(byteOffset: byteOffset),
                nameRange: macroName.coreByteRange(byteOffset: byteOffset),
                parentFacetIndex: parentFacetIndex(for: .rustMacro),
                signatureFingerprint: fingerprints.signature,
                bodyFingerprint: fingerprints.body,
                visibility: .public
            ))
        }

        // `trait Sub: Base + mod::Other<T>`; `?Sized` and lifetimes are not
        // recorded.
        // `where Self: Base` counts as a supertrait too.
        let selfBounds = kind == .rustTrait
            ? (node.directNamedChild(where: { $0.kind == "where_clause" })?.namedChildren ?? [])
                .filter { $0.kind == "where_predicate" }
                .filter { $0.child(namedField: "left")?.text(in: bytes, byteOffset: byteOffset) == "Self" }
                .compactMap { $0.child(namedField: "bounds") }
            : []
        let traitBounds = kind == .rustTrait
            ? node.directNamedChild(where: { $0.kind == "trait_bounds" }).map { [$0] } ?? []
            : []
        for bounds in traitBounds + selfBounds {
            for bound in bounds.namedChildren where bound.kind != "removed_trait_bound" {
                guard let base = typeName(in: bound),
                      let baseName = base.text(in: bytes, byteOffset: byteOffset)
                else { continue }
                supertypes.append(SupertypeRelation(
                    facetIndex: facetIndex,
                    nameID: names.intern(baseName),
                    nameRange: base.coreByteRange(byteOffset: byteOffset)
                ))
            }
        }

        var implTypeNameID: NameID?
        var implTypeRange: CodeInsightCore.ByteRange?
        if kind == .rustImpl,
           let implementation = implementationNames(in: node),
           let typeName = implementation.type.text(
               in: bytes,
               byteOffset: byteOffset
           )
        {
            let traitName = implementation.trait.flatMap {
                $0.text(in: bytes, byteOffset: byteOffset)
            }
            if implementation.trait == nil || traitName != nil {
                let typeNameID = names.intern(typeName)
                implRelations.append(ImplRelation(
                    implFacetIndex: facetIndex,
                    traitNameID: traitName.map(names.intern),
                    traitNameRange: implementation.trait?.coreByteRange(
                        byteOffset: byteOffset
                    ),
                    typeNameID: typeNameID
                ))
                implTypeNameID = typeNameID
                implTypeRange = implementation.type.coreByteRange(
                    byteOffset: byteOffset
                )
            }
        }

        if isContainer(node: node, kind: kind) {
            containers.append(Container(
                owner: RustNodeKey(node, byteOffset: byteOffset),
                facetIndex: facetIndex,
                kind: kind,
                implementsTrait: kind == .rustImpl
                    && implementationNames(in: node)?.trait != nil
            ))
        }

        return RustDeclarationSite(
            facetIndex: facetIndex,
            initializerRange: initializer(in: node)?.coreByteRange(
                byteOffset: byteOffset
            ),
            implTypeNameID: implTypeNameID,
            implTypeRange: implTypeRange
        )
    }

    mutating func exit(_ node: Node, byteOffset: UInt32) {
        if containers.last?.owner == RustNodeKey(node, byteOffset: byteOffset) {
            containers.removeLast()
        }
    }

    /// The written modifier. Impl blocks, enum variants, trait members and
    /// the members of a trait impl have none of their own; a `macro_rules!`
    /// is public only under `#[macro_export]`.
    private func visibility(
        of node: Node,
        parent: Node?,
        kind: DeclarationKind,
        byteOffset: UInt32
    ) -> DeclarationVisibility? {
        if kind == .rustImpl || kind == .rustEnumVariant { return nil }
        if kind == .rustMacro {
            return isMacroExported(node, parent: parent, byteOffset: byteOffset) ? .public : .private
        }
        if kind != .rustField, let container = containers.last,
           container.kind == .rustTrait || container.implementsTrait
        {
            return nil
        }
        guard let modifier = node.directNamedChild(where: { $0.kind == "visibility_modifier" }),
              let text = modifier.text(in: bytes, byteOffset: byteOffset)
        else { return .private }
        let compact = text.filter { !$0.isWhitespace }
        if compact == "pub" { return .public }
        if compact == "pub(self)" { return .private }
        return .restricted
    }

    /// `#[proc_macro]` / `#[proc_macro_attribute]` name the function itself;
    /// `#[proc_macro_derive(Name, …)]` names `Name`.
    private func procMacroName(of node: Node, parent: Node?, byteOffset: UInt32) -> Node? {
        guard mentionsProcMacro else { return nil }
        for attribute in precedingAttributes(of: node, parent: parent) {
            guard let path = attribute.namedChildren.first(where: { $0.kind == "attribute" })?
                .namedChildren.first,
                let name = path.text(in: bytes, byteOffset: byteOffset)
            else { continue }
            switch name {
            case "proc_macro", "proc_macro_attribute":
                return nameChild(of: node)
            case "proc_macro_derive":
                return attribute.namedChildren.first(where: { $0.kind == "attribute" })?
                    .child(namedField: "arguments")?
                    .namedChildren.first(where: { $0.kind == "identifier" })
            default:
                continue
            }
        }
        return nil
    }

    private func precedingAttributes(of node: Node, parent: Node?) -> [Node] {
        guard let siblings = parent?.namedChildren,
              let index = siblings.firstIndex(where: { $0.byteRange == node.byteRange })
        else { return [] }
        var attributes: [Node] = []
        for sibling in siblings[..<index].reversed() {
            if sibling.kind == "line_comment" || sibling.kind == "block_comment" { continue }
            guard sibling.kind == "attribute_item" else { break }
            attributes.append(sibling)
        }
        return attributes
    }

    /// Attributes are the item's preceding siblings, not its children.
    private func isMacroExported(_ node: Node, parent: Node?, byteOffset: UInt32) -> Bool {
        guard let siblings = parent?.namedChildren,
              let index = siblings.firstIndex(where: { $0.byteRange == node.byteRange })
        else { return false }
        for sibling in siblings[..<index].reversed() {
            if sibling.kind == "line_comment" || sibling.kind == "block_comment" { continue }
            guard sibling.kind == "attribute_item" else { return false }
            if sibling.text(in: bytes, byteOffset: byteOffset)?.contains("macro_export") == true { return true }
        }
        return false
    }

    private func isMember(parent: Node?) -> Bool {
        guard parent?.kind == "declaration_list" else { return false }
        return containers.last?.kind == .rustImpl
            || containers.last?.kind == .rustTrait
    }

    private func parentFacetIndex(for kind: DeclarationKind) -> UInt32? {
        if kind == .rustField {
            return containers.last(where: { $0.kind == .rustStruct })?.facetIndex
        }
        return containers.last?.facetIndex
    }

    private func isContainer(node: Node, kind: DeclarationKind) -> Bool {
        switch kind {
        case .rustStruct, .rustEnum, .rustTrait, .rustImpl:
            return true
        case .rustMod:
            return node.namedChildren.contains { $0.kind == "declaration_list" }
        default:
            return false
        }
    }

    private func nameChild(of node: Node) -> Node? {
        directChild(of: node, kinds: ["identifier", "metavariable"])
    }

    private func directChild(of node: Node, kinds: Set<String>) -> Node? {
        node.directNamedChild { kinds.contains($0.kind) }
    }

    private func implementedTypeName(in node: Node) -> Node? {
        implementationCandidates(in: node).last.flatMap(typeName)
    }

    private func implementationNames(in node: Node) -> (trait: Node?, type: Node)? {
        let candidates = implementationCandidates(in: node)
        guard let type = candidates.last.flatMap(typeName) else { return nil }
        let trait = candidates.count > 1 ? candidates.first.flatMap(typeName) : nil
        return (trait, type)
    }

    private func implementationCandidates(in node: Node) -> [Node] {
        node.namedChildren.filter {
            $0.kind != "type_parameters"
                && $0.kind != "where_clause"
                && $0.kind != "declaration_list"
        }
    }

    private func typeName(in node: Node) -> Node? {
        switch node.kind {
        case "lifetime":
            return nil
        case "identifier", "type_identifier", "primitive_type":
            return node
        case "scoped_type_identifier":
            for child in node.namedChildren.reversed() {
                if let name = typeName(in: child) { return name }
            }
        default:
            for child in node.namedChildren {
                if let name = typeName(in: child) { return name }
            }
        }
        return nil
    }

    private func initializer(in node: Node) -> Node? {
        guard node.kind == "const_item" || node.kind == "static_item" else {
            return nil
        }

        var followsEquals = false
        for index in 0..<node.childCount {
            guard let child = node.child(at: index) else { continue }
            if child.kind == "=" {
                followsEquals = true
            } else if followsEquals && child.isNamed {
                return child
            }
        }
        return nil
    }

    private func fingerprints(
        for node: Node,
        kind: DeclarationKind,
        byteOffset: UInt32
    ) -> (signature: ContentID?, body: ContentID?) {
        guard kind == .rustFn || kind == .rustMethod else { return (nil, nil) }
        let declarationRange = node.coreByteRange(byteOffset: byteOffset)
        let bodyRange = node.directNamedChild { $0.kind == "block" }?
            .coreByteRange(byteOffset: byteOffset)
        let signatureRange = CodeInsightCore.ByteRange(
            lowerBound: declarationRange.lowerBound,
            upperBound: bodyRange?.lowerBound ?? declarationRange.upperBound
        )
        return (
            fingerprint(signatureRange),
            bodyRange.map(fingerprint)
        )
    }

    private func fingerprint(_ range: CodeInsightCore.ByteRange) -> ContentID {
        ContentID.sha256(of: Array(bytes[Int(range.lowerBound)..<Int(range.upperBound)]))
    }
}
