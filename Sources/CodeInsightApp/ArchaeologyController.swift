import AppKit
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightGit
import CodeInsightReaderCore
import SwiftUI

/// Keep the live reader in its original split. Only the historical views cover it.
@MainActor
final class ArchaeologyController {
    weak var reader: ReaderViewController?
    private weak var workspace: NSView?
    private weak var previous: NSResponder?
    private weak var host: NSView?
    private var finish: (() -> Void)?
    private var boundsConstraints: [NSLayoutConstraint] = []
    private var savedOrigin: CGPoint?
    private var scroll: NSScrollView? {
        reader?.archaeologyScroll
    }

    init(reader: ReaderViewController, workspace: NSView) {
        self.reader = reader
        self.workspace = workspace
    }

    func present(in window: NSWindow, root: URL, revision: String, path: String, bytes: [UInt8],
                 line: Int, mode: LanguageMode, scope: String, finish: @escaping () -> Void) {
        guard let container = window.contentView, let workspace, reader != nil else { finish(); return }
        self.finish = finish
        previous = window.firstResponder
        savedOrigin = scroll?.contentView.bounds.origin
        let view = NSHostingView(rootView: ArchaeologyReader(
            controller: self, root: root, revision: revision, path: path, bytes: bytes,
            line: line, mode: mode, scope: scope
        ))
        view.sizingOptions = []
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setAccessibilityIdentifier("arch.workspace")
        container.addSubview(view, positioned: .above, relativeTo: nil)
        host = view
        expand(false)
        window.makeFirstResponder(view)
    }

    func expand(_ replay: Bool) {
        // The annotation stays inside the reader, so the panels beside and below
        // it keep working. Only the replay takes the whole workspace.
        guard let workspace, let host, let surface = reader?.archaeologySurface else { return }
        NSLayoutConstraint.deactivate(boundsConstraints)
        let anchor = replay ? workspace : surface
        boundsConstraints = [host.leadingAnchor.constraint(equalTo: anchor.leadingAnchor),
                             host.topAnchor.constraint(equalTo: anchor.topAnchor),
                             host.trailingAnchor.constraint(equalTo: anchor.trailingAnchor),
                             host.bottomAnchor.constraint(equalTo: anchor.bottomAnchor)]
        NSLayoutConstraint.activate(boundsConstraints)
    }

    func dismiss() {
        guard let finish else { return }
        self.finish = nil
        let window = host?.window
        // A panel clicked beside the annotation keeps the focus it took.
        if let host, let current = window?.firstResponder as? NSView, !current.isDescendant(of: host) {
            previous = nil
        }
        host?.removeFromSuperview()
        boundsConstraints.removeAll()
        reader?.archaeologyInsets(right: 0, bottom: 0)
        reader?.view.layoutSubtreeIfNeeded()
        if let savedOrigin { scroll?.contentView.scroll(to: savedOrigin) }
        if let previous { window?.makeFirstResponder(previous) }
        finish()
    }
}

/// This transparent view keeps the source at its real scroll position and maps
/// clicks through the reader's fold-aware display map.
private struct LiveSource: NSViewRepresentable {
    let reader: ReaderViewController
    let line: Int
    let choose: (Int) -> Void

    func makeNSView(context: Context) -> Overlay {
        let view = Overlay()
        view.reader = reader
        if let clip = view.scroll?.contentView {
            NotificationCenter.default.addObserver(view, selector: #selector(Overlay.refresh),
                name: NSView.boundsDidChangeNotification, object: clip)
        }
        return view
    }
    func updateNSView(_ view: Overlay, context: Context) {
        view.choose = choose
        view.line = line
        view.needsDisplay = true
    }

    final class Overlay: NSView {
        weak var reader: ReaderViewController?
        var line = 0
        var choose: ((Int) -> Void)?
        var scroll: NSScrollView? { reader?.archaeologyScroll }
        override var isFlipped: Bool { true }
        override func mouseDown(with event: NSEvent) {
            if let n = reader?.archaeologyLine(atWindowPoint: event.locationInWindow) { choose?(n) }
        }
        override func scrollWheel(with event: NSEvent) { scroll?.scrollWheel(with: event) }
        @objc func refresh() { needsDisplay = true }
        override func layout() {
            super.layout()
            guard let reader, window != nil, bounds.width > 0, bounds.height > 0 else { return }
            let area = reader.archaeologySurface
            let frame = area.convert(bounds, from: self)
            reader.archaeologyInsets(right: max(0, area.bounds.maxX - frame.maxX),
                                     bottom: max(0, area.bounds.height - frame.height))
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil else { return }
                self.reader?.archaeologyReveal(self.line)
                self.refresh()
            }
        }
        override func draw(_ dirtyRect: NSRect) {
            guard let reader, let row = reader.archaeologyLineRect(line) else { return }
            var r = convert(row, from: reader.archaeologySurface)
            r.size.width = bounds.width
            let teal = NSColor.systemTeal.blended(withFraction: 0.25, of: .systemGreen) ?? .systemTeal
            teal.withAlphaComponent(0.16).setFill()
            r.fill()
            let from = NSPoint(x: bounds.maxX - 42, y: r.midY)
            let to = NSPoint(x: bounds.maxX, y: 76)
            let curve = NSBezierPath()
            curve.move(to: from)
            curve.curve(to: to, controlPoint1: NSPoint(x: from.x+26, y: from.y),
                        controlPoint2: NSPoint(x: to.x-22, y: to.y))
            teal.set()
            curve.lineWidth = 1.5
            curve.stroke()
            NSBezierPath(ovalIn: NSRect(x: from.x-3, y: from.y-3, width: 6, height: 6)).fill()
        }
    }
}

private struct ArchaeologyReader: View {
    typealias Event = Archaeology.Event
    let controller: ArchaeologyController
    let root: URL
    let revision: String
    let path: String
    let bytes: [UInt8]
    let line: Int
    let mode: LanguageMode
    @State var scope: String

    @State private var events: [Event] = []
    @State private var failure: String?
    @State private var loading = true
    @State private var chosen: Int?
    @State private var replay = false
    @State private var index = 0
    @State private var holding = false
    @State private var pinned: Int?
    @State private var accepted = Set<String>()
    @State private var blame: [BlameHunk] = []
    @State private var hits: [ArchaeologyEvidence.Hit] = []
    @State private var preview: Int?
    @State private var height: CGFloat = 0
    @State private var positions: [String: Int] = [:]
    @State private var historyHits: [ArchaeologyEvidence.Hit] = []
    @State private var historyPreview: Int?
    @State private var message = ""
    @State private var size = 14.0
    @State private var limit = 300
    @FocusState private var focused: Bool

    private var current: Int { holding ? min(index + 1, events.count - 1) : index }
    private var selected: Int { chosen ?? line }

    private var lastChange: BlameHunk? { blame.first { $0.lines.contains(selected) } }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                if replay {
                    toolbar.padding(12)
                    Divider()
                }
                if events.isEmpty {
                    VStack {
                        if let failure { Text(failure).textSelection(.enabled) }
                        else { ProgressView(localized("arch.loading")) }
                        Button(localized("arch.close")) { back() }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: .windowBackgroundColor))
                } else {
                    contents(events[current], width: geometry.size.width)
                    if replay { Divider(); timeline(width: geometry.size.width) }
                }
            }
            .background(replay ? Color(nsColor: .windowBackgroundColor) : Color.clear)
        }
        .onChange(of: replay) { controller.expand(replay) }
        .tint(.teal)
        .focusable().focusEffectDisabled().focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.leftArrow) { step(1) }
        .onKeyPress(.rightArrow) { step(-1) }
        .onKeyPress(.space, phases: [.down, .up, .repeat]) { key in
            guard replay, historyPreview == nil else { return .ignored }
            holding = key.phase != .up
            return .handled
        }
        .onChange(of: focused) { if !focused { holding = false } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            holding = false
        }
        .onExitCommand(perform: back)
        .task(id: "\(limit):\(selected):\(scope)") { await load() }
        .task(id: events.first.map { "\($0.sha):\($0.line)" }) { await annotate() }
        .task(id: replay && !events.isEmpty ? events[current].sha : nil) {
            historyHits = []
            historyPreview = nil
            guard replay, !events.isEmpty else { return }
            let item = events[current]
            let work = Task.detached(priority: .utility) { [root, mode, bytes] in
                try? ArchaeologyEvidence.find(root: root, revision: item.sha, path: item.path,
                    source: item.source, mode: mode, captured: item.sha.isEmpty ? bytes : nil, selectedLine: item.line)
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { historyHits = result ?? [] }
        }
        .task(id: lastChange?.commit?.fullSHA) {
            message = ""
            guard let commit = lastChange?.commit else { return }
            let body = await Task.detached(priority: .utility) { [root, path] in
                try? GitBlame.change(repositoryURL: root, sha: commit.fullSHA, path: path)
                    .message.split(separator: "\n", maxSplits: 1).dropFirst().joined()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }.value
            if !Task.isCancelled { message = body ?? "" }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 16) {
            Label(localized("arch.title"), systemImage: "clock.arrow.circlepath").font(.title3.bold())
            Divider().frame(height: 18)
            Text(localized("arch.replay")).foregroundStyle(.secondary)
            Spacer()
            Stepper(value: $size, in: 11...22) { Text(verbatim: "Aa") }.fixedSize()
            Button(localized(pinned != nil ? "arch.returnReplay" : "arch.return")) { back() }
                .accessibilityIdentifier("arch.back")
        }
    }

    private func back() {
        if replay {
            if historyPreview != nil { historyPreview = nil }
            else if pinned != nil { pinned = nil }
            else { replay = false; index = 0; holding = false }
        } else if preview != nil { preview = nil }
        else { controller.dismiss(); return }
        focused = true
    }

    private func step(_ delta: Int) -> KeyPress.Result {
        guard replay, historyPreview == nil else { return .ignored }
        holding = false
        index = min(events.count - 1, max(0, index + delta))
        return .handled
    }

    private func load() async {
        let limit = limit, line = selected, scope = scope
        failure = nil
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        let work = Task.detached(priority: .userInitiated) { [root, revision, path, bytes, line, mode] in
            try Archaeology.trace(root: root, revision: revision, path: path, bytes: bytes,
                                  line: line, mode: mode, limit: limit, scope: scope)
        }
        do {
            let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            index = 0
            pinned = nil
            holding = false
            events = result
            if result.isEmpty { failure = localized("arch.unavailable") }
        } catch {
            if !Task.isCancelled {
                events = []
                index = 0
                pinned = nil
                failure = error.localizedDescription
            }
        }
    }

    private func annotate() async {
        guard let event = events.first else { return }
        let work = Task.detached(priority: .utility) { [root, mode, bytes, blame] in
            let hits = (try? ArchaeologyEvidence.find(
                root: root, revision: event.sha, path: event.path, source: event.source, mode: mode, captured: bytes, selectedLine: event.line
            )) ?? []
            if !blame.isEmpty { return (hits, blame) }
            let lines = try? GitBlame.blame(repositoryURL: root, path: event.path,
                revision: event.sha.isEmpty ? nil : event.sha, workingTreeBytes: bytes)
            return (hits, lines ?? [])
        }
        let data = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        if !Task.isCancelled { (hits, blame) = data }
    }

    private func contents(_ event: Event, width: CGFloat) -> some View {
        let comparing = pinned != nil && pinned != current
        return HStack(spacing: 0) {
            GeometryReader { geo in
                VStack(spacing: 0) {
                    if replay {
                        HStack(spacing: 0) {
                            if let pinned, comparing {
                                pane(events[pinned], fixed: true)
                                    .accessibilityIdentifier("arch.fixed")
                                Divider()
                            }
                            pane(event, fixed: false)
                        }
                    } else if let reader = controller.reader {
                        LiveSource(reader: reader, line: selected) { number in
                            guard number != selected else { return }
                            chosen = number
                            preview = nil
                            hits = []
                            focused = true
                        }
                    }
                    if !comparing {
                        ArchaeologyPeek(hits: replay ? historyHits : hits,
                            selection: replay ? $historyPreview : $preview, height: $height,
                            available: geo.size.height, mode: mode, size: size,
                            revision: event.sha, positions: $positions)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.easeOut(duration: 0.16), value: preview != nil)
                .clipped()
            }
            if !comparing {
                Divider()
                ScrollView { inspector(event).padding(18) }
                    .frame(width: min(380, max(230, width * 0.30)))
                    .background(Color(nsColor: .textBackgroundColor))
            }
        }
    }

    private func pane(_ event: Event, fixed: Bool) -> some View {
        VStack(spacing: 0) {
            HStack {
                if fixed { Image(systemName: "pin.fill").foregroundStyle(.teal) }
                if let date = event.date { Text(date, format: .dateTime.month().day()) }
                Text(event.path).accessibilityIdentifier("arch.source." + event.sha).lineLimit(1).truncationMode(.middle)
                Spacer()
                if event.candidate { Text(localized(accepted.contains(event.sha) ? "arch.linked" : "arch.candidate")).foregroundStyle(.orange) }
                Text(event.sha.isEmpty ? event.title : String(event.sha.prefix(8))).monospaced()
            }.foregroundStyle(.secondary).padding(14)
            ArchaeologyExcerpt(source: event.source, start: event.start, focus: event.line, mode: mode,
                size: size, position: .constant(nil)).id(event.sha)
        }.background(Color(nsColor: .textBackgroundColor))
    }

    private func inspector(_ event: Event) -> some View {
        let list = replay ? historyHits : hits
        let active = replay ? historyPreview : preview
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(replay ? event.title : localizedFormat("arch.line", selected),
                      systemImage: replay ? "clock" : "text.bubble")
                    .font(.callout.weight(.medium)).foregroundStyle(.teal)
                    .padding(7).background(.teal.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
                Spacer()
                if !replay {
                    Button { controller.dismiss() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityIdentifier("arch.back")
                }
            }
            if !replay {
                if let commit = lastChange?.commit {
                    Text(commit.summary).font(.system(size: 19, weight: .semibold, design: .serif))
                        .padding(.leading, 10).overlay(alignment: .leading) { Rectangle().fill(.teal).frame(width: 3) }
                    if let match = events.first(where: { $0.sha == commit.fullSHA }) {
                        Text(match.explanation).lineSpacing(4).textSelection(.enabled)
                    }
                    Text(commit.shortSHA + " · " + commit.date.formatted(date: .abbreviated, time: .omitted))
                        .foregroundStyle(.secondary)
                    if !message.isEmpty {
                        DisclosureGroup(localized("arch.message")) {
                            Text(message).textSelection(.enabled).font(.callout)
                        }
                    }
                } else { Text(localized(lastChange == nil ? "arch.unavailable" : "arch.local")) }
                Picker(localized("arch.title"), selection: $scope) {
                    Text(localized("arch.hover.line")).tag("line")
                    Text(localized("arch.function")).tag("fn")
                    Text(localized("arch.hover.file")).tag("file")
                }.labelsHidden().pickerStyle(.segmented)
                Button { replay = true; focused = true } label: {
                    Label(localized("arch.replay"), systemImage: "clock.arrow.circlepath")
                        .fontWeight(.semibold).frame(maxWidth: .infinity).padding(.vertical, 9)
                        .background(Color(red: 0, green: 0.42, blue: 0.36), in: RoundedRectangle(cornerRadius: 8))
                        .foregroundStyle(.white)
                }.buttonStyle(.plain).disabled(loading).accessibilityIdentifier("arch.replay")
            } else {
                Text(event.detail).font(.title3.bold()).textSelection(.enabled)
                if let date = event.date { Text(date, style: .date).foregroundStyle(.secondary) }
                if event.explanation != event.detail {
                    Text(event.explanation).lineSpacing(4).textSelection(.enabled)
                }
                if event.candidate {
                    Text(localized(accepted.contains(event.sha) ? "arch.linked" : "arch.uncertain"))
                    Button(localized(accepted.contains(event.sha) ? "arch.undo" : "arch.accept")) {
                        if accepted.contains(event.sha) { accepted.remove(event.sha) }
                        else { accepted.insert(event.sha) }
                    }
                }
            }
            Divider()
            Text(localized("arch.evidence")).font(.headline)
            if list.isEmpty { Text(localized("arch.none")).foregroundStyle(.secondary) }
            ForEach(list, id: \.identity) { hit in
                let i = list.firstIndex { $0.identity == hit.identity } ?? 0
                Button {
                    if replay { historyPreview = i } else { preview = i }
                    focused = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: hit.isTest ? "testtube.2" : "arrow.triangle.branch")
                            .font(.title3).foregroundStyle(.teal)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(localizedFormat(hit.isTest ? "arch.test" : "arch.call", hit.focusLine)).bold()
                            Text(hit.name).lineLimit(2).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: active == i ? "circle.fill" : "chevron.right").font(.caption)
                    }.padding(9).background(active == i ? Color.teal.opacity(0.15) : .clear,
                                             in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityIdentifier("arch.evidence.\(i)")
                Divider()
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func timeline(width: CGFloat) -> some View {
        let cellWidth = max(162, (width - 32) / CGFloat(max(events.count, 1)))
        return VStack(spacing: 12) {
            HStack {
                Button(localized("arch.older")) { _ = step(1); focused = true }.disabled(index == events.count - 1).accessibilityIdentifier("arch.older")
                Button(localized("arch.newer")) { _ = step(-1); focused = true }.disabled(index == 0)
                Spacer()
                Text(localized("arch.keys")).foregroundStyle(.secondary)
                    .accessibilityIdentifier(holding ? "arch.holding" : "arch.keys")
                Spacer()
                Button(localized(pinned == nil ? "arch.pin" : "arch.unpin")) {
                    pinned = pinned == nil ? index : nil; focused = true
                }.accessibilityIdentifier("arch.pin")
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(events.reversed(), id: \.sha) { item in
                            let i = events.firstIndex { $0.sha == item.sha } ?? 0
                            Button {
                                index = i; focused = true
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 0) {
                                        Image(systemName: pinned == i ? "pin.fill" : (current == i ? "circle.fill" : "circle"))
                                        Rectangle().frame(height: 1)
                                    }
                                    HStack {
                                        if let date = item.date { Text(date, format: .dateTime.month().day()) }
                                        Text(String(item.sha.prefix(7))).monospaced()
                                    }.font(.caption)
                                    Text(item.title).bold().padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(current == i ? Color.teal.opacity(0.12) : Color.clear,
                                                    in: RoundedRectangle(cornerRadius: 5))
                                }.frame(width: cellWidth, alignment: .leading)
                                .foregroundStyle(current == i ? Color.teal : Color.secondary)
                            }.buttonStyle(.plain).id(i)
                        }
                    }.padding(.vertical, 4)
                }
                .onAppear { proxy.scrollTo(index, anchor: .center) }
                .onChange(of: current) { proxy.scrollTo(current, anchor: .center) }
            }
            if events.last?.truncated == true {
                HStack {
                    Text(localized("arch.partial"))
                    if limit < 2400, events.last?.canExpand == true {
                        Button(localized("arch.more")) {
                            index = 0; pinned = nil; holding = false; events = []; limit *= 2
                        }
                    }
                }
            }
        }.padding(14).background(Color(nsColor: .controlBackgroundColor))
    }
}
