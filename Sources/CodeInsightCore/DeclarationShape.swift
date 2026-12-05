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
        case .rustFn, .rustMethod, .pythonFunction, .typescriptFunction, .goFunction, .goMethod: .function
        case .rustStruct, .goStruct: .struct
        case .rustEnum, .typescriptEnum: .enum
        case .pythonClass, .typescriptClass: .class
        case .rustTypeAlias, .typescriptTypeAlias, .goType: .typeAlias
        case .rustTrait, .typescriptInterface, .goInterface: .trait
        case .rustImpl: .impl
        case .rustMod: .module
        case .rustMacro: .macro
        case .rustConst, .rustStatic, .rustField, .rustEnumVariant, .pythonVariable,
             .goConst, .goVar, .goField, .typescriptEnumMember: .value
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
        }
    }

    /// Separator between the names of a qualified declaration path.
    var qualifiedNameSeparator: String {
        language == .rust ? "::" : "."
    }
}
