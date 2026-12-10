import CodeInsightCore
import CodeInsightRustExtractor
import Foundation
import Testing
import TreeSitterKit
import CTreeSitterRust

@Test
func implementationNamesUseReceiverTypeInsteadOfLifetime() throws {
    let result = try extract("struct Synced; trait Lock {} impl<'a> Lock for &'a mut Synced { fn lock(self) {} }")
    let relation = try #require(result.index.implRelations.first)
    #expect(result.names.resolve(relation.typeNameID) == "Synced")
    #expect(relation.traitNameID.map(result.names.resolve) == "Lock")
    let implementation = try #require(result.index.symbols.first { $0.kind == .rustImpl })
    #expect(result.names.resolve(implementation.nameID) == "Synced")
}

@Test
func damagedRootPreservesConstantInitializerScope() throws {
    // Reduced from Codex's unified_exec.rs: the root itself is ERROR.
    let source = """
        const TIMEOUT: Duration = Duration::from_secs(30);
        fn output(item: &Value) -> Option<&str> {
        """
    let parser = try #require(Parser(language: tree_sitter_rust()))
    let tree = try #require(parser.parse(Array(source.utf8)))
    #expect(tree.rootNode.kind == "ERROR")
    let result = try extract(source)
    let region = try #require(result.index.executableRegions.first {
        $0.kind == .constantInitializer
    })
    let scope = try #require(result.index.scopes.first { $0.id == region.enclosingScopeID })
    #expect(scope.kind == .module)
    #expect(text(in: source, range: region.range) == "Duration::from_secs(30)")
    #expect(result.index.calls.contains { $0.regionID == region.id })
}

@Test
func languageExtractorExistentialMatchesRustExtractionContracts() throws {
    let source = "fn alpha() { alpha(); fn broken( { }"
    let bytes = Array(source.utf8)
    let key = ContentIndexKey(
        contentID: ContentID.sha256(of: bytes),
        languageMode: LanguageMode(language: .rust),
        grammarVersion: RustExtractorInfo.grammarVersion,
        extractorVersion: RustExtractorInfo.extractorVersion
    )
    let extractor: any LanguageExtractor = RustExtractor()

    #expect(extractor.language == .rust)
    #expect(extractor.grammarVersion == RustExtractorInfo.grammarVersion)
    #expect(extractor.extractorVersion == RustExtractorInfo.extractorVersion)

    let diagnosticNames = Interner<NameID>()
    let diagnosticStrings = Interner<StringID>()
    let diagnostic = try extractor.extractWithDiagnostics(
        bytes: bytes,
        key: key,
        interner: ExtractionInterners(
            names: diagnosticNames,
            strings: diagnosticStrings
        )
    )
    #expect(diagnostic.containsErrorNodes)
    #expect(diagnostic.index.key == key)

    let plainNames = Interner<NameID>()
    let plainStrings = Interner<StringID>()
    let plain = try extractor.extract(
        bytes: bytes,
        key: key,
        interner: ExtractionInterners(names: plainNames, strings: plainStrings)
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    #expect(try encoder.encode(plain) == encoder.encode(diagnostic.index))
    #expect(plainNames.values == diagnosticNames.values)
    #expect(plainStrings.values == diagnosticStrings.values)

    let ranges = try extractor.identifierRanges(
        named: "alpha",
        in: bytes,
        mode: key.languageMode
    )
    #expect(ranges.count == 2)
    #expect(try extractor.identifierRanges(
        named: "alpha",
        in: bytes,
        mode: LanguageMode(language: .rust, variant: "artificial-test-mode")
    ) == ranges)

    let foreignKey = ContentIndexKey(
        contentID: key.contentID,
        languageMode: LanguageMode(language: .python),
        grammarVersion: key.grammarVersion,
        extractorVersion: key.extractorVersion
    )
    do {
        _ = try extractor.extractWithDiagnostics(
            bytes: bytes,
            key: foreignKey,
            interner: ExtractionInterners(
                names: Interner<NameID>(),
                strings: Interner<StringID>()
            )
        )
        Issue.record("Rust extractor accepted a Python content key")
    } catch let error as CocoaError {
        #expect(error.code == .featureUnsupported)
        #expect((error as NSError).localizedFailureReason?.contains("python") == true)
    }
}

@Test
func preservesShadowedBindingsInSourceOrder() throws {
    let result = try extract("fn f() { let x = 1; let x = x + 1; }")
    let bindings = result.index.bindings.filter {
        result.names.resolve($0.localNameID) == "x"
    }

    #expect(bindings.count == 2)
    #expect(bindings[0].scopeID == bindings[1].scopeID)
    #expect(bindings[0].declarationRange < bindings[1].declarationRange)
    #expect(bindings.allSatisfy { $0.kind == .letBinding })
}

@Test
func bindsEveryIdentifierInDestructuredPatterns() throws {
    let source = """
        struct Pair { left: i32, right: i32 }
        fn f((a, b): (i32, i32), pair: Pair) {
            let Pair { left: x, right } = pair;
        }
        """
    let result = try extract(source)
    let bindings = result.index.bindings.map {
        (result.names.resolve($0.localNameID), $0.kind)
    }

    #expect(bindings.map(\.0) == ["a", "b", "pair", "x", "right"])
    #expect(bindings.prefix(3).allSatisfy { $0.1 == .param })
    #expect(bindings.suffix(2).allSatisfy { $0.1 == .letBinding })
}

@Test
func extractsClosureParametersAndRegion() throws {
    let result = try extract("fn f() { let add = |a, b| a + b; }")
    let closureScope = try #require(result.index.scopes.first {
        $0.kind == .closure
    })
    let parameters = result.index.bindings.filter {
        $0.scopeID == closureScope.id && $0.kind == .param
    }.map { result.names.resolve($0.localNameID) }

    #expect(parameters == ["a", "b"])
    #expect(result.index.executableRegions.contains {
        $0.kind == .closure && $0.enclosingScopeID == closureScope.id
    })
}

@Test
func nestsInlineModuleScopesAndFacets() throws {
    let result = try extract("mod a { mod b { fn c() {} } }")
    let moduleScopes = result.index.scopes.filter { $0.kind == .module }
    let a = try #require(facetIndex(named: "a", in: result))
    let b = try #require(facetIndex(named: "b", in: result))
    let c = try #require(facetIndex(named: "c", in: result))

    #expect(moduleScopes.count == 3)
    #expect(moduleScopes[0].parent == nil)
    #expect(moduleScopes[1].parent == moduleScopes[0].id)
    #expect(moduleScopes[2].parent == moduleScopes[1].id)
    #expect(result.index.symbols[b].parentFacetIndex == UInt32(a))
    #expect(result.index.symbols[c].parentFacetIndex == UInt32(b))
}

@Test
func associatesImplMethodFacetAndRegion() throws {
    let result = try extract("struct Foo; impl Foo { fn bar(&self) {} }")
    let implIndex = try #require(result.index.symbols.firstIndex {
        $0.kind == .rustImpl
    })
    let methodIndex = try #require(facetIndex(named: "bar", in: result))
    let methodRegion = try #require(result.index.executableRegions.first {
        $0.kind == .method
    })

    #expect(result.index.symbols[methodIndex].kind == .rustMethod)
    #expect(result.index.symbols[methodIndex].parentFacetIndex == UInt32(implIndex))
    #expect(methodRegion.associatedFacetIndex == UInt32(methodIndex))
    #expect(result.index.bindings.contains {
        result.names.resolve($0.localNameID) == "self" && $0.kind == .param
    })
}

@Test
func extractsReceiverTypeHintsWithoutGuessingGenericsOrTraitObjects() throws {
    let source = """
        trait Close { fn close(&self); }
        struct A;
        impl A {
            fn new() -> Self { A }
            fn f<T>(
                &self,
                direct: A,
                shared: &A,
                mutable: &mut A,
                generic: T,
                object: &dyn Close,
                boxed: Box<dyn Close>
            ) {
                let annotated: A = A;
                let constructed = A::new();
                let literal = A {};
            }
        }
        """
    let result = try extract(source)
    func hint(_ bindingName: String) -> (String, UnresolvedSymbolHintKind)? {
        result.index.bindings.lazy.compactMap { binding in
            guard result.names.resolve(binding.localNameID) == bindingName,
                  let hint = binding.targetHint
            else { return nil }
            return (result.names.resolve(hint.nameID), hint.hintKind)
        }.first
    }

    #expect(hint("self")?.0 == "A")
    #expect(hint("self")?.1 == .unqualified)
    for name in ["direct", "shared", "mutable", "annotated"] {
        #expect(hint(name)?.0 == "A")
        #expect(hint(name)?.1 == .unqualified)
    }
    for name in ["constructed", "literal"] {
        #expect(hint(name)?.0 == "A")
        #expect(hint(name)?.1 == .member)
    }
    for name in ["generic", "object", "boxed"] {
        #expect(hint(name) == nil)
    }
}

@Test
func extractsImplRelationsWithGenericScopedAndInherentTypes() throws {
    let source = """
        struct Plain;
        struct Bar<T>(T);
        impl Trait for Plain {}
        impl<T> crate::traits::Trait<T> for crate::types::Bar<T> {}
        impl Plain {}
        """
    let result = try extract(source)

    #expect(result.index.implRelations.count == 3)
    #expect(result.index.implRelations.map {
        $0.traitNameID.map(result.names.resolve)
    } == ["Trait", "Trait", nil])
    #expect(result.index.implRelations.map {
        result.names.resolve($0.typeNameID)
    } == ["Plain", "Bar", "Plain"])
    #expect(result.index.implRelations.map {
        text(in: source, range: $0.traitNameRange)
    } == ["Trait", "Trait", nil])
    #expect(result.index.implRelations.allSatisfy { relation in
        result.index.symbols.indices.contains(Int(relation.implFacetIndex))
            && result.index.symbols[Int(relation.implFacetIndex)].kind == .rustImpl
    })
}

@Test
func bindsMatchPatternsInArmScope() throws {
    let result = try extract(
        "fn f(v: Option<i32>) { match v { Some(x) => x, None => 0 } }"
    )
    let binding = try #require(result.index.bindings.first {
        result.names.resolve($0.localNameID) == "x"
    })
    let scope = try #require(result.index.scopes.first {
        $0.id == binding.scopeID
    })

    #expect(binding.kind == .patternBinding)
    #expect(scope.kind == .matchArm)
}

@Test
func associatesStructFieldsWithStructFacet() throws {
    let result = try extract("struct Foo { value: i32 }")
    let structIndex = try #require(facetIndex(named: "Foo", in: result))
    let fieldIndex = try #require(facetIndex(named: "value", in: result))

    #expect(result.index.symbols[fieldIndex].kind == .rustField)
    #expect(result.index.symbols[fieldIndex].parentFacetIndex == UInt32(structIndex))
}

@Test
func syntaxErrorsStillYieldParsedDeclarations() throws {
    let result = try extract("fn good() {} fn broken( {")

    #expect(facetIndex(named: "good", in: result) != nil)
}

@Test
func skipsMacroDefinitionAndInvocationSubtrees() throws {
    let source = """
        macro_rules! make { ($name:ident) => { fn generated() {} }; }
        #[derive(Debug)] struct Visible;
        fn f() {
            println!("{}", { let hidden = 1; hidden });
            let visible = 1;
        }
        """
    let result = try extract(source)
    let names = result.index.bindings.map {
        result.names.resolve($0.localNameID)
    }
    let macroCall = try #require(result.index.calls.first)

    #expect(names == ["visible"])
    #expect(facetIndex(named: "generated", in: result) == nil)
    #expect(result.index.calls.count == 1)
    #expect(macroCall.syntacticKind == .macroInvocation)
    #expect(result.names.resolve(macroCall.nameID) == "println")
    #expect(text(in: source, range: macroCall.nameRange) == "println")
    #expect(text(in: source, range: macroCall.range)?.hasPrefix("println!(") == true)
}

/// A proc-macro function keeps its function facet and also declares the
/// macro it exports.
@Test
func procMacroFunctionsAlsoDeclareTheirMacro() throws {
    let result = try extract(
        """
        #[proc_macro]
        pub fn make(input: TokenStream) -> TokenStream { input }
        #[proc_macro_derive(Builder, attributes(builder))]
        pub fn derive_builder(input: TokenStream) -> TokenStream { input }
        /// Docs.
        #[proc_macro_attribute]
        pub fn route(attr: TokenStream, item: TokenStream) -> TokenStream { item }
        pub fn plain() {}
        #[proc_macro_derive(Farther)]
        #[proc_macro]
        pub fn nearest(input: TokenStream) -> TokenStream { input }
        """
    )
    let macros = result.index.symbols.filter { $0.kind == .rustMacro }
        .map { result.names.resolve($0.nameID) }
    #expect(macros == ["make", "Builder", "route", "nearest"])
    #expect(result.index.symbols.filter { $0.kind == .rustFn }.count == 5)
}

/// Existing behaviour, kept so cached entries stay valid: of a braced item
/// macro's body only the items are entered, so the attribute beside a lifted
/// function is not seen.
@Test
func procMacroLiftedOutOfAnItemMacroDeclaresNoMacro() throws {
    let result = try extract(
        """
        wrap! {
            #[proc_macro]
            pub fn lifted(input: TokenStream) -> TokenStream { input }
        }
        """
    )
    #expect(result.index.symbols.map { result.names.resolve($0.nameID) } == ["lifted"])
    #expect(result.index.symbols.map(\.kind) == [.rustFn])
}

/// `#[macro_export]` is a preceding sibling; comments and other attributes may
/// sit in between, anything else ends the run, and so does the enclosing block.
@Test
func macroRulesAreInTheCrateRootOnlyWhenExported() throws {
    let result = try extract(
        """
        #[macro_export]
        // Why it is exported.
        #[doc(hidden)]
        macro_rules! exported { () => {}; }
        #[macro_export]
        fn between() {}
        macro_rules! local { () => {}; }
        mod dangling { #[macro_export] }
        mod other { macro_rules! inner { () => {}; } }
        """
    )
    let macros = result.index.symbols.filter { $0.kind == .rustMacro }
    #expect(macros.map { result.names.resolve($0.nameID) } == ["exported", "local", "inner"])
    #expect(macros.map(\.visibility) == [.public, .private, .private])
}

/// Listing the parent's children for every function made this take minutes
/// (the reading self-test's 1,000 functions with 79 comment lines each never
/// finished indexing).
@Test(.timeLimit(.minutes(1)))
func functionsAmongManySiblingsDoNotRescanThem() throws {
    let source = (0..<400).map { index in
        "fn f\(index)() {}\n" + String(repeating: "// padding\n", count: 80)
    }.joined()
    #expect(try extract(source).index.symbols.filter { $0.kind == .rustFn }.count == 400)
}

@Test
func extractsBracedMacroItemsAtOriginalByteRanges() throws {
    let source = """
        fn before() {}
        cfg_rt! {
            /// Wrapped API.
            #[inline]
            use dep::Thing;
            pub fn wrapped(value: i32) { helper(value); }
            pub struct JoinHandle;
            impl JoinHandle { pub fn abort(&self) {} }
            cfg_io! { fn inner() {} }
        }
        """
    let result = try extract(source)
    let wrappedIndex = try #require(facetIndex(named: "wrapped", in: result))
    let wrapped = result.index.symbols[wrappedIndex]
    let wrappedScope = try #require(result.index.scopes.first {
        $0.kind == .function && $0.range.contains(wrapped.nameRange.lowerBound)
    })
    let valueBinding = try #require(result.index.bindings.first {
        result.names.resolve($0.localNameID) == "value"
    })
    let helperCall = try #require(result.index.calls.first {
        result.names.resolve($0.nameID) == "helper"
    })
    let importBinding = try #require(result.index.imports.first)
    let expectedOffset = try #require(source.range(of: "wrapped")).lowerBound
    let expectedByteOffset = source.utf8.distance(
        from: source.utf8.startIndex,
        to: expectedOffset
    )

    #expect(text(in: source, range: wrapped.nameRange) == "wrapped")
    #expect(wrapped.nameRange.lowerBound == UInt32(expectedByteOffset))
    #expect(text(in: source, range: wrappedScope.range) ==
        "pub fn wrapped(value: i32) { helper(value); }")
    #expect(text(in: source, range: valueBinding.declarationRange) == "value")
    #expect(text(in: source, range: helperCall.range) == "helper(value)")
    #expect(text(in: source, range: importBinding.range) == "dep::Thing")
    #expect(facetIndex(named: "JoinHandle", in: result) != nil)
    #expect(facetIndex(named: "abort", in: result) != nil)
    #expect(facetIndex(named: "inner", in: result) != nil)
}

@Test
func reparsesOnlyItemShapedMacroBodiesAndKeepsTheMacroCall() throws {
    let source = """
        fn outer(x: i32) {
            cfg_local! { fn local_item() {} }
            println!("{}", x);
            let _ = vec![1];
            identity! { x };
        }
        """
    let result = try extract(source)
    let callNames = result.index.calls.map {
        result.names.resolve($0.nameID)
    }

    #expect(facetIndex(named: "local_item", in: result) != nil)
    #expect(callNames == ["cfg_local", "println", "vec", "identity"])
    #expect(result.index.calls.allSatisfy {
        $0.syntacticKind == .macroInvocation
    })
}

@Test
func limitsNestedMacroItemReparsingToThreeBodies() throws {
    let source = """
        outer! {
            middle! {
                inner! {
                    fn at_limit() {}
                    too_deep! { fn excluded() {} }
                }
            }
        }
        """
    let result = try extract(source)

    #expect(facetIndex(named: "at_limit", in: result) != nil)
    #expect(facetIndex(named: "excluded", in: result) == nil)
}

@Test
func extractsAliasedUseAndExternCrate() throws {
    let result = try extract(
        "use std::io::Read as R; extern crate serde as s;"
    )
    let useBinding = try #require(result.index.imports.first)
    let externBinding = try #require(result.index.imports.last)

    #expect(result.strings.resolve(useBinding.moduleSpecifier) == "std::io::Read")
    #expect(useBinding.importedName.map(result.names.resolve) == "Read")
    #expect(useBinding.localName.map(result.names.resolve) == "R")
    #expect(useBinding.kind == .named)
    #expect(result.strings.resolve(externBinding.moduleSpecifier) == "serde")
    #expect(externBinding.importedName.map(result.names.resolve) == "serde")
    #expect(externBinding.localName.map(result.names.resolve) == "s")
    #expect(externBinding.kind == .module)
}

@Test
func expandsGroupedNestedAndSelfImports() throws {
    let result = try extract(
        "use a::{b, c as d, e::{f, g}, h::{self}};"
    )
    let imports = result.index.imports.map {
        (
            result.strings.resolve($0.moduleSpecifier),
            $0.importedName.map(result.names.resolve),
            $0.localName.map(result.names.resolve)
        )
    }

    #expect(imports.count == 5)
    #expect(imports.map(\.0) == ["a::b", "a::c", "a::e::f", "a::e::g", "a::h"])
    #expect(imports.map(\.1) == ["b", "c", "f", "g", "h"])
    #expect(imports.map(\.2) == ["b", "d", "f", "g", "h"])
}

@Test
func extractsGlobWithoutNames() throws {
    let result = try extract("use a::*;")
    let binding = try #require(result.index.imports.first)

    #expect(result.index.imports.count == 1)
    #expect(result.strings.resolve(binding.moduleSpecifier) == "a")
    #expect(binding.flags.contains(.wildcard))
    #expect(binding.importedName == nil)
    #expect(binding.localName == nil)
}

@Test
func linksPublicUseToExport() throws {
    let result = try extract("pub use a::b as c;")
    let binding = try #require(result.index.imports.first)
    let export = try #require(result.index.exports.first)

    #expect(binding.flags.contains(.reexport))
    #expect(result.names.resolve(export.exportedName) == "c")
    #expect(export.sourceBindingIndex == 0)
}

@Test
func assignsUseInFunctionBodyToFunctionScope() throws {
    let result = try extract("fn f() { use a::b; }")
    let binding = try #require(result.index.imports.first)
    let scope = try #require(result.index.scopes.first { $0.id == binding.scopeID })

    #expect(scope.kind == .function)
}

@Test
func extractsQualifiedAndMethodCalls() throws {
    let source = "fn f(x: X) { a::b::c(); x.foo(1, 2); }"
    let result = try extract(source)
    let qualified = try #require(result.index.calls.first)
    let method = try #require(result.index.calls.last)

    #expect(result.names.resolve(qualified.nameID) == "c")
    #expect(qualified.syntacticKind == .qualifiedCall)
    #expect(text(in: source, range: qualified.nameRange) == "c")
    #expect(text(in: source, range: qualified.range) == "a::b::c()")
    #expect(text(in: source, range: qualified.qualifierRange) == "a::b")
    #expect(result.names.resolve(method.nameID) == "foo")
    #expect(method.syntacticKind == .methodCall)
    #expect(text(in: source, range: method.nameRange) == "foo")
    #expect(text(in: source, range: method.range) == "x.foo(1, 2)")
    #expect(text(in: source, range: method.receiverRange) == "x")
    #expect(method.argumentCount == 2)
}

@Test
func stripsTurbofishBeforeClassifyingCalls() throws {
    let source = "fn caller() { f::<T>(); Vec::<u8>::new(); }"
    let result = try extract(source)
    let direct = try #require(result.index.calls.first)
    let qualified = try #require(result.index.calls.last)

    #expect(result.index.calls.count == 2)
    #expect(result.names.resolve(direct.nameID) == "f")
    #expect(direct.syntacticKind == .directCall)
    #expect(text(in: source, range: direct.nameRange) == "f")
    #expect(text(in: source, range: direct.range) == "f::<T>()")
    #expect(result.names.resolve(qualified.nameID) == "new")
    #expect(qualified.syntacticKind == .qualifiedCall)
    #expect(text(in: source, range: qualified.nameRange) == "new")
    #expect(text(in: source, range: qualified.range) == "Vec::<u8>::new()")
}

@Test
func assignsCallsToInnermostExecutableRegion() throws {
    let source = """
        fn outer() { direct(); let closure = || nested(); }
        const C: i32 = initialize();
        """
    let result = try extract(source)

    for (name, kind) in [
        ("direct", ExecutableRegionKind.function),
        ("nested", .closure),
        ("initialize", .constantInitializer),
    ] {
        let call = try #require(result.index.calls.first {
            result.names.resolve($0.nameID) == name
        })
        let region = try #require(result.index.executableRegions.first {
            $0.id == call.regionID
        })
        #expect(region.kind == kind)
    }
}

@Test
func syntaxErrorsPreserveEarlierCallsAndImports() throws {
    let result = try extract("use a::b; fn good() { c(); } fn broken( {")

    #expect(result.index.imports.count == 1)
    #expect(result.index.calls.count == 1)
}

@Test
func createsControlFlowPatternScopes() throws {
    let source = """
        fn f(values: Vec<Option<i32>>) {
            if let Some(x) = values.first() { let _ = x; }
            while let Some(y) = values.first() { break; }
            for z in values { let _ = z; }
        }
        """
    let result = try extract(source)

    for name in ["x", "y", "z"] {
        let binding = try #require(result.index.bindings.first {
            result.names.resolve($0.localNameID) == name
        })
        let scope = try #require(result.index.scopes.first {
            $0.id == binding.scopeID
        })
        #expect(binding.kind == .patternBinding)
        #expect(scope.kind == .block)
    }
}

@Test
func coversRequiredDeclarationKindsAndConstantRegions() throws {
    let source = """
        enum E { A }
        trait T { fn required(&self); }
        const C: i32 = 1;
        static S: i32 = 2;
        mod m;
        type Alias = i32;
        fn top(value: i32) {}
        """
    let result = try extract(source)
    let kinds = result.index.symbols.map(\.kind)
    let traitIndex = try #require(facetIndex(named: "T", in: result))
    let requiredIndex = try #require(facetIndex(named: "required", in: result))

    #expect(kinds.contains(.rustEnum))
    #expect(kinds.contains(.rustTrait))
    #expect(kinds.contains(.rustMethod))
    #expect(kinds.contains(.rustConst))
    #expect(kinds.contains(.rustStatic))
    #expect(kinds.contains(.rustMod))
    #expect(kinds.contains(.rustTypeAlias))
    #expect(kinds.contains(.rustFn))
    #expect(result.index.symbols[requiredIndex].parentFacetIndex == UInt32(traitIndex))
    #expect(result.index.executableRegions.filter {
        $0.kind == .constantInitializer
    }.count == 2)
    #expect(result.index.bindings.contains {
        result.names.resolve($0.localNameID) == "value" && $0.kind == .param
    })
}

@Test
func extractsEmptyRustContent() throws {
    let index = try extract("").index

    #expect(index.bindings.isEmpty)
    #expect(index.executableRegions.isEmpty)
    #expect(index.symbols.isEmpty)
    #expect(index.implRelations.isEmpty)
    #expect(index.calls.isEmpty)
    #expect(index.imports.isEmpty)
    #expect(index.exports.isEmpty)
}

private struct ExtractionResult {
    let index: ContentIndex
    let names: Interner<NameID>
    let strings: Interner<StringID>
}

private func extract(_ source: String) throws -> ExtractionResult {
    let bytes = Array(source.utf8)
    let names = Interner<NameID>()
    let strings = Interner<StringID>()
    let interner = ExtractionInterners(
        names: names,
        strings: strings
    )
    let key = ContentIndexKey(
        contentID: ContentID.sha256(of: bytes),
        languageMode: LanguageMode(language: .rust),
        grammarVersion: RustExtractorInfo.grammarVersion,
        extractorVersion: RustExtractorInfo.extractorVersion
    )
    return ExtractionResult(
        index: try RustExtractor().extract(
            bytes: bytes,
            key: key,
            interner: interner
        ),
        names: names,
        strings: strings
    )
}

private func text(in source: String, range: CodeInsightCore.ByteRange?) -> String? {
    guard let range else { return nil }
    let bytes = Array(source.utf8)
    return String(
        bytes: bytes[Int(range.lowerBound)..<Int(range.upperBound)],
        encoding: .utf8
    )
}

private func facetIndex(
    named name: String,
    in result: ExtractionResult
) -> Int? {
    result.index.symbols.firstIndex {
        result.names.resolve($0.nameID) == name
    }
}

// MARK: P1 — typeRef extraction (R1.4 stripping table)

/// Byte range of the `occurrence`-th instance of `needle` on a 1-based line.
private func lineRange(
    of needle: String, line number: Int, in source: String, occurrence: Int = 1
) -> CodeInsightCore.ByteRange {
    let lines = source.components(separatedBy: "\n")
    let needleBytes = Array(needle.utf8)
    var offset: UInt32 = 0
    for (index, line) in lines.enumerated() {
        if index + 1 == number {
            let lineBytes = Array(line.utf8)
            var hits = 0
            for start in lineBytes.indices {
                if lineBytes[start...].starts(with: needleBytes) {
                    hits += 1
                    if hits == occurrence {
                        let lower = offset + UInt32(start)
                        return ByteRange(
                            lowerBound: lower,
                            upperBound: lower + UInt32(needleBytes.count)
                        )
                    }
                }
            }
            preconditionFailure("missing \(needle) on line \(number)")
        }
        offset += UInt32(line.utf8.count + 1)
    }
    preconditionFailure("no line \(number)")
}

@Test
func rustTypeRefStripsReferencesAndSmartPointers() throws {
    let source = """
        struct S;
        mod a { pub struct S; }
        fn f(
            ps: &S,
            w: &mut Box<S>,
            d: Option<Arc<a::S>>,
        ) {
            let _ = (ps, w, d);
        }
        """
    let result = try extract(source)
    let bindings = result.index.bindings

    let ps = try #require(bindings.first { result.names.resolve($0.localNameID) == "ps" })
    let w = try #require(bindings.first { result.names.resolve($0.localNameID) == "w" })
    let d = try #require(bindings.first { result.names.resolve($0.localNameID) == "d" })

    // Wrappers reduce to the head name `S` at its spelled range; the path
    // `a::S` peels to its last segment.
    #expect(ps.typeRef == .named(lineRange(of: "S", line: 4, in: source)))
    #expect(w.typeRef == .named(lineRange(of: "S", line: 5, in: source)))
    #expect(d.typeRef == .named(lineRange(of: "S", line: 6, in: source)))
}

@Test
func rustTypeRefMarksPrimitivesAndGenerics() throws {
    let source = """
        fn read(r: u32) {
            let _ = r;
        }
        fn bounded<T: Read>(t: T) {
            let _ = t;
        }
        fn multi<A, B>(m: A) where A: B {
            let _ = m;
        }
        fn free<G>(g: G) {
            let _ = g;
        }
        """
    let result = try extract(source)

    let r = try #require(result.index.bindings.first { result.names.resolve($0.localNameID) == "r" })
    #expect(r.typeRef == .primitive(lineRange(of: "u32", line: 1, in: source)))

    let t = try #require(result.index.bindings.first { result.names.resolve($0.localNameID) == "t" })
    #expect(t.typeRef == .genericBound(
        parameter: lineRange(of: "T", line: 4, in: source, occurrence: 2),
        bound: lineRange(of: "Read", line: 4, in: source)
    ))

    // `where A: B` is a single constraint for A.
    let m = try #require(result.index.bindings.first { result.names.resolve($0.localNameID) == "m" })
    #expect(m.typeRef == .genericBound(
        parameter: lineRange(of: "A", line: 7, in: source, occurrence: 2),
        bound: lineRange(of: "B", line: 7, in: source, occurrence: 2)
    ))

    // Unbounded generic parameters stay put.
    let g = try #require(result.index.bindings.first { result.names.resolve($0.localNameID) == "g" })
    #expect(g.typeRef == .genericUnbounded(
        parameter: lineRange(of: "G", line: 10, in: source, occurrence: 2)
    ))
}

@Test
func rustSelfParameterTypeRefPointsAtImplType() throws {
    let source = """
        struct S;
        trait Tr { }
        impl Tr for S {
            fn f(&self) { }
        }
        """
    let result = try extract(source)
    let selfBinding = try #require(
        result.index.bindings.first { result.names.resolve($0.localNameID) == "self" }
    )
    // `impl Tr for S` — the receiver's type is `S`, not the trait.
    #expect(selfBinding.typeRef == .selfType(lineRange(of: "S", line: 3, in: source)))
}

@Test
func rustFieldFacetCarriesTypeRef() throws {
    let source = """
        struct Inner;
        struct Outer {
            pub inner: Inner,
            count: u32,
        }
        """
    let result = try extract(source)
    let facets = result.index.symbols
    let inner = try #require(facets.first { result.names.resolve($0.nameID) == "inner" })
    let count = try #require(facets.first { result.names.resolve($0.nameID) == "count" })

    #expect(inner.kind == .rustField)
    #expect(inner.typeRef == .named(lineRange(of: "Inner", line: 3, in: source)))
    #expect(count.typeRef == .primitive(lineRange(of: "u32", line: 4, in: source)))
}

/// `mut x: T` binds `x`; a body-less trait method's parameters bind nowhere.
@Test
func mutParametersBindAndSignatureParametersDoNot() throws {
    let result = try extract("""
        trait Shape { fn scale(&self, factor: f64); }
        struct A;
        fn f(mut x: A, y: i32) {}
        """)
    let parameters = result.index.bindings.filter { $0.kind == .param }
        .map { result.names.resolve($0.localNameID) }
    #expect(parameters.contains("x"))
    #expect(!parameters.contains("self"))
    #expect(!parameters.contains("factor"))
    let x = try #require(result.index.bindings.first { result.names.resolve($0.localNameID) == "x" })
    #expect(x.targetHint.map { result.names.resolve($0.nameID) } == "A")
}
