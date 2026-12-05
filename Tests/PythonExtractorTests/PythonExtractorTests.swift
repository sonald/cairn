import CodeInsightCore
import TreeSitterKit
import CTreeSitterPython
import CodeInsightPythonExtractor
import Foundation
import Testing

@Test
func extractsBasicFunctionFacetAndScope() throws {
    let result = try extract(
        """
        def alpha(value):
            return value
        """
    )
    let alpha = try #require(facet(named: "alpha", in: result))

    #expect(alpha.kind == .pythonFunction)
    #expect(alpha.parentFacetIndex == nil)
    #expect(text(in: result.source, range: alpha.nameRange) == "alpha")
    #expect(result.index.symbols.contains {
        $0.kind == .pythonFunction && $0.nameID == alpha.nameID
    })
    #expect(result.index.bindings.contains {
        result.names.resolve($0.localNameID) == "value"
            && $0.kind == .param
    })
}

@Test
func extractsDecoratedAsyncNestedClassAndLambdaFieldwise() throws {
    let source = """
        @app.route("/")
        async def handler(data, limit=1) -> str:
            class Inner:
                def method(self, x):
                    cb = lambda y: y
                    return cb(x)
            return Inner
        """
    let result = try extract(source)
    let handler = try #require(facet(named: "handler", in: result))
    let inner = try #require(facet(named: "Inner", in: result))
    let method = try #require(facet(named: "method", in: result))

    #expect(result.index.symbols.filter {
        result.names.resolve($0.nameID) == "handler"
            && $0.kind == .pythonFunction
    }.count == 1)
    #expect(handler.kind == .pythonFunction)
    #expect(text(in: result.source, range: handler.range)?.hasPrefix("@app.route") == true)
    #expect(text(in: result.source, range: handler.range)?.contains("async def handler") == true)
    #expect(inner.kind == .pythonClass)
    #expect(inner.parentFacetIndex == handler.symbolGroupID.rawValue)
    #expect(method.kind == .pythonFunction)
    #expect(method.parentFacetIndex == inner.symbolGroupID.rawValue)
    #expect(result.index.bindings.contains {
        result.names.resolve($0.localNameID) == "data"
            && $0.kind == .param
    })
    #expect(result.index.bindings.contains {
        result.names.resolve($0.localNameID) == "limit"
            && $0.kind == .param
    })
    #expect(result.index.bindings.contains {
        result.names.resolve($0.localNameID) == "x"
            && $0.kind == .param
    })
    #expect(result.index.scopes.contains {
        $0.kind == .closure
            && $0.range.contains(bindingRange("y", in: result).lowerBound)
    })
    #expect(result.index.executableRegions.contains {
        $0.kind == .closure
    })
    #expect(result.index.bindings.contains {
        result.names.resolve($0.localNameID) == "cb"
            && $0.kind == .assignment
    })
}

@Test
func coversParameterDefaultMethodAndOuterLexicalParent() throws {
    let source = """
        class C:
            def method(self, value=1, *args, **kwargs):
                def nested():
                    return value
                return nested
        """
    let result = try extract(source)
    let c = try #require(facet(named: "C", in: result))
    let method = try #require(facet(named: "method", in: result))
    let nested = try #require(facet(named: "nested", in: result))
    let methodRegion = try #require(result.index.executableRegions.first {
        $0.associatedFacetIndex == method.symbolGroupID.rawValue
    })
    let nestedRegion = try #require(result.index.executableRegions.first {
        $0.associatedFacetIndex == nested.symbolGroupID.rawValue
    })
    let methodScope = try #require(result.index.scopes.first {
        $0.kind == .function
            && $0.range == methodRegion.range
    })
    let nestedScope = try #require(result.index.scopes.first {
        $0.kind == .function
            && $0.range == nestedRegion.range
    })

    #expect(c.kind == .pythonClass)
    #expect(method.kind == .pythonFunction)
    #expect(method.parentFacetIndex == c.symbolGroupID.rawValue)
    #expect(nested.parentFacetIndex == method.symbolGroupID.rawValue)
    #expect(methodRegion.kind == .method)
    #expect(nestedRegion.kind == .function)
    #expect(methodScope.parent?.rawValue == result.index.scopes.first {
        $0.kind == .module
    }?.id.rawValue)
    #expect(nestedScope.parent?.rawValue == methodScope.id.rawValue)
    #expect(result.index.bindings.contains {
        result.names.resolve($0.localNameID) == "self"
            && $0.kind == .param
    })
    #expect(result.index.bindings.contains {
        result.names.resolve($0.localNameID) == "value"
            && $0.kind == .param
    })
    #expect(result.index.bindings.contains {
        result.names.resolve($0.localNameID) == "args"
            && $0.kind == .param
    })
    #expect(result.index.bindings.contains {
        result.names.resolve($0.localNameID) == "kwargs"
            && $0.kind == .param
    })
}

@Test
func assignmentBindingActivatesAfterRHSAndShadowsInNestedScope() throws {
    let result = try extract(
        """
        def outer():
            x = use(x)
            def inner():
                x = x + 1
                return x
            return inner
        """
    )
    let bindings = result.index.bindings.filter {
        result.names.resolve($0.localNameID) == "x"
    }

    #expect(bindings.count == 2)
    #expect(bindings[0].declarationRange < bindings[1].declarationRange)
    #expect(bindings.allSatisfy { $0.kind == .assignment })
}

@Test
func recordsDirectMethodAndInnerComputedCalls() throws {
    let source = """
        def caller(obj):
            direct()
            obj.method(1, 2)
            (factory())()
        """
    let result = try extract(source)
    let names = result.index.calls.map { result.names.resolve($0.nameID) }
    let direct = try #require(result.index.calls.first {
        result.names.resolve($0.nameID) == "direct"
    })
    let method = try #require(result.index.calls.first {
        result.names.resolve($0.nameID) == "method"
    })
    let factory = try #require(result.index.calls.first {
        result.names.resolve($0.nameID) == "factory"
    })

    #expect(names == ["direct", "method", "factory"])
    #expect(direct.syntacticKind == .directCall)
    #expect(method.syntacticKind == .methodCall)
    #expect(factory.syntacticKind == .directCall)
    #expect(text(in: result.source, range: method.receiverRange) == "obj")
    #expect(method.argumentCount == 2)
    #expect(text(in: result.source, range: factory.range) == "factory()")
}

@Test
func importsAbsoluteRelativeAliasAndWildcardOnce() throws {
    let source = """
        import os
        import pkg.sub as alias
        from pkg import model
        from .models import Model as M
        from other import *
        """
    let result = try extract(source)
    let importSpecs = result.index.imports.map {
        (
            result.strings.resolve($0.moduleSpecifier),
            $0.importedName.map(result.names.resolve),
            $0.localName.map(result.names.resolve),
            $0.kind,
            $0.flags
        )
    }

    #expect(importSpecs.count == 5)
    #expect(importSpecs.map(\.0) == ["os", "pkg.sub", "pkg", ".models", "other"])
    #expect(importSpecs.contains {
        $0.0 == "os" && $0.1 == nil && $0.2 == "os"
    })
    #expect(importSpecs.contains {
        $0.0 == "pkg.sub" && $0.1 == nil && $0.2 == "alias"
    })
    #expect(importSpecs.contains {
        $0.0 == "pkg" && $0.1 == "model" && $0.2 == "model"
    })
    #expect(importSpecs.contains {
        $0.0 == ".models" && $0.1 == "Model" && $0.2 == "M"
    })
    #expect(importSpecs.contains {
        $0.0 == "other" && $0.3 == .namespace && $0.4.contains(.wildcard)
    })
}

@Test
func unicodeRangesExcludeStringsAndComments() throws {
    let source = """
        # alpha
        s = "name"
        α = 1
        alpha()
        """
    let result = try extract(source)
    let bytes = Array(source.utf8)
    let alpha = try #require(result.index.calls.first {
        result.names.resolve($0.nameID) == "alpha"
    })
    let binding = try #require(result.index.bindings.first {
        result.names.resolve($0.localNameID) == "α"
    })

    #expect(text(in: source, range: alpha.range) == "alpha()")
    #expect(text(in: source, range: binding.declarationRange) == "α")
    let alphaRanges = try PythonExtractor().identifierRanges(
        named: "alpha",
        in: bytes
    )
    #expect(alphaRanges == [alpha.nameRange])
}

@Test
func syntaxErrorKeepsPartialIndex() throws {
    let source = """
        def good():
            return 1
        def broken(
        """
    let result = try extract(source)
    let diagnostic = try extractWithDiagnostics(source)

    #expect(facet(named: "good", in: result) != nil)
    #expect(diagnostic.containsErrorNodes)
}

@Test
func twoExtractionsAreStableAndKeyIsPassthrough() throws {
    let source = "def f(x):\n    return x\n"
    let first = try extract(source)
    let second = try extract(source)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]

    #expect(
        try encoder.encode(first.index) == encoder.encode(second.index)
    )
    #expect(first.index.key == ContentIndexKey(
        contentID: ContentID.sha256(of: Array(source.utf8)),
        languageMode: LanguageMode(language: .python),
        grammarVersion: PythonExtractor.grammarVersion,
        extractorVersion: PythonExtractor.extractorVersion
    ))
}

@Test
func wrongModeAndVariantFail() throws {
    let extractor = PythonExtractor()
    var rejectedModes = 0
    for mode in [
        LanguageMode(language: .rust),
        LanguageMode(language: .python, variant: "bad"),
        LanguageMode(language: .typescript),
    ] {
        do {
            _ = try extractor.extractWithDiagnostics(
                bytes: Array("def f(): pass".utf8),
                key: ContentIndexKey(
                    contentID: ContentID.sha256(of: Array("def f(): pass".utf8)),
                    languageMode: mode,
                    grammarVersion: PythonExtractor.grammarVersion,
                    extractorVersion: PythonExtractor.extractorVersion
                ),
                interner: ExtractionInterners(
                    names: Interner<NameID>(),
                    strings: Interner<StringID>()
                )
            )
        } catch is CocoaError {
            rejectedModes += 1
        } catch {
            rejectedModes += 1
        }
    }
    #expect(rejectedModes == 3)
}

@Test
func basicPackageFixtureCoversFileExtractionAndPythonFeatures() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/basic_package", isDirectory: true)

    for relativePath in [
        "pyproject.toml",
        "sample/__init__.py",
        "sample/models.py",
        "sample/service.py",
        "main.py",
    ] {
        #expect(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent(relativePath).path
            ),
            "missing fixture file: \(relativePath)"
        )
    }

    let models = try extract(fileURL: root.appendingPathComponent("sample/models.py"))
    let service = try extract(fileURL: root.appendingPathComponent("sample/service.py"))
    let main = try extract(fileURL: root.appendingPathComponent("main.py"))
    let modelFacet = try #require(facet(named: "Model", in: models))

    #expect(models.index.symbols.count == 4)
    #expect(modelFacet.kind == .pythonClass)
    #expect(facet(named: "__init__", in: models)?.parentFacetIndex == modelFacet.symbolGroupID.rawValue)
    #expect(facet(named: "describe", in: models)?.parentFacetIndex == modelFacet.symbolGroupID.rawValue)
    #expect(facet(named: "create_model", in: models)?.kind == .pythonFunction)

    let serviceImports = service.index.imports.map {
        (
            service.strings.resolve($0.moduleSpecifier),
            $0.importedName.map(service.names.resolve),
            $0.localName.map(service.names.resolve)
        )
    }
    #expect(serviceImports.contains {
        $0.0 == ".models" && $0.1 == "Model" && $0.2 == "M"
    })
    #expect(serviceImports.contains {
        $0.0 == "sample.models" && $0.1 == "create_model" && $0.2 == "make"
    })
    #expect(service.index.calls.contains {
        service.names.resolve($0.nameID) == "make"
            && $0.syntacticKind == .directCall
    })
    #expect(service.index.calls.contains {
        service.names.resolve($0.nameID) == "append"
            && $0.syntacticKind == .methodCall
            && text(in: service.source, range: $0.receiverRange) == "self.local"
    })

    #expect(main.index.imports.count == 1)
    #expect(main.index.calls.contains {
        main.names.resolve($0.nameID) == "Svc"
            && $0.syntacticKind == .directCall
    })
    #expect(main.index.calls.contains {
        main.names.resolve($0.nameID) == "refresh"
            && $0.syntacticKind == .methodCall
    })
}


@Test
func visibilityFollowsUnderscoreConventionAndNesting() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/visibility", isDirectory: true)
    let result = try extract(fileURL: root.appendingPathComponent("main.py"))
    let dump = result.index.symbols.map {
        "\(result.names.resolve($0.nameID)) kind=\($0.kind) parent=\($0.parentFacetIndex?.description ?? "-") visibility=\($0.visibility.map { "\($0)" } ?? "-")"
    }.joined(separator: "\n") + "\n"
    let goldenURL = root.appendingPathComponent("dump.golden")
    if ProcessInfo.processInfo.environment["RECORD"] == "1" {
        try dump.write(to: goldenURL, atomically: true, encoding: .utf8)
    } else {
        #expect(dump == (try String(contentsOf: goldenURL, encoding: .utf8)))
    }
}

/// A literal `__all__` overrides the underscore convention for module-level
/// names; class members and dunders keep their own rule.
@Test
func literalDunderAllDecidesModuleLevelVisibility() throws {
    let result = try extract(
        """
        __all__ = ["run"]
        __all__ += ("Engine",)
        def run(): pass
        def helper(): pass
        class Engine:
            def stop(self): pass
        version = 1
        """
    )
    func visibility(_ name: String) -> DeclarationVisibility? {
        facet(named: name, in: result)?.visibility
    }
    #expect(visibility("run") == .public)
    #expect(visibility("Engine") == .public)
    #expect(visibility("helper") == .private)
    #expect(visibility("version") == .private)
    #expect(visibility("stop") == .public)
    #expect(visibility("__all__") == .public)

    // A computed `__all__` cannot be read: the underscore rule decides.
    let computed = try extract(
        """
        __all__ = list(names())
        def shown(): pass
        def _hidden(): pass
        """
    )
    #expect(facet(named: "shown", in: computed)?.visibility == .public)
    #expect(facet(named: "_hidden", in: computed)?.visibility == .private)
}

private struct ExtractionResult {
    let source: String
    let index: ContentIndex
    let names: Interner<NameID>
    let strings: Interner<StringID>
}

private func extractWithDiagnostics(
    _ source: String
) throws -> (index: ContentIndex, containsErrorNodes: Bool) {
    let bytes = Array(source.utf8)
    return try PythonExtractor().extractWithDiagnostics(
        bytes: bytes,
        key: ContentIndexKey(
            contentID: ContentID.sha256(of: bytes),
            languageMode: LanguageMode(language: .python),
            grammarVersion: PythonExtractor.grammarVersion,
            extractorVersion: PythonExtractor.extractorVersion
        ),
        interner: ExtractionInterners(
            names: Interner<NameID>(),
            strings: Interner<StringID>()
        )
    )
}

private func extract(_ source: String) throws -> ExtractionResult {
    let bytes = Array(source.utf8)
    let names = Interner<NameID>()
    let strings = Interner<StringID>()
    let key = ContentIndexKey(
        contentID: ContentID.sha256(of: bytes),
        languageMode: LanguageMode(language: .python),
        grammarVersion: PythonExtractor.grammarVersion,
        extractorVersion: PythonExtractor.extractorVersion
    )
    return ExtractionResult(
        source: source,
        index: try PythonExtractor().extract(
            bytes: bytes,
            key: key,
            interner: ExtractionInterners(
                names: names,
                strings: strings
            )
        ),
        names: names,
        strings: strings
    )
}

private func extract(fileURL: URL) throws -> ExtractionResult {
    try extract(String(contentsOf: fileURL, encoding: .utf8))
}

private func text(in source: String, range: CodeInsightCore.ByteRange?) -> String? {
    guard let range else { return nil }
    let bytes = Array(source.utf8)
    return String(
        bytes: bytes[Int(range.lowerBound)..<Int(range.upperBound)],
        encoding: .utf8
    )
}

private func facet(
    named name: String,
    in result: ExtractionResult
) -> DeclarationFacet? {
    result.index.symbols.first {
        result.names.resolve($0.nameID) == name
    }
}

private func bindingRange(
    _ name: String,
    in result: ExtractionResult
) -> CodeInsightCore.ByteRange {
    result.index.bindings.first {
        result.names.resolve($0.localNameID) == name
    }?.declarationRange
        ?? ByteRange(lowerBound: 0, upperBound: 0)
}

// MARK: P4 — typeRef extraction

private func pyLineRange(of needle: String, line number: Int, in source: String, occurrence: Int = 1) -> CodeInsightCore.ByteRange {
    let lines = source.components(separatedBy: "\n")
    var offset: UInt32 = 0
    for (index, line) in lines.enumerated() {
        if index + 1 == number {
            let lineBytes = Array(line.utf8)
            let needleBytes = Array(needle.utf8)
            var hits = 0
            for start in lineBytes.indices {
                if lineBytes[start...].starts(with: needleBytes) {
                    hits += 1
                    if hits == occurrence {
                        let lower = offset + UInt32(start)
                        return CodeInsightCore.ByteRange(lowerBound: lower, upperBound: lower + UInt32(needleBytes.count))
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
func pythonTypeRefStripsOptionalsAndContainers() throws {
    let source = """
        class Repository: pass

        def f(
            repo: Optional["Repository"],
            items: list[Repository],
            maybe: Repository | None,
        ): pass
        """
    let result = try extract(source)
    func binding(_ name: String) -> BindingRecord? {
        result.index.bindings.first { result.names.resolve($0.localNameID) == name }
    }
    // Optional["Repository"] unwraps the quotes and peels to Repository.
    #expect(binding("repo")?.typeRef
        == .named(pyLineRange(of: "Repository", line: 4, in: source)))
    // list[T] peels to the element.
    #expect(binding("items")?.typeRef
        == .named(pyLineRange(of: "Repository", line: 5, in: source)))
    // T | None keeps the informative member.
    #expect(binding("maybe")?.typeRef
        == .named(pyLineRange(of: "Repository", line: 6, in: source)))
}

@Test
func pythonSelfParameterMapsToEnclosingClass() throws {
    let source = """
        class Service:
            def work(self, count: int): pass
        """
    let result = try extract(source)
    let selfBinding = try #require(
        result.index.bindings.first { result.names.resolve($0.localNameID) == "self" }
    )
    #expect(selfBinding.typeRef
        == .selfType(pyLineRange(of: "Service", line: 1, in: source)))
}

@Test
func pythonPrimitiveAnnotationStaysPut() throws {
    let source = """
        def f(count: int, label: str): pass
        """
    let result = try extract(source)
    func typeRef(_ name: String) -> TypeRef? {
        result.index.bindings.first { result.names.resolve($0.localNameID) == name }?.typeRef
    }
    #expect(typeRef("count") == .primitive(pyLineRange(of: "int", line: 1, in: source)))
    #expect(typeRef("label") == .primitive(pyLineRange(of: "str", line: 1, in: source)))
}

/// R1.2: an annotated assignment — with or without a value — records its
/// type, including a class-body attribute declaration (`repo: Repository`).
@Test
func pythonAnnotatedAssignmentsCarryTypeRef() throws {
    let source = """
        class Holder:
            repo: Repository
            count: int = 0

        current: Optional[Holder] = None
        """
    let result = try extract(source)
    func typeRef(_ name: String) -> TypeRef? {
        result.index.bindings.first { result.names.resolve($0.localNameID) == name }?.typeRef
    }
    #expect(typeRef("repo") == .named(pyLineRange(of: "Repository", line: 2, in: source)))
    #expect(typeRef("count") == .primitive(pyLineRange(of: "int", line: 3, in: source)))
    #expect(typeRef("current") == .named(pyLineRange(of: "Holder", line: 5, in: source)))
}

/// Decorators run in the enclosing scope and an assignment target can hold
/// calls; a bare `*` or `/` separator is not a parameter.
@Test
func decoratorAndAssignmentTargetCallsAreRecordedAndSeparatorsAreNotParameters() throws {
    let source = """
        @register(make())
        def handler(a, /, b, *, c):
            obj.attr[index()] = 1
        """
    let result = try extract(source)
    func region(of call: String) -> ExecutableRegionKind? {
        result.index.calls.first { result.names.resolve($0.nameID) == call }
            .map { result.index.executableRegions[Int($0.regionID.rawValue)].kind }
    }
    #expect(region(of: "register") == .moduleInitializer)
    #expect(region(of: "make") == .moduleInitializer)
    #expect(region(of: "index") == .function)
    let parameters = result.index.bindings.filter { $0.kind == .param }
        .map { result.names.resolve($0.localNameID) }
    #expect(!parameters.contains("/"))
    #expect(!parameters.contains("*"))
    #expect(parameters == ["a", "b", "c"])
}
