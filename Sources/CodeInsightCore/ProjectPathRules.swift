import Foundation

/// Which project paths take part in reading, indexing and search.
///
/// Built-in skipped directories apply first (worktree only), then the user's
/// rules in order; the last matching rule wins. A rule starting with `!`
/// includes what it matches, so `!build/` brings a skipped directory back.
/// As with `.gitignore`, a file cannot be re-included while a parent
/// directory stays excluded: the walk never descends into that directory.
/// Rules are the user's own and live in application data, never in the
/// repository being read.
public struct ProjectPathRules: Equatable, Sendable {
    /// Names of build output. A worktree walk opens such a directory all the
    /// same when Git tracks files in it: then it holds sources.
    public static let outputDirectories = ["target", ".build", "__pycache__", "dist", "build"]
    /// Names of third-party code, skipped by default even when tracked.
    public static let dependencyDirectories = ["node_modules", "venv", ".venv", "vendor"]
    /// Directories skipped by default in a worktree; a `!` rule can restore them.
    public static let defaultSkippedDirectories = outputDirectories + dependencyDirectories
    /// Never part of a project, whatever the rules say.
    public static let alwaysSkippedDirectories = [".git"]

    public enum Verdict: Equatable, Sendable {
        case included
        case skippedByDefault(directory: String)
        case excludedByRule(String)
        case alwaysSkipped

        public var isExcluded: Bool { self != .included }
    }

    /// Rules as the user typed them, one per line; blanks and `#` comments are kept.
    public let lines: [String]
    private let rules: [(include: Bool, glob: PathGlob, line: String)]

    public init(lines: [String] = []) {
        self.lines = lines
        rules = lines.compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            let include = line.hasPrefix("!")
            guard let glob = PathGlob(include ? String(line.dropFirst()) : line) else { return nil }
            return (include, glob, line)
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.lines == rhs.lines }

    /// Whether any rule exists; without one the built-in behavior is unchanged.
    public var isEmpty: Bool { rules.isEmpty }

    /// The verdict for a project-relative `path`. Directory verdicts decide
    /// whether a walk descends; `appliesDefaults` is false for commit
    /// snapshots, whose tracked files are never hidden by built-in skips.
    /// `isTracked` says that Git shows the path to be the project's own, so
    /// an output name on the way hides nothing.
    public func verdict(
        for path: String, isDirectory: Bool, appliesDefaults: Bool = true, isTracked: Bool = false
    ) -> Verdict {
        let components = path.split(separator: "/").map(String.init)
        // A linked worktree or submodule keeps a `.git` file, never project content.
        if components.contains(where: Self.alwaysSkippedDirectories.contains) { return .alwaysSkipped }
        // A file's own name never counts as a default-skipped directory.
        let directories = isDirectory ? components : Array(components.dropLast())
        var verdict = Verdict.included
        let skippedNames = isTracked ? Self.dependencyDirectories : Self.defaultSkippedDirectories
        if appliesDefaults, let skipped = directories.first(where: skippedNames.contains) {
            verdict = .skippedByDefault(directory: skipped)
        }
        for rule in rules where isDirectory ? rule.glob.matchesDirectory(path) : rule.glob.matches(path) {
            verdict = rule.include ? .included : .excludedByRule(rule.line)
        }
        return verdict
    }

    /// What of `path` the user's rules exclude: the topmost directory above it, as in a walk, or the file itself.
    /// `known` keeps the directories already looked at.
    package func exclusion(of path: String, known: inout [String: Bool]) -> String? {
        var directory = ""
        for component in path.split(separator: "/").dropLast() {
            directory += directory.isEmpty ? String(component) : "/" + component
            let isExcluded = known[directory] ?? verdict(for: directory, isDirectory: true, appliesDefaults: false).isExcluded
            known[directory] = isExcluded
            if isExcluded { return directory }
        }
        return verdict(for: path, isDirectory: false, appliesDefaults: false).isExcluded ? path : nil
    }
}

public extension StringProtocol {
    /// Whether this is a relative path of plain names: no component is empty, `.` or `..`.
    var isPlainRelativePath: Bool {
        // UTF-8 slices: splitting every path of a large project into characters took 15 ms.
        utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) }
    }
}

public extension URL {
    /// This file's path from `root` down; empty for `root` itself, nil outside it. Links are not followed.
    func path(under root: URL) -> String? {
        let root = root.standardizedFileURL.pathComponents, own = standardizedFileURL.pathComponents
        return own.starts(with: root) ? own.dropFirst(root.count).joined(separator: "/") : nil
    }
}
