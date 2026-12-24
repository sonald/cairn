import CodeInsightGit
import Foundation

/// The `changes` tool: what commits did, which `history` does not say, since
/// it starts from the lines a file has now. Offered to questions only.
enum AIChanges {
    static let maxCommits = 25
    static let maxFiles = 60
    static let maxLines = 400
    /// A change this small comes back with its diff at once.
    static let smallChange = 120
    static let uncommitted = "uncommitted"
    // A script gets everything up to these, or an error; diffs past the last are left out as a whole.
    static let maxScriptCommits = 5_000
    static let maxScriptFiles = 5_000
    static let maxScriptLines = 50_000

    /// The tool as the helper sends it to the model.
    static var spec: [String: Any] {
        func text(_ description: String) -> [String: Any] { ["type": "string", "description": description] }
        return [
            "name": "changes",
            "description": "What changed, and when. Without commit or base: the newest commits, up to \(maxCommits), only those that changed path or whose message contains query where given; deleted files are found too. With commit: its message and the files it changed, with the diff of a small change or of the files under path; \"\(uncommitted)\" stands for the changes not committed yet. With base as well: everything that differs from base to commit; without commit, to the snapshot. Use history instead for why particular lines are as they are.",
            "schema": [
                "type": "object",
                "properties": [
                    "commit": text("A commit, tag or branch, or \"\(uncommitted)\"."),
                    "base": text("The older version to compare with; by default the commit's parent."),
                    "path": text("Only this project-relative file or directory."),
                    "query": text("Text in the commit messages to list, case-insensitive."),
                ],
                "additionalProperties": false,
            ] as [String: Any],
        ]
    }

    static func run(_ arguments: AITools.Arguments, in snapshot: AISnapshot) async throws -> AITools.Outcome {
        try await answer(arguments, in: snapshot, log: log, compare: compare)
    }

    /// The same for a script, as JSON: every commit, or a comparison with every file.
    static func json(_ arguments: AITools.Arguments, in snapshot: AISnapshot) async throws -> Data {
        try await answer(arguments, in: snapshot, log: logJSON, compare: comparisonJSON)
    }

    private static func answer<T: Sendable>(
        _ arguments: AITools.Arguments, in snapshot: AISnapshot,
        log: @escaping @Sendable (_ path: String?, _ query: String?, AISnapshot) throws -> T,
        compare: @escaping @Sendable (_ base: String?, _ commit: String?, _ path: String?, AISnapshot) throws -> T
    ) async throws -> T {
        guard snapshot.hasGit else { throw AIToolError("this project is not a Git repository, so it has no history") }
        func value(_ key: String) -> String? {
            let text = arguments.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : text
        }
        let commit = value("commit"), base = value("base"), query = value("query")
        let path = value("path").map(AITools.normalized).flatMap { $0.isEmpty ? nil : $0 }
        if let path, snapshot.withholds(path) { throw AIToolError.withheld(path) }
        if query != nil, commit != nil || base != nil { throw AIToolError("query lists commits; leave out commit and base") }
        if commit == uncommitted, snapshot.revision != nil {
            throw AIToolError("this snapshot is a commit; it has no uncommitted changes")
        }
        let ran = await AITools.withTimeout(AITools.historyTimeout) { () -> Result<T, Error>? in
            await Task.detached(priority: .userInitiated) {
                Result {
                    commit == nil && base == nil
                        ? try log(path, query, snapshot) : try compare(base, commit, path, snapshot)
                }
            }.value
        }
        switch ran {
        case .some(.some(.success(let outcome))): return outcome
        case .some(.some(.failure(let error))):
            throw error as? AIToolError ?? AIToolError((error as? GitError)?.errorDescription ?? "\(error)")
        default: throw AIToolError("Git did not finish within \(Int(AITools.historyTimeout)) s; ask about fewer commits or a path")
        }
    }

    private static func place(_ snapshot: AISnapshot) -> String {
        snapshot.revision.map { "commit \($0.prefix(12))" } ?? "the working tree"
    }

    private static func date(_ commit: CommitInfo) -> String { AITools.day(commit.date) }

    private static func line(_ commit: CommitInfo) -> String {
        "\(commit.shortSHA) \(date(commit)) \(commit.summary)"
    }

    /// Of a file that is gone only the full path finds the commits.
    private static func resolved(_ path: String?, in snapshot: AISnapshot) -> String? {
        path.map { snapshot.contains($0) ? $0 : snapshot.resolve(cited: $0) ?? $0 }
    }

    private static func log(_ path: String?, _ query: String?, in snapshot: AISnapshot) throws -> AITools.Outcome {
        let path = resolved(path, in: snapshot)
        let log = try GitChanges.log(repositoryURL: snapshot.root, revision: snapshot.revision, path: path,
                                     matching: query, limit: maxCommits)
        let scope = (path.map { " that changed \($0)" } ?? "") + (query.map { " whose message contains \"\($0)\"" } ?? "")
        var lines = ["[git · \(place(snapshot))] \(log.commits.count) commits\(scope), newest first"
            + (log.hasMore ? "; older ones left out (\(log.scanned) commits looked at)" : "")]
        lines += log.commits.map { "  " + line($0) }
        if path == nil, query == nil, snapshot.revision == nil {
            let open = try GitChanges.compare(repositoryURL: snapshot.root, base: nil, target: .workingTree,
                                              fileLimit: 0, lineLimit: 0) { _, _ in false }
            lines.append("uncommitted: \(open.fileCount) files")
        }
        lines.append("help: changes(commit) shows what one did; with base, everything since then")
        return AITools.Outcome(output: lines.joined(separator: "\n"), count: log.commits.count, kind: .changes)
    }

    private static func logJSON(_ path: String?, _ query: String?, in snapshot: AISnapshot) throws -> Data {
        let log = try GitChanges.log(repositoryURL: snapshot.root, revision: snapshot.revision, path: resolved(path, in: snapshot),
                                     matching: query, limit: maxScriptCommits)
        guard !log.hasMore else {
            throw AIToolError("more than \(log.commits.count) commits (\(log.scanned) looked at); narrow them with path or query")
        }
        return try AIScript.json(log.commits.map { ["commit": $0.shortSHA, "date": date($0), "message": $0.summary] })
    }

    private static func target(_ commit: String?, in snapshot: AISnapshot) -> GitChanges.Target {
        if let commit, commit != uncommitted { .commit(commit) } else { snapshot.revision.map { .commit($0) } ?? .workingTree }
    }

    private static func comparisonJSON(_ base: String?, _ commit: String?, _ path: String?, in snapshot: AISnapshot) throws -> Data {
        func compared(lineLimit: Int) throws -> GitChanges.Comparison {
            try GitChanges.compare(
                repositoryURL: snapshot.root, base: base, target: target(commit, in: snapshot),
                fileLimit: maxScriptFiles, lineLimit: lineLimit
            ) { file, old in
                !snapshot.withholds(file) && old.map(snapshot.withholds) != true
                    && (path.map { isUnder($0, file) || old.map { isUnder(path!, $0) } == true } ?? true)
            }
        }
        var found = try compared(lineLimit: maxScriptLines + 1)
        guard found.files.count == found.fileCount else {
            throw AIToolError("\(found.fileCount) files differ, more than \(maxScriptFiles); compare versions closer together")
        }
        let isWhole = found.files.reduce(0) { $0 + $1.hunks.reduce(0) { $0 + $1.count } } <= maxScriptLines
        if !isWhole { found = try compared(lineLimit: 0) }
        let files = shown(found.files, in: snapshot)
            .filter { file in path.map { isUnder($0, file.path) || file.oldPath.map { isUnder(path!, $0) } == true } ?? true }
        return try AIScript.json([
            "commit": found.target?.shortSHA ?? uncommitted, "base": found.base?.shortSHA ?? NSNull(),
            "date": found.target.map(date) ?? NSNull(),
            "message": found.message.map { AITools.messageBody($0).joined(separator: "\n") } ?? NSNull(),
            "withheld": found.files.count { snapshot.withholds($0.path) || $0.oldPath.map(snapshot.withholds) == true },
            "files": files.map { file -> [String: Any] in
                let diff = file.hunks.map { hunk in
                    (["@@ line \(hunk.lazy.compactMap(\.number).first ?? 0)"] + hunk.map { "\($0.sign)\($0.text)" }).joined(separator: "\n")
                }.joined(separator: "\n")
                return ["path": file.path, "old_path": file.oldPath ?? NSNull(), "status": file.status.rawValue,
                        "added": file.added, "removed": file.removed, "diff": isWhole && !file.isBinary ? diff : NSNull()]
            },
        ] as [String: Any])
    }

    private static func compare(_ base: String?, _ commit: String?, _ path: String?, in snapshot: AISnapshot) throws -> AITools.Outcome {
        let target = target(commit, in: snapshot)
        func compared(withText: Bool) throws -> GitChanges.Comparison {
            // With a path every file is listed first, to find those under it.
            try GitChanges.compare(
                repositoryURL: snapshot.root, base: base, target: target,
                fileLimit: path == nil ? maxFiles * 5 : 5_000, lineLimit: withText ? maxLines : 0
            ) { file, old in
                !snapshot.withholds(file) && old.map(snapshot.withholds) != true
                    && (path.map { isUnder($0, file) || old.map { isUnder(path!, $0) } == true } ?? true)
            }
        }
        var found = try compared(withText: path != nil)
        var files = shown(found.files, in: snapshot)
        let withheld = found.files.count - files.count
        if path == nil, found.files.count == found.fileCount, files.reduce(0, { $0 + $1.added + $1.removed }) <= smallChange {
            found = try compared(withText: true)
            files = shown(found.files, in: snapshot)
        }

        let to = found.target.map(line) ?? "the working tree"
        var lines = ["[git] " + (base == nil && found.target == nil ? "uncommitted changes" : to)
            + (found.base.map { " — compared with " + (base == nil && found.target != nil ? "its \(found.isMerge ? "first " : "")parent \($0.shortSHA)" : line($0)) }
                ?? " — the first commit")]
        if base == nil, let message = found.message { lines += AITools.messageLines(message) }
        if let path {
            files = files.filter { isUnder(path, $0.path) || $0.oldPath.map { isUnder(path, $0) } == true }
            lines.append("\(files.count) of them under \(path) (\(found.fileCount) in all)")
        } else {
            lines.append("\(found.fileCount) files differ")
        }
        for file in files.prefix(maxFiles) {
            let name = file.oldPath.map { "\($0) → \(file.path)" } ?? file.path
            lines.append("  \(file.status.rawValue)  \(name)  " + (file.isBinary ? "binary" : "+\(file.added) -\(file.removed)"))
        }
        let left = (path == nil ? found.fileCount - withheld : files.count) - min(files.count, maxFiles)
        if left > 0 { lines.append("  … \(left) more files; give a path to see those under it") }
        if withheld > 0 { lines.append("  \(withheld) files withheld: they may hold secrets, or the project's rules exclude them") }

        let written = files.filter { !$0.hunks.isEmpty }
        if !written.isEmpty {
            let isSnapshot = snapshot.revision == nil ? target == .workingTree
                : CommitLog.resolve(repositoryURL: snapshot.root, revision: snapshot.revision!)?.fullSHA == found.target?.fullSHA
            lines.append("Line numbers are those of \(found.target?.shortSHA ?? "the working tree")"
                + (isSnapshot ? "" : ", not of the snapshot the other tools read") + "; removed lines have none.")
        }
        for file in written {
            lines.append("\(file.path)")
            for hunk in file.hunks {
                lines.append("  @@")
                for line in hunk {
                    let text = line.text.count > AITools.maxLineLength ? String(line.text.prefix(AITools.maxLineLength)) + "…" : line.text
                    lines.append("  \(line.number.map(String.init) ?? "")\t\(line.sign)\(text)")
                }
            }
        }
        if written.reduce(0, { $0 + $1.hunks.reduce(0) { $0 + $1.count } }) >= maxLines {
            lines.append("… the diff was cut at \(maxLines) lines; give a narrower path to see the rest")
        } else if written.isEmpty, files.contains(where: { $0.added + $0.removed > 0 }) {
            lines.append("help: the same call with a path shows the diff of the files under it")
        }
        return AITools.Outcome(output: lines.joined(separator: "\n"), count: path == nil ? found.fileCount : files.count, kind: .changes)
    }

    private static func shown(_ files: [GitChanges.File], in snapshot: AISnapshot) -> [GitChanges.File] {
        files.filter { !snapshot.withholds($0.path) && $0.oldPath.map(snapshot.withholds) != true }
    }

    private static func isUnder(_ directory: String, _ path: String) -> Bool {
        path == directory || path.hasPrefix(directory + "/")
    }
}
