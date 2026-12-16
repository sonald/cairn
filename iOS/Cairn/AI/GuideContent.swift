import SwiftUI

struct CitationText: View {
    let text: String
    let file: GuideFile
    let open: (String, Int) -> Void

    var citationPath: String? = nil

    private func resolve(_ token: String) -> GuideFile.Resolution {
        if let citationPath, citationPath != file.path {
            guard file.snapshot.contains(citationPath) else { return .code }
            if token.hasPrefix("L") { return file.resolve(citationPath + ":" + String(token.dropFirst())) }
            if !token.contains("/") && !token.contains(".") { return .code }
        }
        return file.resolve(token)
    }

    var body: some View {
        let parts = text.split(separator: "`", omittingEmptySubsequences: false).map(String.init)
        Text(formatted(parts))
            .textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { url in
                guard url.scheme == "cairn", let index = Int(url.lastPathComponent), parts.indices.contains(index),
                      case let .target(target) = resolve(parts[index]) else { return .discarded }
                open(target.path, target.start)
                return .handled
            })
    }

    private func formatted(_ parts: [String]) -> AttributedString {
        var value = AttributedString()
        for (i, part) in parts.enumerated() {
            var span = AttributedString(part)
            if !i.isMultiple(of: 2) {
                span.font = .body.monospaced()
                if case .target = resolve(part) { span.link = URL(string: "cairn://source/\(i)") }
            } else if let markdown = try? AttributedString(markdown: part, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                span = markdown
                // Only locally resolved, line-checked anchors get interactive links.
                span.link = nil
            }
            value.append(span)
        }
        return value
    }
}

struct GuideContent: View {
    let draft: GuideDraft
    let file: GuideFile
    let open: (String, Int) -> Void
    let ask: (String) -> Void

    var body: some View {
        Text(draft.title).font(.title2.bold())
        ForEach(Array(zip(draft.blocks.indices, draft.blocks)), id: \.0) { _, block in
            switch block {
            case .heading(let title): Text(title).font(.headline)
            case .markdown(let lines), .state(let lines): cited(lines.joined(separator: "\n"))
            case .ask(let questions):
                ForEach(Array(zip(questions.indices, questions)), id: \.0) { _, question in
                    Button(question) { ask(question) }.buttonStyle(.bordered)
                }
            case .roles(let roles):
                ForEach(Array(zip(roles.indices, roles)), id: \.0) { _, role in
                    VStack(alignment: .leading) {
                        Text(role.role.uppercased()).font(.caption.bold()).foregroundStyle(.secondary)
                        cited(role.anchors.map { "`\($0)`" }.joined(separator: " ") + " " + role.text)
                    }
                }
            case .path(let name, let from, let steps):
                Text(name).font(.headline)
                cited(from)
                GuideFlow(steps: steps, file: file, open: open)
            case .sequence(let sequence):
                GuideSequence(sequence: sequence, file: file, open: open)
            }
        }
    }

    private func cited(_ text: String) -> CitationText {
        CitationText(text: text, file: file, open: open)
    }
}

private struct GuideFlow: View {
    let steps: [GuideDraft.Step]
    let file: GuideFile
    let open: (String, Int) -> Void
    @State private var page = 0
    @State private var playing = false
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    var body: some View {
        VStack {
            HStack {
                Button(playing ? aiString("Pause") : aiString("Play"), systemImage: playing ? "pause.fill" : "play.fill") {
                    if !playing && page >= steps.count - 1 { page = 0 }
                    playing.toggle()
                }
                Spacer()
                Button(aiString("Previous step"), systemImage: "chevron.backward") {
                    playing = false
                    page = max(0, page - 1)
                }.disabled(page == 0)
                Text("\(page + 1) / \(steps.count)").font(.caption.monospacedDigit())
                Button(aiString("Next step"), systemImage: "chevron.forward") {
                    playing = false
                    page = min(steps.count - 1, page + 1)
                }.disabled(page >= steps.count - 1)
            }.labelStyle(.iconOnly).buttonStyle(.bordered).padding(.horizontal, 10)
            TabView(selection: $page) {
                ForEach(Array(zip(steps.indices, steps)), id: \.0) { i, step in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            CitationText(text: "`\(step.anchor)` " + step.text, file: file, open: open)
                            if case .target(let anchor) = file.resolve(step.anchor),
                               let bytes = try? file.snapshot.bytes(of: anchor.path) {
                                let lines = bytes.split(separator: 10, omittingEmptySubsequences: false)
                                let preview = lines.dropFirst(anchor.start - 1).prefix(min(5, anchor.end - anchor.start + 1))
                                Text(preview.map { String(decoding: $0.prefix(300), as: UTF8.self) }.joined(separator: "\n"))
                                    .font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
                    }.tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(height: 200)
        }
        .padding(.vertical, 10)
        .background(.quaternary, in: .rect(cornerRadius: 12))
        .task(id: playing) {
            guard playing else { return }
            while page < steps.count - 1 {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                withAnimation(reducedMotion ? nil : .default) { page = min(steps.count - 1, page + 1) }
            }
            playing = false
        }
    }
}

private struct GuideSequence: View {
    let sequence: [GuideDraft.SequenceLine]
    let file: GuideFile
    let open: (String, Int) -> Void

    private var actors: [String] {
        var names: [String] = []
        for case let .message(from, to, _, _, _) in sequence {
            for name in [from, to] where !names.contains(name) { names.append(name) }
        }
        return names
    }

    var body: some View {
        let names = actors
        let width: CGFloat = 130
        ScrollView(.horizontal) {
            VStack(spacing: 12) {
                HStack(spacing: 0) {
                    ForEach(names, id: \.self) { name in
                        Text(name).font(.caption.monospaced().bold()).frame(width: width)
                    }
                }
                ForEach(Array(zip(sequence.indices, sequence)), id: \.0) { _, entry in
                    switch entry {
                    case .message(let from, let to, let label, let reply, let anchor):
                        let start = CGFloat(names.firstIndex(of: from) ?? 0) * width + width / 2
                        let end = CGFloat(names.firstIndex(of: to) ?? 0) * width + width / 2
                        VStack(spacing: 4) {
                            CitationText(text: label + (anchor.map { " `\($0)`" } ?? ""), file: file, open: open)
                                .font(.footnote)
                            Canvas { context, size in
                                var trace = Path()
                                trace.move(to: CGPoint(x: start, y: 3))
                                if start == end {
                                    trace.addLine(to: CGPoint(x: start + 24, y: 3))
                                    trace.addLine(to: CGPoint(x: start + 24, y: 15))
                                }
                                let arrival = start == end ? 15.0 : 3.0
                                trace.addLine(to: CGPoint(x: end, y: arrival))
                                context.stroke(trace, with: .foreground, style: StrokeStyle(lineWidth: 1.5, dash: reply ? [4, 3] : []))
                                var arrow = Path()
                                let base = end + (end > start ? -7 : 7)
                                arrow.move(to: CGPoint(x: base, y: arrival - 3))
                                arrow.addLine(to: CGPoint(x: end, y: arrival))
                                arrow.addLine(to: CGPoint(x: base, y: arrival + 3))
                                context.stroke(arrow, with: .foreground, lineWidth: 2)
                            }.frame(height: start == end ? 20 : 8)
                                .accessibilityLabel(from + " → " + to)
                        }
                    case .loop(let name): Label(name, systemImage: "repeat").font(.headline)
                    case .end: Divider()
                    }
                }
            }.frame(width: CGFloat(names.count) * width)
        }
    }
}

extension AIGuide {
    static let submissionReminder = """
    Call submit_guide with one draft string containing Markdown. Start with --- and finish with
    a fenced ask block. Do not reproduce source or include fenced code examples.
    Cite the actual line numbers in backticks. Always end with one to three follow-up questions.
    The required shape is:
    ---
    title: <short title>
    ---
    <explanation with a line citation such as `L1`>
    ```ask
    <one question about this file>
    ```
    """

    static func mobileRequest(for file: GuideFile, language: String) -> String {
        var prompt = request(for: file, language: language)
        if let excerpt = try? AITools.read(file.path, from: 1, to: nil, step: 0, in: file.snapshot) {
            prompt += "\n<source>\n" + excerpt.output + "\n</source>\n"
        }
        return prompt + "\n" + submissionReminder
    }
}
