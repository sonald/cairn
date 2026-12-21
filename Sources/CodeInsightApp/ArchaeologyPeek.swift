import AppKit
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightReaderCore
import SwiftUI

struct ArchaeologyRow {
    let number: Int
    let text: AttributedString
}

func archaeologyRows(_ source: String, start: Int, mode: LanguageMode) -> [ArchaeologyRow] {
    let text = NSMutableAttributedString(string: source)
    for span in TextFormat.syntaxTree(mode).highlight(source) {
        let color: NSColor
        switch span.kind {
        case .keyword, .macro, .attribute: color = .systemPurple
        case .functionName, .functionCall: color = .systemBlue
        case .comment, .commentFigure: color = .systemGreen
        case .typeName, .enumMember: color = .systemOrange
        case .string, .number: color = .systemRed
        default: continue
        }
        text.addAttribute(.foregroundColor, value: color, range: NSRange(span.range))
    }
    var offset = 0
    return source.components(separatedBy: "\n").enumerated().map { index, line in
        let range = NSRange(location: offset, length: line.utf16.count)
        offset += range.length + 1
        return ArchaeologyRow(number: start + index, text: AttributedString(text.attributedSubstring(from: range)))
    }
}

struct ArchaeologyPeek: View {
    let hits: [ArchaeologyEvidence.Hit]
    @Binding var selection: Int?
    @Binding var height: CGFloat
    let available: CGFloat
    let mode: LanguageMode
    let size: Double
    let revision: String
    @Binding var positions: [String: Int]

    @State private var dragStart: CGFloat?
    @State private var hovering = false
    @FocusState private var handleFocused: Bool

    private func constrained(_ value: CGFloat) -> CGFloat {
        let upper = max(90, available - min(142, available * 0.38))
        return min(upper, max(144, value)).rounded()
    }

    private var panelHeight: CGFloat {
        constrained(height > 0 ? height : available * 0.44)
    }

    var body: some View {
        if let index = selection, hits.indices.contains(index) {
            let hit = hits[index]
            let key = revision + ":" + hit.path + ":" + hit.identity
            VStack(spacing: 0) {
                splitter
                toolbar(hit, index: index)
                Divider()
                ArchaeologyExcerpt(source: hit.source, start: hit.line, focus: hit.focusLine,
                    mode: mode, size: size, position: Binding(
                    get: { positions[key] },
                    set: { if let line = $0 { positions[key] = line } }
                )).id(key)
            }
            .frame(height: panelHeight)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    private var splitter: some View {
        let active = hovering || dragStart != nil || handleFocused
        return ZStack {
            Rectangle().fill(active ? Color.teal.opacity(0.14) : .clear)
            Capsule().fill(active ? Color.teal : Color.secondary.opacity(0.45))
                .frame(width: 52, height: 4)
        }
        .frame(height: 12)
        .overlay(alignment: .top) { Divider() }
        .contentShape(Rectangle())
        .onHover { entered in
            guard entered != hovering else { return }
            hovering = entered
            if entered { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
        }
        .onDisappear {
            if hovering { NSCursor.pop(); hovering = false }
        }
        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { event in
                let initial = dragStart ?? panelHeight
                dragStart = initial
                height = constrained(initial - event.translation.height)
            }
            .onEnded { _ in dragStart = nil })
        .onTapGesture(count: 2) { height = 0 }
        .focusable().focused($handleFocused)
        .onKeyPress(.upArrow) { height = constrained(panelHeight + 24); return .handled }
        .onKeyPress(.downArrow) { height = constrained(panelHeight - 24); return .handled }
        .accessibilityIdentifier("arch.peek.resize")
        .accessibilityLabel(localized("arch.peek.resize"))
        .accessibilityAdjustableAction { direction in
            height = constrained(panelHeight + (direction == .increment ? 24 : -24))
        }
        .help(localized("arch.peek.resize"))
    }

    private func toolbar(_ hit: ArchaeologyEvidence.Hit, index: Int) -> some View {
        let end = hit.line + hit.source.utf8.count(where: { $0 == 10 })
        return HStack(spacing: 8) {
            Label(hit.name, systemImage: hit.isTest ? "testtube.2" : "chevron.left.forwardslash.chevron.right")
                .font(.headline).foregroundStyle(.teal).lineLimit(1).truncationMode(.middle)
                .help(hit.name)
            Text("\((hit.path as NSString).lastPathComponent) · L\(hit.line)–\(end)  \(revision.prefix(7))")
                .font(.caption.monospaced()).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).layoutPriority(1)
            Spacer(minLength: 0)
            Button { selection = (index + hits.count - 1) % hits.count } label: {
                Image(systemName: "chevron.left").frame(width: 26, height: 26)
            }.accessibilityIdentifier("arch.peek.previous").help(localized("arch.peek.previous"))
            Text("\(index + 1) / \(hits.count)").monospacedDigit().foregroundStyle(.secondary)
            Button { selection = (index + 1) % hits.count } label: {
                Image(systemName: "chevron.right").frame(width: 26, height: 26)
            }.accessibilityIdentifier("arch.peek.next").help(localized("arch.peek.next"))
            Button { selection = nil } label: {
                Image(systemName: "xmark").frame(width: 26, height: 26)
            }.accessibilityIdentifier("arch.peek.close").help(localized("arch.peek.close"))
        }
        .buttonStyle(.borderless).padding(.horizontal, 12).padding(.bottom, 6)
    }
}

// Keep the parsed rows alive during drags. A new evidence identity resets only
// this scroll view, leaving the divider and the primary reader in place.
struct ArchaeologyExcerpt: View {
    let source: String
    let start: Int
    let focus: Int
    let mode: LanguageMode
    let size: Double
    @Binding var position: Int?
    @State private var rows: [ArchaeologyRow] = []
    @State private var firstVisible: Int?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows, id: \.number) { row in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(String(row.number))
                                .foregroundStyle(row.number == focus ? Color.teal : Color.secondary)
                                .frame(width: 58, alignment: .trailing)
                            Text(row.text).fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                            Spacer(minLength: 12)
                        }
                        .font(.system(size: size, design: .monospaced))
                        .padding(.vertical, 4)
                        .background(row.number == focus ? Color.teal.opacity(0.16) : .clear)
                    }
                }
                .scrollTargetLayout()
                .padding(.vertical, 10)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .scrollPosition(id: $firstVisible, anchor: .top)
            .onChange(of: firstVisible) { if let firstVisible { position = firstVisible } }
            .task {
                let parsed = await Task.detached(priority: .userInitiated) { [source, start, mode] in
                    archaeologyRows(source, start: start, mode: mode)
                }.value
                if !Task.isCancelled { rows = parsed }
            }
            .onChange(of: rows.count) {
                let saved = position
                proxy.scrollTo(saved ?? focus, anchor: saved == nil ? UnitPoint(x: 0, y: 0.63) : .top)
            }
        }
    }
}
