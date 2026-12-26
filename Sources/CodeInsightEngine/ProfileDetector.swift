import CodeInsightCore
import CodeInsightGit
import Foundation

enum ProfileDetector {
    static func detect(
        projectURL: URL,
        language: LanguageID,
        projectRoot: PathID
    ) -> AnalysisProfile {
        let root = projectURL.standardizedFileURL
        return detect(root.lastPathComponent, projectRoot, language) { path in
            try? [UInt8](Data(contentsOf: root.appendingPathComponent(path), options: .mappedIfSafe))
        }
    }

    static func detect(
        snapshot: any Snapshot,
        language: LanguageID,
        projectRoot: PathID
    ) -> AnalysisProfile {
        detect(snapshot.projectRootName, projectRoot, language) { try? snapshot.readBytes(path: $0) }
    }

    /// One profile per analysis unit of `language`, in unit-root order.
    static func detect(
        snapshot: any Snapshot,
        language: LanguageID,
        sourcePaths: [String],
        configurationPaths: [String],
        internPath: (String) -> PathID
    ) throws -> [AnalysisProfile] {
        func profile(at selectedRoot: String) -> AnalysisProfile {
            detect(
                selectedRoot == "." ? snapshot.projectRootName : URL(fileURLWithPath: selectedRoot).lastPathComponent,
                internPath(selectedRoot), language
            ) { path in
                try? snapshot.readBytes(path: selectedRoot == "." ? path : "\(selectedRoot)/\(path)")
            }
        }
        let profiles = try unitRoots(
            language: language,
            sourcePaths: sourcePaths,
            configurationPaths: configurationPaths
        ).map(profile(at:))
        // AnalysisProfileID carries the unit's directory name, not its path:
        // two units with the same name, config bytes and environment would
        // share one identity. The language then stays one root unit. The
        // engine has no diagnostic channel, so the fallback is silent.
        guard Set(profiles.map(\.id)).count == profiles.count else {
            return [profile(at: ".")]
        }
        return profiles
    }

    /// No sources or no marker: one root unit. A marker directory holding
    /// every source: one unit there (the shallowest such marker). Otherwise
    /// each source joins its deepest marker ancestor, or the root unit.
    static func unitRoots(
        language: LanguageID,
        sourcePaths: [String],
        configurationPaths: [String]
    ) throws -> [String] {
        try validateRelativePaths(sourcePaths + configurationPaths)
        let sources = sourcePaths.filter {
            LanguageMode.classify(path: $0, language: language) != nil
        }
        if sources.isEmpty {
            return ["."]
        }
        let markerRoots = configurationPaths.filter { isMarker($0, language: language) }.map { path in
            let parts = path.split(separator: "/").dropLast()
            return parts.isEmpty ? "." : parts.joined(separator: "/")
        }
        let covering = markerRoots.filter { root in
            sources.allSatisfy { isWithin(root: root, path: $0) }
        }
        if let shallowest = covering.min(by: { $0.split(separator: "/").count < $1.split(separator: "/").count }) {
            return [shallowest]
        }
        // ponytail: no cap on the unit count; merge into `.` or page the
        // menu if repositories with dozens of units show up.
        let unitRoot = deepestUnitRootLookup(among: markerRoots)
        return Set(sources.map { unitRoot($0) ?? "." }).sorted()
    }

    private static func validateRelativePaths(_ paths: [String]) throws {
        for path in paths {
            guard !path.isEmpty,
                  !path.hasPrefix("/"),
                  !path.contains("//"),
                  // UTF-8 slices: Foundation's `components(separatedBy:)`
                  // on every path was 15 ms of each codex commit switch.
                  !path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
                      .contains(where: {
                          $0.isEmpty || $0.elementsEqual(".".utf8) || $0.elementsEqual("..".utf8)
                      })
            else {
                throw CocoaError(.fileReadInvalidFileName, userInfo: [
                    NSLocalizedFailureReasonErrorKey: "invalid relative path for project unit root: \(path)",
                ])
            }
        }
    }

    private static func isMarker(
        _ path: String,
        language: LanguageID
    ) -> Bool {
        let name = path.split(separator: "/").last ?? ""
        return switch language {
        case .rust: name == "Cargo.toml"
        case .python: name == "pyrightconfig.json" || name == "pyproject.toml"
        case .typescript: name == "tsconfig.json"
        case .go: name == "go.mod" || name == "go.work"
        case .javascript, .swift: false
        }
    }

    /// The profile of the unit whose files `readBytes` reads by paths below
    /// its root.
    private static func detect(
        _ rootName: String,
        _ projectRoot: PathID,
        _ language: LanguageID,
        readBytes: (String) -> [UInt8]?
    ) -> AnalysisProfile {
        let name: String
        let fingerprints: (config: String, environment: String)
        switch language {
        case .rust:
            return rustProfile(rootName, projectRoot, readBytes)
                ?? AnalysisProfile(language: .rust, projectRoot: projectRoot, projectUnitName: rootName)
        case .python:
            name = rootName
            fingerprints = pythonConfigIdentity(readBytes: readBytes)
        case .typescript:
            name = readBytes("tsconfig.json") == nil ? rootName : "tsconfig.json"
            fingerprints = typescriptConfigIdentity(readBytes: readBytes)
        case .go:
            // A workspace unit is named `go.work`, a module unit by its
            // module path, anything else by its directory.
            name = readBytes("go.work") != nil ? "go.work"
                : readBytes("go.mod").flatMap(ModuleMap.goModulePath(inGoMod:)) ?? rootName
            fingerprints = goConfigIdentity(readBytes: readBytes)
        case .javascript, .swift:
            name = rootName
            fingerprints = ("", "")
        }
        return AnalysisProfile(
            language: language, projectRoot: projectRoot, projectUnitName: name,
            configFingerprint: fingerprints.config, environmentFingerprint: fingerprints.environment
        )
    }

    /// nil when the manifests do not describe a package or workspace.
    private static func rustProfile(
        _ rootName: String, _ projectRoot: PathID, _ readBytes: (String) -> [UInt8]?
    ) -> AnalysisProfile? {
        guard let rootBytes = readBytes("Cargo.toml"),
              let root = CargoManifestSubset(bytes: rootBytes),
              root.packageName != nil || root.hasWorkspace
        else { return nil }
        var features = root.featureNames
        var fingerprintBytes = rootBytes + (readBytes("Cargo.lock") ?? [])
        // The edition is the root package's, else the first member's.
        var editionSource: CargoManifestSubset? = root.packageName == nil ? nil : root
        let firstMember = root.packageName == nil ? root.workspaceMembers.first.flatMap(normalizedMemberPath) : nil
        for member in root.workspaceMembers.sorted() {
            guard let member = normalizedMemberPath(member),
                  let bytes = readBytes(member.isEmpty ? "Cargo.toml" : "\(member)/Cargo.toml"),
                  let manifest = CargoManifestSubset(bytes: bytes),
                  manifest.packageName != nil
            else { return nil }
            fingerprintBytes += bytes
            features.formUnion(manifest.featureNames)
            if member == firstMember { editionSource = manifest }
        }
        return AnalysisProfile(
            language: .rust,
            projectRoot: projectRoot,
            projectUnitName: root.hasWorkspace ? rootName : root.packageName ?? rootName,
            configFingerprint: ContentID.sha256(of: fingerprintBytes).bytes.hex,
            featureNames: Array(features),
            edition: editionSource.flatMap {
                $0.editionInheritsWorkspace ? root.workspacePackageEdition : $0.edition
            }
        )
    }

    private static func normalizedMemberPath(_ path: String) -> String? {
        guard !path.hasPrefix("/"),
              !path.contains("*"),
              !path.contains("?")
        else { return nil }
        let components = path.split(separator: "/").filter { $0 != "." }
        return components.contains("..") ? nil : components.joined(separator: "/")
    }
}

private struct CargoManifestSubset {
    private(set) var packageName: String?
    private(set) var workspaceMembers: [String] = []
    private(set) var featureNames: Set<String> = []
    private(set) var edition: String?
    private(set) var editionInheritsWorkspace = false
    private(set) var workspacePackageEdition: String?
    private(set) var hasWorkspace = false

    init?(bytes: [UInt8]) {
        guard let source = String(bytes: bytes, encoding: .utf8) else { return nil }
        var lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(Self.withoutComment)[...]
        var section = ""
        var hasPackage = false
        var seenKeys: Set<String> = []

        while let line = lines.popFirst()?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if line.hasPrefix("[") {
                let brackets = line.hasPrefix("[[") ? 2 : 1
                guard line.hasSuffix(brackets == 2 ? "]]" : "]"), line.count > brackets * 2 else { return nil }
                section = line.dropFirst(brackets).dropLast(brackets).trimmingCharacters(in: .whitespaces)
                hasPackage = hasPackage || section == "package"
                hasWorkspace = hasWorkspace || section == "workspace"
                continue
            }
            guard let equals = Self.unquoted(line).characters.first(where: { line[$0] == "=" }) else { continue }
            let rawKey = line[..<equals].trimmingCharacters(in: .whitespaces)
            var rawValue = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            /// Whether `key` is new and its value a string.
            func string(_ key: String, _ field: WritableKeyPath<Self, String?>) -> Bool {
                self[keyPath: field] = Self.string(rawValue)
                return seenKeys.insert(key).inserted && self[keyPath: field] != nil
            }
            func readArray() -> Bool {
                while !Self.arrayIsComplete(rawValue), let next = lines.popFirst() { rawValue += "\n" + next }
                return Self.arrayIsComplete(rawValue)
            }

            switch (section, rawKey) {
            case ("package", "name"):
                guard string("package.name", \.packageName) else { return nil }
            case ("package", "edition"):
                guard string("package.edition", \.edition) else { return nil }
            case ("package", "edition.workspace"):
                guard seenKeys.insert("package.edition").inserted, rawValue == "true" else { return nil }
                editionInheritsWorkspace = true
            case ("workspace.package", "edition"):
                guard string("workspace.package.edition", \.workspacePackageEdition) else { return nil }
            case ("workspace", "members"):
                guard seenKeys.insert("workspace.members").inserted, readArray(),
                      let members = Self.stringArray(rawValue)
                else { return nil }
                workspaceMembers = members
            case ("features", _):
                guard readArray(), rawValue.hasPrefix("["), let name = Self.key(rawKey), !name.isEmpty,
                      seenKeys.insert("features.\(name)").inserted
                else { return nil }
                featureNames.insert(name)
            default:
                continue
            }
        }
        guard !hasPackage || packageName != nil || hasWorkspace else { return nil }
    }

    /// The places of the characters outside quoted strings, and whether the
    /// last string is closed.
    private static func unquoted(_ text: some StringProtocol) -> (characters: [String.Index], isClosed: Bool) {
        var characters: [String.Index] = []
        var quote: Character?
        var escaped = false
        for index in text.indices {
            let character = text[index]
            if escaped {
                escaped = false
            } else if character == "\\", quote == "\"" {
                escaped = true
            } else if character == "\"" || character == "'" {
                quote = quote == nil ? character : quote == character ? nil : quote
            } else if quote == nil {
                characters.append(index)
            }
        }
        return (characters, quote == nil)
    }

    private static func withoutComment(_ line: Substring) -> String {
        String(line[..<(unquoted(line).characters.first { line[$0] == "#" } ?? line.endIndex)])
    }

    private static func string(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count >= 2, let quote = value.first, quote == "\"" || quote == "'", value.last == quote
        else { return nil }
        let content = value.dropFirst().dropLast()
        if quote == "'" { return String(content) }

        let escapes: [Character: Character] = ["\"": "\"", "\\": "\\", "n": "\n", "r": "\r", "t": "\t"]
        var result = ""
        var rest = content
        while let character = rest.popFirst() {
            guard character != "\"" else { return nil }
            guard character == "\\" else { result.append(character); continue }
            guard let escape = rest.popFirst().flatMap({ escapes[$0] }) else { return nil }
            result.append(escape)
        }
        return result
    }

    private static func key(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("\"") || value.hasPrefix("'") { return string(value) }
        return value.allSatisfy { $0.isLetter || $0.isNumber || "_-+.".contains($0) } ? value : nil
    }

    private static func arrayIsComplete(_ value: String) -> Bool {
        let (characters, isClosed) = unquoted(value)
        var depth = 0
        for index in characters {
            if value[index] == "[" { depth += 1 }
            if value[index] == "]" { depth -= 1 }
            if depth < 0 { return false }
        }
        return isClosed && depth == 0 && value.contains("[")
    }

    private static func stringArray(_ value: String) -> [String]? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.first == "[", value.last == "]" else { return nil }
        let content = value.dropFirst().dropLast()
        let (characters, isClosed) = unquoted(content)
        guard isClosed else { return nil }
        let commas = characters.filter { content[$0] == "," }
        let starts = [content.startIndex] + commas.map(content.index(after:))
        let items = zip(starts, commas + [content.endIndex])
            .map { content[$0..<$1].trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let strings = items.compactMap(string)
        return strings.count == items.count ? strings : nil
    }
}
