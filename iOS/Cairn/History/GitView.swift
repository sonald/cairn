import CodeInsightCore
import CodeInsightGit
import SwiftUI

struct GitView: View {
    let root: URL
    let path: String?
    let open: (String, String?, Int) -> Void
    let switchSnapshot: (String?) -> Void
    let snapshot: (any Snapshot)?
    let rules: String
    private var revision: String? { (snapshot as? CommitSnapshot)?.commitOID.hex }
    var currentText: String? = nil

    @Environment(\.locale) private var locale
    @State private var commits: [CommitInfo] = []
    @State private var refs: [(name: String, sha: String, isTag: Bool)] = []
    @State private var branch: String?
    @State private var start = "HEAD"
    @State private var cursor: String?
    @State private var query = ""
    @State private var resolved: CommitInfo?
    @State private var base: CommitInfo?
    @State private var loading = true
    @State private var hasMore = false
    @State private var problem: String?

    private var zh: Bool { locale.language.languageCode == "zh" }
    private var branchLabel: String {
        if start == "HEAD" { return branch ?? "HEAD" }
        return refs.first { $0.sha == start }?.name ?? String(start.prefix(10))
    }

    private var results: [CommitInfo] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows = term.isEmpty ? commits : commits.filter { commit in
            commit.fullSHA.hasPrefix(term.lowercased())
                || ([commit.summary, commit.authorName] + commit.branchNames + commit.tagNames)
                    .contains { $0.localizedCaseInsensitiveContains(term) }
        }
        if let resolved, !term.isEmpty || !rows.contains(where: { $0.fullSHA == resolved.fullSHA }) {
            rows.removeAll { $0.fullSHA == resolved.fullSHA }
            rows.insert(resolved, at: 0)
        }
        return rows
    }

    var body: some View {
        List {
            Section {
                Button { switchSnapshot(nil) } label: {
                    HStack {
                        Label(zh ? "工作区" : "Working tree", systemImage: "folder")
                        Spacer()
                        if revision == nil { Image(systemName: "checkmark") }
                    }
                }
                if let base {
                    Button { self.base = nil } label: {
                        Label((zh ? "取消比较基准 " : "Clear comparison base ") + base.shortSHA,
                              systemImage: "xmark.circle")
                    }
                }
                if let path, let currentText {
                    NavigationLink {
                        GitBlameList(root: root, file: path, revision: revision, text: currentText, row: link)
                    } label: {
                        Label(zh ? "逐行追溯" : "Line history", systemImage: "clock.arrow.circlepath")
                    }
                }
            } footer: {
                if let path { Text(path) }
                if base != nil {
                    Text(zh ? "选择另一个提交进行比较。" : "Select another commit to compare.")
                }
            }

            Section {
                if !refs.isEmpty || start != "HEAD" {
                    Menu {
                        Button("HEAD") { choose("HEAD") }
                        ForEach(refs.map { (($0.isTag ? "tag:" : "branch:") + $0.name, $0) }, id: \.0) { _, ref in
                            Button { choose(ref.sha) } label: {
                                Label(ref.name, systemImage: ref.isTag ? "tag" : "arrow.triangle.branch")
                            }
                        }
                    } label: {
                        Label(branchLabel, systemImage: "arrow.triangle.branch")
                    }
                }
                ForEach(results, id: \.fullSHA) { commit in
                    link(commit)
                        .swipeActions(edge: .leading) {
                            Button(zh ? "设为基准" : "Use as base", systemImage: "arrow.left.arrow.right") {
                                base = commit
                                query = ""
                            }.tint(.indigo)
                        }
                        .contextMenu {
                            Button(zh ? "设为比较基准" : "Use as comparison base") {
                                base = commit
                                query = ""
                            }
                            Button(zh ? "从此版本开始" : "Start at this revision") { choose(commit.fullSHA) }
                            Button(zh ? "复制提交哈希" : "Copy commit hash") {
                                UIPasteboard.general.string = commit.fullSHA
                            }
                            Button(zh ? "浏览此快照" : "Browse snapshot") { switchSnapshot(commit.fullSHA) }
                        }
                }
                if loading {
                    ProgressView()
                } else if hasMore {
                    Button(zh ? "更早的提交" : "Earlier commits") { cursor = commits.last?.fullSHA }
                }
                if let problem {
                    Text(problem).foregroundStyle(.secondary)
                    if start != "HEAD" || cursor != nil {
                        Button(zh ? "返回 HEAD" : "Back to HEAD") { choose("HEAD") }
                    }
                }
            } header: {
                Text(zh ? "提交 · 第一父链" : "Commits · First parent")
            }
        }
        .navigationTitle(zh ? "版本历史" : "Git history")
        .searchable(text: $query, prompt: zh ? "提交、作者、分支或标签" : "Commit, author, branch or tag")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .task(id: [start, cursor]) { await load() }
        .task(id: query) {
            resolved = nil
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let spec = term.isEmpty ? revision : term else { return }
            if !term.isEmpty { try? await Task.sleep(for: .milliseconds(180)) }
            guard !Task.isCancelled else { return }
            let match = await Task.detached { [root] in
                CommitLog.resolve(repositoryURL: root, revision: spec)
            }.value
            if !Task.isCancelled { resolved = match }
        }
        .refreshable {
            if cursor == nil { await load() }
            else { cursor = nil }
        }
    }

    private func choose(_ revision: String) {
        start = revision
        query = ""
        cursor = nil
    }

    private func load() async {
        if let cursor, cursor != commits.last?.fullSHA { return }
        if cursor == nil { commits.removeAll() }
        loading = true
        problem = nil
        hasMore = false
        do {
            let result = try await Task.detached(priority: .userInitiated) { [root, cursor, start] in
                let refs = cursor == nil ? try CommitLog.references(repositoryURL: root) : []
                let branch = cursor == nil ? currentBranchName(repositoryURL: root) : nil
                var first: [CommitInfo] = []
                if cursor == nil && start != "HEAD" {
                    guard let tip = CommitLog.resolve(repositoryURL: root, revision: start) else {
                        throw GitError.missingPath(start)
                    }
                    first.append(tip)
                }
                let page = try CommitLog(repositoryURL: root, after: cursor ?? first.first?.fullSHA, pageSize: 500 - first.count)
                return (refs, branch, first + page.commits, page.hasMore)
            }.value
            guard !Task.isCancelled else { return }
            if cursor == nil { refs = result.0; branch = result.1 }
            commits += result.2
            hasMore = result.3
        } catch {
            guard !Task.isCancelled else { return }
            if case let GitError.git(operation, _, detail) = error,
               operation == "git_repository_open" || operation == "git_revwalk_push_head" {
                problem = (zh ? "此文件夹没有可用的 Git 提交历史。" : "No Git history is available for this folder.") + "\n" + detail
            } else if case GitError.missingPath = error {
                problem = zh ? "无法解析该版本。" : "Unable to resolve this revision."
            } else {
                problem = error.localizedDescription
            }
        }
        loading = false
    }

    private func link(_ commit: CommitInfo) -> some View {
        NavigationLink {
            GitDetails(root: root, path: path, commit: commit, snapshot: snapshot,
                       rules: ProjectPathRules(lines: rules.components(separatedBy: .newlines)),
                       base: base?.fullSHA == commit.fullSHA ? nil : base, open: open,
                       switchSnapshot: switchSnapshot, setBase: { base = commit; query = "" })
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                if !query.isEmpty && resolved?.fullSHA == commit.fullSHA {
                    Text(zh ? "解析结果" : "Resolved revision").font(.caption).foregroundStyle(.tint)
                }
                Text(commit.summary).lineLimit(3)
                HStack {
                    Text(commit.shortSHA).monospaced().foregroundStyle(.tint)
                    Text(commit.authorName).lineLimit(1)
                    Spacer()
                    Text(commit.date, style: .date)
                    if commit.fullSHA == revision { Image(systemName: "checkmark") }
                }.font(.caption).foregroundStyle(.secondary)
                let labels = commit.branchNames + commit.tagNames
                if !labels.isEmpty {
                    Text(labels.joined(separator: " · ")).font(.caption).foregroundStyle(.tint)
                }
            }
        }
    }

}

private struct GitBlameList<Row: View>: View {
    let root: URL
    let file: String
    let revision: String?
    let text: String
    let row: (CommitInfo) -> Row
    @Environment(\.locale) private var locale
    @State private var hunks: [BlameHunk]?
    @State private var lines: [Substring] = []
    @State private var problem: String?

    var body: some View {
        let zh = locale.language.languageCode == "zh"
        List {
            if let hunks {
                if hunks.isEmpty { Text(zh ? "空文件" : "Empty file") }
                ForEach(hunks, id: \.lines) { hunk in
                    Section("L\(hunk.lines.lowerBound)–\(hunk.lines.upperBound)") {
                        if lines.indices.contains(hunk.lines.lowerBound - 1) {
                            Text(String(lines[hunk.lines.lowerBound - 1].prefix(200)))
                                .font(.caption.monospaced()).lineLimit(2).foregroundStyle(.secondary)
                        }
                        if let commit = hunk.commit { row(commit) }
                        else { Text(zh ? "尚未提交" : "Uncommitted") }
                    }
                }
            } else if let problem {
                Text(problem)
            } else {
                ProgressView()
            }
        }
        .navigationTitle(zh ? "逐行追溯" : "Line history")
        .task {
            guard hunks == nil else { return }
            do {
                (hunks, lines) = try await Task.detached(priority: .userInitiated) { [root, file, revision, text] in
                    let commits = try GitBlame.blame(repositoryURL: root, path: file, revision: revision,
                                                     workingTreeBytes: revision == nil ? Array(text.utf8) : nil)
                    return (commits, text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" })
                }.value
            } catch { problem = error.localizedDescription }
        }
    }
}
