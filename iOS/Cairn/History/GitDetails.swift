import CodeInsightCore
import CodeInsightGit
import CodeInsightReaderCore
import SwiftUI

/// Both sides are captured once. Switching files must not silently compare
/// newer working-tree contents to the commit selected in this sheet.
private struct GitComparison: Sendable {
    let left: CommitSnapshot?
    let right: any Snapshot
    let paths: [String]
    let added: Set<String>
    let removed: Set<String>
    let unchanged: Set<String>

    init(left: CommitSnapshot?, right: any Snapshot, rules: ProjectPathRules) {
        self.left = left
        self.right = right
        let workingTree = right is WorktreeSnapshot
        let unreadable = Set(right.unreadablePaths)
        func manifest(_ snapshot: (any Snapshot)?) -> [String: ContentID] {
            var entries: [String: ContentID] = [:]
            for file in snapshot?.listFiles() ?? [] where file.fileMode.isRegularFile {
                // Tracked dependencies skipped by the worktree walk aren't deletions.
                if workingTree && rules.verdict(for: file.path, isDirectory: false).isExcluded { continue }
                if !unreadable.isEmpty {
                    var path = file.path
                    while !path.isEmpty && !unreadable.contains(path) {
                        path = (path as NSString).deletingLastPathComponent
                    }
                    if !path.isEmpty { continue }
                }
                entries[file.path] = file.contentID
            }
            return entries
        }
        let before = manifest(left)
        let after = manifest(right)
        added = Set(after.keys).subtracting(before.keys)
        removed = Set(before.keys).subtracting(after.keys)
        let same = Set(before.keys.filter { before[$0] == after[$0] })
        unchanged = same
        paths = Set(before.keys).union(after.keys).subtracting(same).sorted()
    }

    var leftSHA: String? { left?.commitOID.hex }
    var rightSHA: String? { (right as? CommitSnapshot)?.commitOID.hex }

    func contents(_ path: String) throws -> (left: [UInt8]?, right: [UInt8]?) {
        guard unchanged.contains(path) || paths.contains(path) else { throw GitError.missingPath(path) }
        func read(_ snapshot: (any Snapshot)?) throws -> [UInt8]? {
            guard let snapshot else { return nil }
            return try snapshot.readBytes(path: path)
        }
        return try (added.contains(path) ? nil : read(left), removed.contains(path) ? nil : read(right))
    }
}

struct GitDetails: View {
    let root: URL
    let path: String?
    let commit: CommitInfo
    let snapshot: (any Snapshot)?
    let rules: ProjectPathRules
    let base: CommitInfo?
    let open: (String, String?, Int) -> Void
    let switchSnapshot: (String?) -> Void
    let setBase: () -> Void

    private enum Mode { case parent, current, selected }
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode?
    @State private var comparison: GitComparison?
    @State private var selectedPath: String?
    @State private var problem: String?
    @State private var message: String?
    @State private var showFiles = false
    @State private var filter = ""

    private var zh: Bool { locale.language.languageCode == "zh" }
    private var currentSHA: String? { (snapshot as? CommitSnapshot)?.commitOID.hex }
    private var choice: Mode { mode ?? (base == nil ? .parent : .selected) }
    private var current: String { currentSHA.map { String($0.prefix(7)) } ?? (zh ? "工作区" : "Working tree") }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                Section {
                    Text(message ?? commit.summary).textSelection(.enabled)
                    Text(commit.authorName + " · " + commit.date.formatted()).font(.caption)
                    Text(commit.fullSHA).font(.caption.monospaced()).textSelection(.enabled)
                    Button { switchSnapshot(commit.fullSHA) } label: {
                        Label(zh ? "浏览此快照" : "Browse snapshot", systemImage: "folder")
                    }
                    Button {
                        setBase()
                        dismiss()
                    } label: {
                        Label(zh ? "设为比较基准" : "Use as comparison base", systemImage: "arrow.left.arrow.right")
                    }
                }
                Section {
                    Picker(zh ? "比较" : "Compare", selection: Binding(get: { choice }, set: { mode = $0 })) {
                        Text(zh ? "此提交的改动" : "Commit changes").tag(Mode.parent)
                        if let base { Text(base.shortSHA + " → " + commit.shortSHA).tag(Mode.selected) }
                        if snapshot != nil && currentSHA != commit.fullSHA {
                            Text(commit.shortSHA + " → " + current).tag(Mode.current)
                        }
                    }
                    if let problem {
                        Text(problem).foregroundStyle(.secondary)
                    } else if let comparison {
                        Button {
                            filter = ""
                            showFiles = true
                        } label: {
                            HStack {
                                Label(zh ? "变更文件" : "Changed files", systemImage: "doc.on.doc")
                                Spacer()
                                Text("\(comparison.paths.count)").monospacedDigit()
                                Image(systemName: "chevron.right").font(.caption)
                            }
                        }
                        .disabled(comparison.paths.isEmpty && path == nil)
                        if !comparison.right.unreadablePaths.isEmpty {
                            Text(zh ? "已略过无法读取的路径。" : "Unreadable paths were skipped.").font(.caption)
                        }
                    } else {
                        ProgressView()
                    }
                }
                if let comparison, let selectedPath {
                    GitFileDiff(path: selectedPath, comparison: comparison, open: open, proxy: proxy)
                        .id([selectedPath, comparison.leftSHA, comparison.rightSHA])
                }
            }
            .navigationTitle(commit.shortSHA)
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showFiles) {
                if let comparison { fileList(comparison) }
            }
            .task(id: choice) { await load() }
        }
    }

    private func fileList(_ pair: GitComparison) -> some View {
        NavigationStack {
            List {
                if let path, pair.unchanged.contains(path), filter.isEmpty {
                    Section(zh ? "当前文件" : "Current file") {
                        Button(path) { choose(path) }
                    }
                }
                ForEach(pair.paths.filter { filter.isEmpty || $0.localizedCaseInsensitiveContains(filter) }, id: \.self) { file in
                    Button { choose(file) } label: {
                        HStack {
                            if pair.added.contains(file) {
                                Image(systemName: "plus.circle").foregroundStyle(.green)
                            } else if pair.removed.contains(file) {
                                Image(systemName: "minus.circle").foregroundStyle(.red)
                            } else {
                                Image(systemName: "circle.lefthalf.filled").foregroundStyle(.orange)
                            }
                            Text(file).font(.callout.monospaced()).foregroundStyle(.primary)
                            if selectedPath == file { Spacer(); Image(systemName: "checkmark") }
                        }
                    }
                }
            }
            .navigationTitle(zh ? "变更文件" : "Changed files")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $filter, prompt: zh ? "按路径筛选" : "Filter paths")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .toolbar { Button(zh ? "关闭" : "Close") { showFiles = false } }
        }
    }

    private func choose(_ path: String) {
        selectedPath = path
        showFiles = false
    }

    private func load() async {
        comparison = nil
        problem = nil
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                [root, commit, base, rules, snapshot, choice, path] in
                func capture(_ sha: String) throws -> CommitSnapshot {
                    if let current = snapshot as? CommitSnapshot, current.commitOID.hex == sha { return current }
                    return try CommitSnapshot(repositoryURL: root, revision: sha, pathRules: rules)
                }
                let selected = try capture(commit.fullSHA)
                let pair: GitComparison
                if choice == .current, let snapshot {
                    pair = GitComparison(left: selected, right: snapshot, rules: rules)
                } else {
                    let parent = try choice == .selected ? base : CommitLog(
                        repositoryURL: root, after: commit.fullSHA, pageSize: 1
                    ).commits.first
                    pair = GitComparison(left: try parent.map { try capture($0.fullSHA) }, right: selected, rules: rules)
                }
                var message: String?
                if choice == .parent, let file = path ?? pair.paths.first {
                    message = try? GitBlame.change(repositoryURL: root, sha: commit.fullSHA, path: file).message
                }
                return (pair, message)
            }.value
            guard !Task.isCancelled else { return }
            let pair = result.0
            if let full = result.1 { message = full }
            let preferred = selectedPath ?? path
            selectedPath = preferred.flatMap { pair.paths.contains($0) || pair.unchanged.contains($0) ? $0 : nil }
                ?? pair.paths.first
            comparison = pair
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }
}

private struct GitFileDiff: View {
    let path: String
    let comparison: GitComparison
    let open: (String, String?, Int) -> Void
    let proxy: ScrollViewProxy

    @Environment(\.locale) private var locale
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var left: [UInt8]?
    @State private var right: [UInt8]?
    @State private var diff: DiffCore.Result?
    @State private var functions: [DiffCore.FunctionChange] = []
    @State private var problem: String?

    private var zh: Bool { locale.language.languageCode == "zh" }

    var body: some View {
        Section(path) {
            HStack {
                if !comparison.added.contains(path), let sha = comparison.leftSHA {
                    Button("← " + String(sha.prefix(7))) { open(path, sha, 1) }
                }
                Spacer()
                if !comparison.removed.contains(path) {
                    let label = comparison.rightSHA.map { String($0.prefix(7)) } ?? (zh ? "工作区" : "Working tree")
                    Button(label + " →") { open(path, comparison.rightSHA, 1) }
                }
            }
            .buttonStyle(.bordered)
            .task { if diff == nil { await compare() } }
            if let problem {
                Text(problem)
            } else if let diff {
                if diff.truncated {
                    Text(zh ? "差异过大，无法显示" : "Too large to compare")
                } else if diff.hunks.isEmpty {
                    Text(zh ? "没有文本差异" : "No text changes")
                }
                if !functions.isEmpty {
                    DisclosureGroup(zh ? "函数变更" : "Function changes") {
                        ForEach(functions.map { ([$0.leftRange, $0.rightRange], $0) }, id: \.0) { _, function in
                            Button(functionLabel(function) + " · " + function.displayName) {
                                if let target = diff.hunks.firstIndex(where: { hunk in
                                    hunk.lines.contains { matches($0, function) }
                                }) {
                                    jump(target)
                                }
                            }
                        }
                    }
                }
            } else {
                ProgressView()
            }
        }
        if let diff {
            ForEach(Array(zip(diff.hunks.indices, diff.hunks)), id: \.0) { index, hunk in
                Section {
                    ForEach(hunk.lines.map { ([$0.leftLine, $0.rightLine], $0) }, id: \.0) { _, line in
                        if sizeClass == .regular {
                            HStack(alignment: .top, spacing: 0) {
                                side(line.leftLine, comparison.leftSHA, line.kind == .removed ? "−" : " ", source(line))
                                Divider()
                                side(line.rightLine, comparison.rightSHA, line.kind == .added ? "+" : " ", source(line))
                            }
                            .listRowInsets(EdgeInsets())
                        } else {
                            diffRow(line)
                        }
                    }
                } header: {
                    HStack {
                        Text("@@ \(index + 1) / \(diff.hunks.count)")
                        Spacer()
                        if diff.hunks.count > 1 {
                            Button { jump((index + diff.hunks.count - 1) % diff.hunks.count) } label: {
                                Image(systemName: "chevron.up").frame(width: 44, height: 44)
                            }.accessibilityLabel(zh ? "上一处" : "Previous change")
                            Button { jump((index + 1) % diff.hunks.count) } label: {
                                Image(systemName: "chevron.down").frame(width: 44, height: 44)
                            }.accessibilityLabel(zh ? "下一处" : "Next change")
                        }
                    }.id(index)
                }
            }
        }
    }

    private func jump(_ target: Int) {
        withAnimation { proxy.scrollTo(target, anchor: .top) }
    }

    private func matches(_ line: DiffCore.Line, _ function: DiffCore.FunctionChange) -> Bool {
        if line.kind == .added, let range = function.rightRange, let bytes = line.rightByteRange {
            return bytes.overlaps(Int(range.lowerBound)..<Int(range.upperBound))
        }
        if line.kind == .removed, let range = function.leftRange, let bytes = line.leftByteRange {
            return bytes.overlaps(Int(range.lowerBound)..<Int(range.upperBound))
        }
        return false
    }

    private func functionLabel(_ function: DiffCore.FunctionChange) -> String {
        switch function.kind {
        case .added: return zh ? "新增" : "Added"
        case .removed: return zh ? "移除" : "Removed"
        case .bodyChanged: return zh ? "函数体" : "Body"
        case .signatureChanged: return zh ? "签名" : "Signature"
        }
    }

    private func side(_ number: Int?, _ sha: String?, _ marker: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            if let number {
                Button { open(path, sha, number) } label: {
                    Text("\(number) \(marker)").frame(minWidth: 45, minHeight: 44, alignment: .trailing)
                }.buttonStyle(.borderless)
                Text(value).textSelection(.enabled).padding(.vertical, 8)
            }
        }
        .font(.caption.monospaced())
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(marker == "+" ? Color.green.opacity(0.14) : marker == "−" ? Color.red.opacity(0.14) : .clear)
    }

    private func diffRow(_ line: DiffCore.Line) -> some View {
        let color: Color = line.kind == .added ? .green : line.kind == .removed ? .red : .clear
        let marker = line.kind == .added ? "+" : line.kind == .removed ? "−" : " "
        let number = line.rightLine ?? line.leftLine ?? 0
        return HStack(alignment: .top, spacing: 6) {
            Button {
                open(path, line.rightLine == nil ? comparison.leftSHA : comparison.rightSHA, number)
            } label: {
                Text("\(number) \(marker)").frame(minWidth: 45, minHeight: 32, alignment: .trailing)
            }.buttonStyle(.borderless)
            Text(source(line)).textSelection(.enabled)
        }
        .font(.caption.monospaced())
        .listRowBackground(color.opacity(0.14))
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 3, leading: 6, bottom: 3, trailing: 6))
    }

    private func source(_ line: DiffCore.Line) -> String {
        guard let bytes = line.rightLine == nil ? left : right,
              let range = line.rightByteRange ?? line.leftByteRange, range.upperBound <= bytes.count else { return "" }
        return String(decoding: bytes[range], as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    private func compare() async {
        problem = nil
        do {
            let result = try await Task.detached(priority: .userInitiated) { [path, comparison] in
                let pair = try comparison.contents(path)
                let left = pair.left ?? []
                let right = pair.right ?? []
                guard !left.contains(0), !right.contains(0), String(bytes: left, encoding: .utf8) != nil,
                      String(bytes: right, encoding: .utf8) != nil else { throw CocoaError(.fileReadInapplicableStringEncoding) }
                let core = DiffCore()
                let result = core.compare(left: left, right: right)
                var changes: [DiffCore.FunctionChange] = []
                let js = ["js", "jsx", "mjs", "cjs"].contains((path as NSString).pathExtension.lowercased())
                if !result.hunks.isEmpty, let mode = js ? LanguageMode(language: .javascript) : LanguageMode.classify(path: path) {
                    changes = (try? core.functionChanges(left: left, right: right, languageMode: mode)) ?? []
                }
                return (pair.left, pair.right, result, changes)
            }.value
            guard !Task.isCancelled else { return }
            (left, right, diff, functions) = result
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }
}
