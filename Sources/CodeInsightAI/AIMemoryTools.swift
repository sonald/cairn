import CodeInsightCore
import CodeInsightGit
import Foundation

/// What the log says once its corrections and retractions are applied, newest first.
package struct AIMemoryContents {
    package private(set) var notes: [(record: AIMemory.Record, note: AIMemory.Note)] = []
    package private(set) var turns: [(record: AIMemory.Record, turn: AIMemory.Turn)] = []
    /// The older versions of a note that was corrected, by the newer one's ID. They are shown
    /// nowhere, and go when it is deleted.
    private var corrected: [String: String] = [:]

    package init(_ records: [AIMemory.Record]) {
        var out = Set<String>()
        for record in records.reversed() {
            switch record.content {
            case .turn(let turn): turns.append((record, turn))
            case .note(let note):
                notes.append((record, note))
                if let replaced = note.replaces, replaced.because == .wrong {
                    out.insert(replaced.id)
                    corrected[record.id] = replaced.id
                }
            case .retract(let id): out.insert(id)
            }
        }
        notes.removeAll { out.contains($0.record.id) }
    }

    /// The note with all it corrected: what deleting it takes out, or an older version would show again.
    package func versions(of id: String) -> Set<String> {
        var ids: Set = [id], last = id
        while let older = corrected[last], ids.insert(older).inserted { last = older }
        return ids
    }
}

/// The `recall` and `remember` tools. What they give is JSON: a note may repeat text from a file
/// or a page, and that is content, whoever kept it.
extension AIMemory {
    package static let maxTitle = 80, maxText = 1_500
    static let maxCites = 8, maxCode = 8 << 10
    /// Of what one answer cites.
    static let maxAnswerCode = 64 << 10
    /// The longest function a cite is widened to.
    static let maxFunction = 200
    static let maxCatalogue = 60
    static let maxFound = 8
    /// Of an earlier answer, unless it was asked for by its ID.
    static let maxAnswer = 1_500
    /// Named in the system prompt as matching the question.
    static let maxMatching = 5
    static let maxCodeLines = 40

    static var specs: [[String: Any]] {
        func text(_ description: String) -> [String: Any] { ["type": "string", "description": description] }
        return [
            [
                "name": "recall",
                "description": "Find what earlier questions about this project left: notes, and the questions with their answers. Up to \(maxFound) that match the words of query come back, best first. A note says who wrote it (reader is the user), at which commit, and whether it holds here: holds when the code it cites reads the same in this snapshot, changed when some of it does not, gone when none of it is left; and for each cite its place in this snapshot (was_at: in the version it was written at), with a diff where it changed. An earlier answer names places of its own version and has the same standing and cites, without the diffs, unless it is about past versions. With an id as query, that one whole. Without query, a list of what there is, up to \(maxCatalogue) lines.",
                "schema": [
                    "type": "object",
                    "properties": ["query": text("Words to look for, or the id of a note or question.")],
                    "additionalProperties": false,
                ] as [String: Any],
            ],
            [
                "name": "remember",
                "description": "Keep a note for later questions about this project. Cairn stores the cited code with it, widened to the function around the lines, and compares it with the snapshot of each later question; a note without cites counts as true of every version. The user sees all notes and can change them.",
                "schema": [
                    "type": "object",
                    "properties": [
                        "title": text("What it says, in one line of up to \(maxTitle) characters."),
                        "text": text("The finding, up to \(maxText) characters."),
                        "cites": [
                            "type": "array", "items": ["type": "string"],
                            "description": "The code it is about, up to \(maxCites) places of this snapshot, each as path:line or path:start-end.",
                        ] as [String: Any],
                        "replaces": text("The id of a note this one takes the place of."),
                        "because": [
                            "type": "string", "enum": ["wrong", "changed"],
                            "description": "With replaces: wrong takes the older note out everywhere; changed keeps it for the versions its code is in.",
                        ] as [String: Any],
                    ],
                    "required": ["title", "text"], "additionalProperties": false,
                ] as [String: Any],
            ],
        ]
    }

    /// The part of the system prompt about them: what Cairn counted and found, and the rules; never a note's own words.
    func rules(in snapshot: AISnapshot) async -> String {
        let contents = AIMemoryContents(records())
        var check = AIMemoryCheck(snapshot)
        let counts = Dictionary(contents.notes.map { (check.standing(of: $0.note), 1) }, uniquingKeysWith: +)
        let matching: [String] = question.allSatisfy(\.isWhitespace) ? [] : findings(question, in: contents).prefix(Self.maxMatching).map { finding in
            switch finding {
            case .note(let record, let note): "\(record.id) (note, \(check.standing(of: note).rawValue))"
            case .turn(let record, let turn):
                "\(record.id) (earlier question" + (Self.compared(turn).map { ", " + check.standing(of: $0).rawValue } ?? "") + ")"
            }
        }
        return """
        recall finds what earlier questions about this project settled, at this version and at others; \
        remember keeps a finding for later ones. Keep what would save real work next time and that the code \
        alone does not say quickly. Where a finding holds, the code it cites reads the same here: you can \
        answer from it and cite the places it gives without reading them again. Read what changed, what it \
        leaves open, and what it says beyond its code, such as that nothing else does something. It can be \
        wrong; where the code says otherwise, the code is right. When a note was wrong, replace it with \
        because "wrong"; when the code has changed since, with because "changed". Kept so far: notes that \
        hold at this version: \(counts[.holds] ?? 0); notes whose code is different here: \
        \((counts[.changed] ?? 0) + (counts[.gone] ?? 0)); earlier questions: \(contents.turns.count). By their \
        words these match the question, best first: \(matching.isEmpty ? "none" : matching.joined(separator: ", ")).
        """
    }

    // MARK: recall

    private enum Finding { case note(Record, Note), turn(Record, Turn) }

    private static func id(_ finding: Finding) -> String {
        switch finding {
        case .note(let record, _), .turn(let record, _): record.id
        }
    }

    /// How much of a finding is told: a line of the list, the start of an answer, or all of it.
    private enum Extent { case line, start, whole }

    /// What matches, best first; without a query everything, newest first.
    private func findings(_ query: String, in contents: AIMemoryContents) -> [Finding] {
        // The model knows its own conversation.
        let all = contents.notes.map { Finding.note($0.record, $0.note) }
            + contents.turns.filter { $0.turn.conversation != conversation }.map { .turn($0.record, $0.turn) }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return all }
        if let one = all.first(where: { Self.id($0) == query }) { return [one] }
        return Self.ranked(query, among: all.map { finding in
            switch finding {
            case .note(_, let note): (note.title, ([note.text] + note.cites.flatMap { [$0.path, $0.symbol ?? ""] }).joined(separator: "\n"))
            case .turn(_, let turn): (turn.question, [turn.selection?.path ?? "", turn.answer].joined(separator: "\n"))
            }
        }).map { all[$0] }
    }

    /// For a script: everything that matches, whole.
    func found(_ query: String?, in snapshot: AISnapshot) -> [[String: Any]] {
        let query = query ?? "", isList = query.allSatisfy(\.isWhitespace)
        var check = AIMemoryCheck(snapshot)
        return findings(query, in: AIMemoryContents(records())).map { Self.entry($0, isList ? .line : .whole, &check, in: snapshot) }
    }

    func recall(_ query: String?, in snapshot: AISnapshot) throws -> AITools.Outcome {
        let query = query ?? "", isList = query.allSatisfy(\.isWhitespace)
        let found = findings(query, in: AIMemoryContents(records()))
        let isNamed = found.first.map { Self.id($0) == query.trimmingCharacters(in: .whitespacesAndNewlines) } ?? false
        guard !found.isEmpty else {
            return AITools.Outcome(output: isList ? "nothing is kept for this project yet"
                : "nothing kept matches \"\(query)\"; recall() without a query lists what there is", count: 0)
        }
        var check = AIMemoryCheck(snapshot), lines: [String] = [], size = 0
        for finding in found.prefix(isList ? Self.maxCatalogue : Self.maxFound) {
            let entry = Self.entry(finding, isList ? .line : isNamed ? .whole : .start, &check, in: snapshot)
            let line = String(decoding: try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
            size += line.utf8.count
            // Always one, however long.
            if size > 24_000, !lines.isEmpty { break }
            lines.append(line)
        }
        if lines.count < found.count {
            lines.append("… \(found.count - lines.count) more; " + (isList ? "a query finds them" : "a narrower query, or an id from the list recall() gives, shows them"))
        }
        return AITools.Outcome(output: lines.joined(separator: "\n"), count: found.count)
    }

    private static func entry(_ finding: Finding, _ extent: Extent, _ check: inout AIMemoryCheck, in snapshot: AISnapshot) -> [String: Any] {
        switch finding {
        case .note(let record, let note):
            var entry: [String: Any] = ["id": record.id, "title": note.title, "standing": check.standing(of: note).rawValue]
            guard extent != .line else { return entry }
            entry.merge(["text": note.text, "by": record.by.rawValue, "date": AITools.day(record.date), "at": note.at.name]) { $1 }
            if let replaced = note.replaces { entry["replaces"] = replaced.id }
            entry["cites"] = note.cites.map { item($0, isWhole: true, &check, in: snapshot) }
            return entry
        case .turn(let record, let turn):
            var entry: [String: Any] = ["id": record.id, "question": extent == .line ? cut(turn.question, 120) : turn.question, "date": AITools.day(record.date)]
            guard extent != .line else { return entry }
            entry["answer"] = extent == .whole ? turn.answer : cut(turn.answer, maxAnswer)
            entry["at"] = turn.at.name
            if let selection = turn.selection { entry["about"] = place(selection.path, selection.line, selection.endLine) }
            if let cites = compared(turn) {
                entry["standing"] = check.standing(of: cites).rawValue
                entry["cites"] = cites.map { item($0, isWhole: extent == .whole, &check, in: snapshot) }
            }
            return entry
        }
    }

    /// What an answer cites, where there is something to compare.
    private static func compared(_ turn: Turn) -> [Cite]? { turn.cites.flatMap { $0.isEmpty ? nil : $0 } }

    /// `isWhole`: with what is different. An answer names the places of its own version, so each
    /// that moved says where it was.
    private static func item(_ cite: Cite, isWhole: Bool, _ check: inout AIMemoryCheck, in snapshot: AISnapshot) -> [String: Any] {
        var item: [String: Any] = ["symbol": cite.symbol ?? NSNull()]
        switch check.place(of: cite) {
        case .same(let path, let line, let endLine):
            item["standing"] = "holds"
            item["place"] = place(path, line, endLine)
        case .changed(let path, let line, let endLine):
            item["standing"] = "changed"
            item["place"] = place(path, line, endLine)
            if isWhole { item["diff"] = check.difference(from: cite, limit: maxCodeLines)?.joined(separator: "\n") ?? "" }
        case .gone:
            item["standing"] = "gone"
            // The reader may have taken the file out of the project since.
            if isWhole, !snapshot.withholds(cite.path) { item["code"] = cut(AIMemoryCheck.lines(Array(cite.code.utf8)), maxCodeLines) }
        }
        if item["place"] as? String != cite.place { item["was_at"] = cite.place }
        return item
    }

    private static func cut(_ text: String, _ limit: Int) -> String {
        text.count > limit ? text.prefix(limit) + "… (cut)" : text
    }

    private static func cut(_ lines: [String], _ limit: Int) -> String {
        (lines.count > limit ? lines.prefix(limit) + ["… \(lines.count - limit) more lines"] : lines).joined(separator: "\n")
    }

    /// The texts that have words of `query`, those with the rarer ones and more of them first; ties
    /// stay in order. Chinese and Japanese have no spaces, so there each pair of characters is a word.
    static func ranked(_ query: String, among texts: [(title: String, text: String)]) -> [Int] {
        func isIdeograph(_ character: Character) -> Bool {
            character.unicodeScalars.first.map { $0.properties.isIdeographic || (0x3040...0x30FF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value) } ?? false
        }
        var words = Set<String>()
        for word in query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            var rest = word[...]
            while let first = rest.first {
                let run = rest.prefix { isIdeograph($0) == isIdeograph(first) }
                rest = rest.dropFirst(run.count)
                if isIdeograph(first), run.count > 1 {
                    for pair in zip(run, run.dropFirst()) { words.insert(String([pair.0, pair.1])) }
                } else {
                    words.insert(String(run))
                }
            }
        }
        // They are looked for inside longer words, where "it" and "to" are everywhere.
        let longer = words.filter { $0.count > 2 || isIdeograph($0.first!) }
        if !longer.isEmpty { words = longer }
        let texts = texts.map { ($0.title.lowercased(), $0.text.lowercased()) }
        var scores = Array(repeating: 0.0, count: texts.count)
        for word in words {
            let hits = texts.map { title, text in title.contains(word) ? 1.5 : text.contains(word) ? 1 : 0 }
            let matching = hits.count { $0 > 0 }
            guard matching > 0 else { continue }
            let weight = log(1 + Double(texts.count) / Double(matching))
            for (at, hit) in hits.enumerated() { scores[at] += hit * weight }
        }
        // One common word in passing is not a match when others have the rest.
        let least = (scores.max() ?? 0) / 4
        return scores.indices.filter { scores[$0] > 0 && scores[$0] >= least }.sorted { (scores[$1], $0) < (scores[$0], $1) }
    }

    // MARK: remember

    func remember(_ arguments: AITools.Arguments, in snapshot: AISnapshot) throws -> AITools.Outcome {
        func value(_ key: String) -> String? {
            let text = arguments.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : text
        }
        let title = value("title") ?? "", text = value("text") ?? ""
        try Self.check(title: title, text: text)
        let places = arguments.values["cites"] as? [String] ?? value("cites").map { [$0] } ?? []
        guard places.count <= Self.maxCites else { throw AIToolError("\(places.count) cites; a note takes up to \(Self.maxCites)") }
        let cites = try places.map { try Self.cite($0, in: snapshot) }
        let notes = AIMemoryContents(records()).notes
        var replaces: Note.Replaced?
        if let id = value("replaces") {
            guard let old = notes.first(where: { $0.record.id == id }) else { throw AIToolError("there is no note \(id)") }
            guard let because = value("because").flatMap(Note.Because.init) else {
                throw AIToolError("replaces needs because: \"wrong\" or \"changed\"")
            }
            if because == .wrong, old.record.by == .reader {
                throw AIToolError("the user wrote \(id), so only the user takes it out; say in your answer what is wrong with it")
            }
            replaces = .init(id: id, because: because)
        } else if let same = notes.first(where: { $0.note.title == title }) {
            throw AIToolError("\(same.record.id) has this title already; replace it, or say in the title what is different")
        }
        let record = Record(by: .model, .note(Note(title: title, text: text, at: .current(in: snapshot), cites: cites, turn: turn, replaces: replaces)))
        try append(record)
        let kept = cites.map { $0.place + ($0.symbol.map { " (\($0))" } ?? "") }
        return AITools.Outcome(output: "kept as \(record.id)" + (kept.isEmpty ? ", with no code cited" : ", with the code of " + kept.joined(separator: ", ")), count: cites.count)
    }

    package static func check(title: String, text: String) throws {
        guard !title.isEmpty, !text.isEmpty else { throw AIToolError("a note needs a title and a text") }
        guard title.count <= maxTitle, !title.contains(where: \.isNewline) else {
            throw AIToolError("the title is \(title.count) characters; it is one line of up to \(maxTitle)")
        }
        guard text.count <= maxText else { throw AIToolError("the text is \(text.count) characters; it is up to \(maxText)") }
    }

    /// The code `answer` cites, each place once; nil when it cannot all be kept.
    static func cites(in answer: String, _ snapshot: AISnapshot) -> [Cite]? {
        var cites: [Cite] = [], size = 0
        for match in AIAnswerCheck.citation.matches(in: answer, range: NSRange(location: 0, length: (answer as NSString).length)) {
            let cited = (answer as NSString).substring(with: match.range)
            // `127.0.0.1:8080` and the like are no code.
            guard snapshot.resolve(cited: (answer as NSString).substring(with: match.range(at: 1))) != nil else { continue }
            guard let cite = try? cite(cited, in: snapshot) else { return nil }
            guard !cites.contains(where: { $0.place == cite.place }) else { continue }
            size += cite.code.utf8.count
            guard size <= maxAnswerCode else { return nil }
            cites.append(cite)
        }
        return cites
    }

    /// The code at `path:line` or `path:start-end`, widened to the function around it: a line on
    /// its own says little about whether what a note says still holds.
    static func cite(_ raw: String, in snapshot: AISnapshot) throws -> Cite {
        guard let match = raw.trimmingCharacters(in: .whitespaces).wholeMatch(of: /(.+?):(\d+)(?:\s*[-–]\s*(\d+))?/), let start = Int(match.2),
              let end = match.3.map({ Int($0) }) ?? start
        else { throw AIToolError("\"\(raw)\" is not path:line or path:start-end") }
        let path = try AITools.file(String(match.1), in: snapshot)
        let bytes = try snapshot.bytes(of: path)
        if bytes.prefix(8_192).contains(0) { throw AIToolError("\(path) is a binary file") }
        let lines = AIMemoryCheck.lines(bytes)
        guard start >= 1, start <= end, end <= lines.count else { throw AIToolError("\(path) has \(lines.count) lines; \(raw) is not in it") }
        func code(_ lines: ArraySlice<String>) -> String? {
            let code = lines.joined(separator: "\n")
            return code.utf8.count <= maxCode ? code : nil
        }
        func cite(_ range: ClosedRange<Int>, _ code: String, _ symbol: String?, _ kind: String?) -> Cite {
            Cite(path: path, line: range.lowerBound, endLine: range.upperBound, symbol: symbol, kind: kind, code: code, fileHash: hash(bytes))
        }
        // Files without an index have no declarations to widen to.
        let around = ((try? AITools.declarations(in: path, snapshot).items) ?? []).filter { item in
            item.lines.contains(start) && item.lines.contains(end) && item.lines.upperBound <= lines.count
                && (item.lines == start...end || item.lines.count <= maxFunction && ["fn", "function", "method"].contains(item.kind))
        }.min { $0.lines.count < $1.lines.count }
        if let around, let code = code(lines[around.lines.lowerBound - 1..<around.lines.upperBound]) {
            return cite(around.lines, code, around.name, around.kind)
        }
        guard let code = code(lines[start - 1..<end]) else { throw AIToolError("\(raw) is more than \(maxCode >> 10) KB of code; cite fewer lines") }
        return cite(start...end, code, nil, nil)
    }
}

extension AIMemory.Version {
    /// The version `snapshot` shows.
    static func current(in snapshot: AISnapshot) -> Self {
        if let revision = snapshot.revision { return Self(commit: revision) }
        guard snapshot.hasGit else { return Self() }
        let changed = try? GitChanges.compare(
            repositoryURL: snapshot.root, base: nil, target: .workingTree, fileLimit: 1, lineLimit: 0, textOf: { _, _ in false }).fileCount
        return Self(commit: CommitLog.resolve(repositoryURL: snapshot.root, revision: "HEAD")?.fullSHA, dirty: changed != 0)
    }

    /// As the model reads it.
    var name: String {
        (commit.map { "commit \($0.prefix(12))" } ?? "no commit") + (dirty ? " with uncommitted changes" : "")
    }
}
