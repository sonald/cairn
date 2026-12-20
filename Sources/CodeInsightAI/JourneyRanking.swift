#if os(macOS)
import Foundation

/// Prefer literal identifiers/flags. Add common programming terms for queries
/// whose prose and source use different languages, without translating code.
func journeyTerms(_ question: String) -> [String: Int] {
    let glossary = [
        "停止": "cancel stop", "取消": "cancel abort", "工具": "tool", "执行": "execute run",
        "状态": "state status", "继续": "resume continue", "提问": "ask question", "事件": "event",
        "错误": "error fail", "异常": "exception throw", "失败": "fail error", "退出": "exit",
        "超时": "timeout", "等待": "wait", "重试": "retry", "关闭": "close shutdown", "清理": "cleanup clear",
        "会话": "session", "消息": "message", "请求": "request", "响应": "response", "通知": "notify notification",
        "连接": "connect", "启动": "start launch", "初始化": "init", "注册": "register", "校验": "validate check",
        "文件": "file", "目录": "directory dir", "路径": "path", "匹配": "match", "正则": "regex",
        "搜索": "search", "忽略": "ignore", "过滤": "filter", "缓存": "cache", "读取": "read",
        "输入": "input", "输出": "output", "打印": "print", "编码": "encoding encode", "删除": "delete remove",
        "参数": "argument args", "解析": "parse", "配置": "config", "选项": "option flag",
        "默认": "default", "命令": "command", "子命令": "subcommand", "帮助": "help", "别名": "alias",
        "补全": "completion", "资源": "resource", "服务": "server", "客户端": "client", "并行": "parallel",
        "异步": "async", "任务": "task", "更新": "update", "保存": "save", "恢复": "restore",
    ]
    var terms: [String: Int] = [:]
    for (word, translations) in glossary where question.contains(word) {
        for token in translations.split(separator: " ") { terms[String(token)] = 1 }
    }
    let stop: Set<String> = ["how", "why", "does", "what", "the", "and", "for", "when", "where", "from", "with", "this", "that"]
    for match in question.lowercased().matches(of: #/--?[a-z][a-z0-9_-]*|[a-z][a-z0-9_]+/#) {
        let word = String(match.output)
        if !stop.contains(word) { terms[word] = word.count > 3 ? 4 : 2 }
    }
    return terms
}

#endif

#if os(macOS) && (JOURNEY_EVAL || DEBUG)

/// Local hints for a read-only experiment. The caller must still execute
/// snapshot reads to get citable evidence. Neither strategy sees gold labels.
package func rankJourney(
    question: String, snapshot: AISnapshot, useJev: Bool
) async throws -> (ranges: [(path: String, first: Int, last: Int)], candidates: Int, elapsedJev: Double) {
    let terms = journeyTerms(question)
    guard !terms.isEmpty else { return ([], 0, 0) }
    let matcher = try NSRegularExpression(
        pattern: terms.keys.sorted().reversed().map(NSRegularExpression.escapedPattern).joined(separator: "|"),
        options: .caseInsensitive)
    let source = snapshot.forJourney()
    let extensions: Set<String> = ["swift", "rs", "py", "go", "js", "ts", "tsx", "jsx", "c", "cpp", "h", "java", "kt"]
    let paths = source.files.lazy.filter { extensions.contains(($0 as NSString).pathExtension.lowercased()) }.prefix(2048)
    let files = Array(paths)
    var pool = try await withThrowingTaskGroup(of: [Passage].self) { group in
        for lane in 0..<4 {
            group.addTask {
                var passages: [Passage] = []
                var budget = 8 * 1024 * 1024
                for i in stride(from: lane, to: files.count, by: 4) {
                    try Task.checkCancellation()
                    let path = files[i]
                    guard let bytes = try? source.bytes(of: path), bytes.count <= min(budget, 1_048_576),
                          !bytes.contains(0), let text = String(bytes: bytes, encoding: .utf8) else { continue }
                    budget -= bytes.count
                    passages += matches(text, path: path, matcher: matcher, weights: terms)
                }
                return passages
            }
        }
        return try await group.reduce(into: [Passage]()) { $0 += $1 }
    }
    guard !pool.isEmpty else { return ([], 0, 0) }
    // Stable tie-breaking is essential because the four scans finish in any order.
    pool.sort { (-$0.weight, $0.path, $0.first) < (-$1.weight, $1.path, $1.first) }
    let candidates = Array(pool.prefix(24))
    var order = Array(candidates.indices)
    var elapsed = 0.0
    if useJev {
        let start = ProcessInfo.processInfo.systemUptime
        let scores = try await ScoringClient().journeyScores(
            question: question, excerpts: candidates.map { "\($0.path):\($0.first)-\($0.last)\n\($0.text)" })
        elapsed = ProcessInfo.processInfo.systemUptime - start
        order.sort { scores[$0] > scores[$1] }
    }
    let selected = order.prefix(8).map { candidates[$0] }
    return (selected.map { ($0.path, $0.first, $0.last) }, candidates.count, elapsed)
}

private struct Passage: Sendable {
    let path: String
    let first: Int
    let last: Int
    let text: String
    let weight: Int
}

private func matches(
    _ text: String, path: String, matcher: NSRegularExpression, weights: [String: Int]
) -> [Passage] {
    let lines = text.components(separatedBy: "\n")
    var hits = [(weight: Int, index: Int)]()
    for (index, line) in lines.enumerated() where !line.isEmpty && line.utf8.count <= 1024 {
        let found = matcher.matches(in: line, range: NSRange(location: 0, length: line.utf16.count))
        guard !found.isEmpty else { continue }
        let distinct = Set(found.map { (line as NSString).substring(with: $0.range).lowercased() })
        let code = line.trimmingCharacters(in: .whitespaces)
        let declaration = code.contains("func ") || code.contains("fn ") || code.contains("def ") || code.contains("function ")
        let comment = code.hasPrefix("//") || code.hasPrefix("# ") || code.hasPrefix("* ")
        let weight = distinct.reduce(0) { $0 + (weights[$1] ?? 0) * 4 } + (declaration ? 3 : 0) - (comment ? 3 : 0)
        hits.append((weight, index))
    }
    var result = [Passage]()
    for hit in hits.sorted(by: { $0.weight > $1.weight }) {
        let first = max(1, hit.index - 2)
        let last = min(first + 17, lines.count - (lines.last == "" ? 1 : 0))
        guard !result.contains(where: { $0.first <= last && $0.last >= first }) else { continue }
        let excerpt = lines[(first - 1)..<last].joined(separator: "\n")
        guard excerpt.utf8.count + path.utf8.count <= 2048 else { continue }
        result.append(Passage(path: path, first: first, last: last, text: excerpt, weight: hit.weight))
        if result.count == 3 { break }
    }
    return result
}
#endif
