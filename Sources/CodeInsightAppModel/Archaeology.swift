import CodeInsightCore
import CodeInsightGit
import CodeInsightReaderCore
import Foundation

package enum Archaeology {
    package struct Event: Sendable {
        package let sha: String
        package let path: String
        package let line: Int
        package let start: Int
        package let source: String
        package let title: String
        package let detail: String
        package let explanation: String
        package let candidate: Bool
        package let date: Date?
        package var truncated = false
        package var canExpand = false
    }

    private struct Focus {
        let function: DiffCore.FunctionChange?
        let source: String
        let start: Int
        let line: Int

        var name: String { function?.displayName ?? "L\(line)" }

        init(_ bytes: [UInt8], _ function: DiffCore.FunctionChange?, line: Int, file: Bool = false) {
            self.function = function
            if file {
                start = 1
                source = String(decoding: bytes, as: UTF8.self)
            } else if let range = function?.rightRange {
                let lower = Int(range.lowerBound)
                start = 1 + bytes[..<lower].count(where: { $0 == 10 })
                source = String(decoding: bytes[lower..<Int(range.upperBound)], as: UTF8.self)
            } else {
                let lines = bytes.split(separator: 10, omittingEmptySubsequences: false)
                start = max(1, line - 12)
                source = String(decoding: Array(lines.dropFirst(start - 1).prefix(25).joined(separator: [10])), as: UTF8.self)
            }
            let end = start + source.utf8.count(where: { $0 == 10 })
            self.line = (start...end).contains(line) ? line : start
        }
    }

    private static func functions(_ bytes: [UInt8], _ mode: LanguageMode) throws -> [DiffCore.FunctionChange] {
        try DiffCore().functionChanges(left: [], right: bytes, languageMode: mode)
    }

    private static func locate(_ bytes: [UInt8], line: Int, mode: LanguageMode, file: Bool) throws -> Focus {
        guard line > 0 else { throw CocoaError(.fileReadCorruptFile) }
        if file { return Focus(bytes, nil, line: line, file: true) }
        var start = 0
        for _ in 1..<line {
            guard let newline = bytes[start...].firstIndex(of: 10) else { throw CocoaError(.fileReadCorruptFile) }
            start = newline + 1
        }
        let end = bytes[start...].firstIndex(of: 10) ?? bytes.count
        let selected = try functions(bytes, mode).filter {
            guard let range = $0.rightRange else { return false }
            return Int(range.lowerBound) <= end && Int(range.upperBound) > start
        }.max { ($0.rightRange?.lowerBound ?? 0) < ($1.rightRange?.lowerBound ?? 0) }
        return Focus(bytes, selected, line: line)
    }

    // Only a single deletion paired with a single insertion is a plausible
    // line replacement. A new condition must not inherit an adjacent line.
    private static func mappedLine(_ line: Int, in diff: DiffCore.Result) -> Int? {
        guard !diff.truncated else { return nil }
        if diff.rightMarkers[line] != nil {
            for hunk in diff.hunks {
                for block in hunk.lines.split(whereSeparator: { $0.kind == .context }) {
                    if block.contains(where: { $0.rightLine == line }) {
                        let removed = block.compactMap(\.leftLine)
                        guard block.count == 2, removed.count == 1 else { return nil }
                        return removed.first
                    }
                }
            }
            return nil
        }
        var previous = line - diff.rightMarkers.keys.count(where: { $0 < line })
        for removed in diff.leftMarkers.keys.sorted() where removed <= previous { previous += 1 }
        return previous > 0 && previous <= diff.leftLineCount ? previous : nil
    }

    private static func predecessor(
        _ current: Focus, after: [UInt8], before: [UInt8], mode: LanguageMode, scope: String
    ) throws -> (Focus, Bool)? {
        guard scope == "fn", let fn = current.function else {
            let diff = DiffCore().compare(left: before, right: after)
            let previous = mappedLine(current.line, in: diff)
            if scope == "file" {
                return (Focus(before, nil, line: previous ?? diff.leftMarkers.keys.min() ?? 1, file: true), false)
            }
            guard let previous else { return nil }
            return (try locate(before, line: previous, mode: mode, file: false), diff.rightMarkers[current.line] != nil)
        }
        let all = try functions(before, mode).filter { $0.declarationKind == fn.declarationKind }
        let named = all.filter { $0.nameChain == fn.nameChain }
        var matches = named
        if named.count != 1 {
            matches = (named.isEmpty ? all : named).filter {
                (fn.signatureFingerprint != nil && fn.signatureFingerprint == $0.signatureFingerprint)
                    || (fn.bodyFingerprint != nil && fn.bodyFingerprint == $0.bodyFingerprint)
            }
        }
        if matches.isEmpty, named.isEmpty, let name = fn.nameChain.last {
            let changes = DiffCore().compare(left: before, right: after)
            guard !changes.truncated else { return nil }
            let replacements = changes.hunks.map { hunk in
                hunk.lines.compactMap { l -> String? in
                    guard l.kind == .added, let range = l.rightByteRange else { return nil }
                    let text = String(decoding: after[range], as: UTF8.self)
                    return text.contains(name + "(") ? text : nil
                }
            }
            matches = all.filter { old in
                guard let prior = old.nameChain.last, prior != name else { return false }
                return changes.hunks.enumerated().contains { index, hunk in
                    guard !replacements[index].isEmpty else { return false }
                    return hunk.lines.contains { l in
                        guard l.kind == .removed, let range = l.leftByteRange else { return false }
                        let text = String(decoding: before[range], as: UTF8.self)
                        return text.contains(prior + "(")
                            && replacements[index].contains(text.replacingOccurrences(of: prior + "(", with: name + "("))
                    }
                }
            }
        }
        guard matches.count == 1, let old = matches.first else { return nil }
        let target = Focus(before, old, line: 0)
        let lines = current.source.split(separator: "\n", omittingEmptySubsequences: false)
        let index = current.line - current.start
        guard lines.indices.contains(index) else { return (target, named.count != 1) }
        let previous = target.source.split(separator: "\n", omittingEmptySubsequences: false)
        let hits = previous.indices.filter { previous[$0] == lines[index] }
        guard hits.count == 1, let hit = hits.first else { return (target, named.count != 1) }
        return (Focus(before, old, line: target.start + hit), named.count != 1)
    }

    package static func trace(
        root: URL, revision: String, path: String, bytes: [UInt8], line: Int, mode: LanguageMode, limit: Int,
        scope: String = "fn"
    ) throws -> [Event] {
        guard let tip = CommitLog.resolve(repositoryURL: root, revision: revision) else {
            throw GitError.missingPath(revision)
        }
        try Task.checkCancellation()
        guard bytes.count <= 2 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        var focus = try locate(bytes, line: line, mode: mode, file: scope == "file")
        let scope = scope == "fn" && focus.function == nil ? "line" : scope
        var currentPath = path
        var uncertain = false
        var events: [Event] = []
        var retained = 0
        func append(_ sha: String, _ date: Date?, _ title: String, _ detail: String, prior: Focus? = nil) {
            var explanation = title + " · " + detail
            if let prior {
                let diff = DiffCore().compare(left: Array(prior.source.utf8), right: Array(focus.source.utf8))
                if !diff.truncated {
                    explanation = localizedFormat("model.arch.delta", prior.name, focus.name,
                                                  diff.rightMarkers.count, diff.leftMarkers.count)
                }
            }
            retained += focus.source.utf8.count
            let event = Event(
                sha: sha, path: currentPath, line: focus.line, start: focus.start,
                source: focus.source, title: title, detail: focus.name + " · " + detail,
                explanation: explanation, candidate: uncertain, date: date
            )
            if events.last?.sha == sha { events.removeLast() }
            events.append(event)
        }
        let head = try GitBlame.change(repositoryURL: root, sha: tip.fullSHA, path: path).after
        if head != bytes {
            append("", nil, localized("model.arch.worktree"), path)
            guard let head else { return events }
            guard let (old, candidate) = try predecessor(focus, after: bytes, before: head, mode: mode, scope: scope) else {
                events[0].truncated = true
                return events
            }
            focus = old
            uncertain = candidate
            append(tip.fullSHA, tip.date, localized("model.arch.snapshot"), path)
        } else {
            append(tip.fullSHA, tip.date, localized("model.arch.snapshot"), path)
        }
        var cursor: String? = tip.fullSHA
        var remaining = limit
        while let sha = cursor, remaining > 0 {
            try Task.checkCancellation()
            let page = try ArchaeologyGit.page(root: root, revision: sha, path: currentPath, limit: min(remaining, 64))
            remaining -= page.scanned
            for change in page.changes {
                try Task.checkCancellation()
                if retained >= 16 * 1024 * 1024 || events.count >= 512 {
                    events[events.count - 1].truncated = true
                    return events
                }
                guard let after = change.after else { throw GitError.missingPath(currentPath) }
                guard let before = change.before else {
                    append(change.sha, change.date, localized("model.arch.boundary"), change.summary)
                    return events
                }
                guard let (old, candidate) = try predecessor(focus, after: after, before: before, mode: mode, scope: scope) else {
                    append(change.sha, change.date, localized("model.arch.boundary"), change.summary)
                    let inserted = scope == "line" && DiffCore().compare(left: before, right: after)
                        .rightMarkers[focus.line] == .added
                    events[events.count - 1].truncated = !inserted
                    return events
                }
                if (scope != "line" && old.source != focus.source) || currentPath != change.oldPath || candidate {
                    let title: String
                    if scope == "line" && candidate { title = localized("model.arch.line") }
                    else if candidate { title = localized("model.arch.rename") }
                    else if currentPath != change.oldPath { title = localized("model.arch.move") }
                    else if old.function?.signatureFingerprint != focus.function?.signatureFingerprint {
                        title = localized("model.arch.signature")
                    } else { title = localized("model.arch.changed") }
                    append(change.sha, change.date, title, change.summary, prior: old)
                }
                uncertain = uncertain || candidate || currentPath != change.oldPath
                focus = old
                currentPath = change.oldPath
            }
            cursor = page.next
        }
        events[events.count - 1].truncated = cursor != nil
        events[events.count - 1].canExpand = cursor != nil
        return events
    }
}
