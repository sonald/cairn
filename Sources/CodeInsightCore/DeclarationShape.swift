/// Language-neutral shape of a declaration. Every place that groups, labels
/// or filters declarations reads it here instead of switching over
/// language-specific kinds.
public enum DeclarationShape: Sendable, CaseIterable {
    case function
    case `struct`
    case `enum`
    case `class`
    case typeAlias
    case trait
    case impl
    case module
    case macro
    case value

    public var family: DeclarationFamily {
        switch self {
        case .function: .function
        case .struct, .enum, .class, .typeAlias: .type
        case .trait: .trait
        case .impl, .module: .container
        case .macro: .function
        case .value: .value
        }
    }
}

public enum DeclarationFamily: Sendable {
    case function
    case type
    case trait
    case container
    case value
}

public extension DeclarationKind {
    var shape: DeclarationShape {
        switch self {
        case .rustFn, .rustMethod, .pythonFunction, .typescriptFunction, .goFunction, .goMethod, .swiftFunction: .function
        case .rustStruct, .goStruct, .swiftStruct: .struct
        case .rustEnum, .typescriptEnum, .swiftEnum: .enum
        case .pythonClass, .typescriptClass, .swiftClass: .class
        case .rustTypeAlias, .typescriptTypeAlias, .goType, .swiftTypeAlias: .typeAlias
        case .rustTrait, .typescriptInterface, .goInterface, .swiftProtocol: .trait
        case .rustImpl, .swiftExtension: .impl
        case .rustMod: .module
        case .rustMacro: .macro
        case .rustConst, .rustStatic, .rustField, .rustEnumVariant, .pythonVariable,
             .goConst, .goVar, .goField, .typescriptEnumMember, .swiftProperty, .swiftEnumCase: .value
        }
    }

    var language: LanguageID {
        switch self {
        case .rustFn, .rustStruct, .rustEnum, .rustTrait, .rustImpl, .rustMod,
             .rustConst, .rustStatic, .rustTypeAlias, .rustMethod, .rustField,
             .rustEnumVariant, .rustMacro:
            .rust
        case .pythonFunction, .pythonClass, .pythonVariable: .python
        case .typescriptFunction, .typescriptClass, .typescriptInterface,
             .typescriptTypeAlias, .typescriptEnum, .typescriptEnumMember: .typescript
        case .goFunction, .goMethod, .goStruct, .goInterface, .goType,
             .goConst, .goVar, .goField: .go
        case .swiftFunction, .swiftStruct, .swiftEnum, .swiftClass, .swiftProtocol,
             .swiftExtension, .swiftProperty, .swiftTypeAlias, .swiftEnumCase: .swift
        }
    }

    /// Separator between the names of a qualified declaration path.
    var qualifiedNameSeparator: String {
        language == .rust ? "::" : "."
    }
}
