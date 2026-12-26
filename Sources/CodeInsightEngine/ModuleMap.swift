import CodeInsightCore
import Foundation

public struct ModuleMap: Sendable {
    /// Rust: the files each file's `mod name;` items declare.
    public private(set) var moduleChildren: [PathID: [NameID: PathID]] = [:]

    private let language: LanguageID
    /// The unit's files and their paths below its root.
    private let pathsByID: [PathID: String]
    private let filesByPath: [String: PathID]
    /// Rust: the file that declares each file, and the name it declares it by.
    private var parentModules: [PathID: (file: PathID, name: NameID)] = [:]
    private var crateRoots: Set<PathID> = []
    /// Python: the files of each dotted module name.
    private var pythonModules: [String: [PathID]] = [:]
    private var go: GoPackages?

    /// `goModules` maps each `go.mod` directory, relative to the unit root
    /// (`.` for the root), to the module path it declares.
    init(
        files: [FileOccurrence],
        language: LanguageID,
        indexes: [ContentIndexKey: ContentIndex],
        bytes: (ContentID) throws -> [UInt8]?,
        names: Interner<NameID>,
        paths: Interner<PathID>,
        projectRoot: String,
        goModules: [String: String] = [:]
    ) throws {
        self.language = language
        let prefix = projectRoot == "." || projectRoot.isEmpty ? "" : projectRoot + "/"
        let located = files.map { file in
            let path = paths.resolve(file.pathID)
            return (file: file, path: path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path)
        }
        pathsByID = Dictionary(uniqueKeysWithValues: located.map { ($0.file.pathID, $0.path) })
        filesByPath = Dictionary(located.map { ($0.path, $0.file.pathID) }, uniquingKeysWith: { $1 })
        switch language {
        case .rust:
            try mapRustModules(located, indexes: indexes, bytes: bytes, names: names)
        case .python:
            for (path, file) in filesByPath where path.hasSuffix(".py") {
                let path = Self.belowSource(path)
                let module = path.dropLast((path.hasSuffix("/__init__.py") ? "/__init__.py" : ".py").count)
                    .split(separator: "/").joined(separator: ".")
                if !module.isEmpty { pythonModules[module, default: []].append(file) }
            }
        case .go:
            go = GoPackages(files: try located.map {
                ($0.file.pathID, $0.path, try bytes($0.file.contentID).flatMap(Self.goPackageClause))
            }, modules: goModules)
        case .typescript, .swift, .javascript:
            break
        }
    }

    /// Python sources may sit in `src/`, which no module name spells.
    private static func belowSource(_ path: String) -> String {
        path.hasPrefix("src/") ? String(path.dropFirst("src/".count)) : path
    }

    /// Go: the files of the package an import path names, its test files
    /// left out; nil when no module of the unit holds such a package (the
    /// standard library, other modules), which leaves the import to Exact.
    func goPackageFiles(importPath: String) -> [PathID]? {
        go?.importable[importPath]
    }

    /// Go: the files of `file`'s own package (its directory and package
    /// clause, so an external `_test` package is another), the file included.
    func goPackageFiles(containing file: PathID) -> [PathID] {
        go.flatMap { go in go.packageKeyByFile[file].flatMap { go.filesByPackage[$0] } } ?? [file]
    }

    /// The `module` directive of a `go.mod`.
    static func goModulePath(inGoMod bytes: [UInt8]) -> String? {
        for line in String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline) {
            var line = Substring(line)
            if let comment = line.range(of: "//") { line = line[..<comment.lowerBound] }
            let words = line.split(whereSeparator: \.isWhitespace)
            guard words.count == 2, words[0] == "module" else { continue }
            let path = words[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"`"))
            return path.isEmpty ? nil : path
        }
        return nil
    }

    /// The name in a Go file's package clause: the first token after
    /// comments must be `package`.
    static func goPackageClause(_ bytes: [UInt8]) -> String? {
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }
        var rest = bytes[...]
        while true {
            let text = rest.drop(while: isSpace)
            if text.starts(with: "//".utf8) {
                rest = text.drop { $0 != 0x0A }
            } else if text.starts(with: "/*".utf8) {
                let ends = text.dropFirst(2).indices.dropLast()
                guard let end = ends.first(where: { text[$0] == 0x2A && text[$0 + 1] == 0x2F }) else { return nil }
                rest = text[(end + 2)...]
            } else if text.starts(with: [0xEF, 0xBB, 0xBF]) {
                rest = text.dropFirst(3)
            } else {
                rest = text
                break
            }
        }
        guard rest.starts(with: "package".utf8) else { return nil }
        rest = rest.dropFirst("package".count)
        guard rest.first.map(isSpace) == true else { return nil }
        let name = rest.drop(while: isSpace).prefix { $0.isIdentifierByte }
        return name.isEmpty ? nil : String(decoding: name, as: UTF8.self)
    }

    private mutating func mapRustModules(
        _ files: [(file: FileOccurrence, path: String)],
        indexes: [ContentIndexKey: ContentIndex],
        bytes: (ContentID) throws -> [UInt8]?,
        names: Interner<NameID>
    ) throws {
        let indexesByContent = Dictionary(
            indexes.map { ($0.key.contentID, $0.value) }, uniquingKeysWith: { first, _ in first }
        )
        for (file, path) in files {
            let components = path.split(separator: "/")
            let fileName = components.last ?? ""
            // `src/bin/name.rs` is a crate of its own.
            let isRoot = fileName == "main.rs" || fileName == "lib.rs"
                || components.count == 3 && components[0] == "src" && components[1] == "bin" && fileName.hasSuffix(".rs")
            if isRoot { crateRoots.insert(file.pathID) }
            guard let index = indexesByContent[file.contentID], let bytes = try bytes(file.contentID) else { continue }

            let directory = isRoot || fileName == "mod.rs"
                ? components.dropLast().map { $0 + "/" }.joined() : path.dropLast(3) + "/"
            for facet in index.symbols where facet.kind == .rustMod && facet.parentFacetIndex == nil {
                guard Int(facet.range.upperBound) <= bytes.count,
                      bytes[facet.range.indices].last(where: { ![0x20, 0x09, 0x0A, 0x0D].contains($0) })
                          == UInt8(ascii: ";")
                else { continue }
                let module = directory + names.resolve(facet.nameID)
                guard let child = filesByPath[module + ".rs"] ?? filesByPath[module + "/mod.rs"] else { continue }
                moduleChildren[file.pathID, default: [:]][facet.nameID] = child
                parentModules[child] = (file.pathID, facet.nameID)
            }
        }
    }

    /// The file an import names; nil when it is not in the unit. A Go import
    /// names a package of many files: `goPackageFiles`.
    func targetFile(
        for importBinding: ImportBinding,
        from source: PathID,
        names: Interner<NameID>,
        strings: Interner<StringID>
    ) -> PathID? {
        let specifier = strings.resolve(importBinding.moduleSpecifier)
        switch language {
        case .rust:
            var components = specifier.split(separator: "::").map(String.init)
            if let importedName = importBinding.importedName, components.last == names.resolve(importedName) {
                components.removeLast()
            }
            guard let first = components.first else { return nil }
            var current = source
            if first == "crate" { current = crateChain(from: source)?.last ?? source }
            if first == "crate" || first == "self" { components.removeFirst() }
            if first == "super" {
                repeat {
                    guard let parent = parentModules[current] else { return nil }
                    current = parent.file
                    components.removeFirst()
                } while components.first == "super"
            }
            for component in components {
                guard let child = moduleChildren[current]?[names.intern(component)] else { return nil }
                current = child
            }
            return current
        case .python:
            guard specifier.hasPrefix(".") else { return pythonModule(specifier) }
            let parts = specifier.split(separator: ".", omittingEmptySubsequences: false)
            let dots = parts.prefix(while: \.isEmpty).count
            let package = pathsByID[source].map { Self.belowSource($0).split(separator: "/").dropLast() } ?? []
            guard !package.isEmpty, dots - 1 <= package.count else { return nil }
            return pythonModule((package.dropLast(dots - 1) + parts.dropFirst(dots)).joined(separator: "."))
        case .typescript:
            guard specifier.hasPrefix("./") || specifier.hasPrefix("../"), let path = pathsByID[source]
            else { return nil }
            var components = path.split(separator: "/").dropLast()
            for part in specifier.split(separator: "/", omittingEmptySubsequences: false) where part != "." {
                if part == ".." {
                    guard components.popLast() != nil else { return nil }
                } else {
                    guard !part.isEmpty else { return nil }
                    components.append(part)
                }
            }
            let target = components.joined(separator: "/")
            if LanguageMode.classify(path: target, language: .typescript) != nil, let file = filesByPath[target] {
                return file
            }
            let matches = [".ts", ".tsx", "/index.ts", "/index.tsx"].compactMap { filesByPath[target + $0] }
            return matches.count == 1 ? matches[0] : nil
        case .go, .swift, .javascript:
            return nil
        }
    }

    /// The one file of a dotted module whose every package has one `__init__.py`.
    private func pythonModule(_ module: String) -> PathID? {
        func onlyFile(_ module: String) -> PathID? {
            pythonModules[module].flatMap { $0.count == 1 ? $0[0] : nil }
        }
        let components = module.split(separator: ".")
        let isReachable = components.indices.dropFirst().allSatisfy { end in
            onlyFile(components[..<end].joined(separator: ".")).flatMap { pathsByID[$0] }?
                .hasSuffix("/__init__.py") == true
        }
        return isReachable ? onlyFile(module) : nil
    }

    /// Rust: `file` and the files whose `mod` items lead to it, up to a crate
    /// root (`main.rs`, `lib.rs`, `src/bin/*.rs`); nil when none reaches it.
    private func crateChain(from file: PathID) -> [PathID]? {
        var chain = [file]
        while !crateRoots.contains(chain[chain.count - 1]) {
            guard let parent = parentModules[chain[chain.count - 1]]?.file, !chain.contains(parent) else { return nil }
            chain.append(parent)
        }
        return chain
    }

    /// The Rust crate root whose `mod` tree reaches `file`; the file itself
    /// when it is one.
    public func crateRoot(of file: PathID) -> PathID? {
        crateChain(from: file)?.last
    }

    /// The module a file declares, as names below its root. Rust walks
    /// `mod foo;` parents up to a crate root (`[]` for the root itself) and
    /// returns `nil` when no crate root reaches the file. Python is the
    /// dotted path under the unit root without `src/` (`__init__.py` is its
    /// package); TypeScript is the directories plus the file name.
    public func modulePath(of file: PathID, names: Interner<NameID>) -> [String]? {
        switch language {
        case .rust:
            return crateChain(from: file)?.dropLast().reversed().compactMap {
                parentModules[$0].map { names.resolve($0.name) }
            }
        case .python:
            guard let path = pathsByID[file] else { return nil }
            var components = Self.belowSource(path).split(separator: "/").map(String.init)
            if let last = components.popLast() {
                let stem = last.split(separator: ".", maxSplits: 1).first.map(String.init) ?? last
                if stem != "__init__" { components.append(stem) }
            }
            return components
        case .typescript, .swift, .go, .javascript:
            return (language == .go ? go?.importPathByFile : pathsByID)?[file]?.split(separator: "/").map(String.init)
        }
    }
}

/// Go's "a directory is a package": files group by directory and package
/// clause; a package's import path is its nearest `go.mod`'s module path
/// plus the directory below it.
private struct GoPackages: Sendable {
    private(set) var packageKeyByFile: [PathID: String] = [:]
    private(set) var filesByPackage: [String: [PathID]] = [:]
    private(set) var importPathByFile: [PathID: String] = [:]
    /// Import path to the files an importer sees (no `_test.go` files).
    private(set) var importable: [String: [PathID]] = [:]

    init(files: [(PathID, String, String?)], modules: [String: String]) {
        for (pathID, path, packageName) in files {
            let components = path.split(separator: "/").dropLast().map(String.init)
            let directory = components.joined(separator: "/")
            let key = directory + "\0" + (packageName ?? "")
            packageKeyByFile[pathID] = key
            filesByPackage[key, default: []].append(pathID)
            // The nearest go.mod at or above the directory.
            var importPath = directory
            for depth in stride(from: components.count, through: 0, by: -1) {
                let candidate = depth == 0 ? "." : components[..<depth].joined(separator: "/")
                guard let module = modules[candidate] else { continue }
                importPath = ([module] + components[depth...]).joined(separator: "/")
                break
            }
            importPathByFile[pathID] = importPath
            if !path.hasSuffix("_test.go"), packageName?.hasSuffix("_test") != true {
                importable[importPath, default: []].append(pathID)
            }
        }
    }
}
