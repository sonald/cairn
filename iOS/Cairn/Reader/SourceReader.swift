import CodeInsightCore
import CodeInsightReaderCore
import SwiftUI

// The SwiftUI menu targets its own text view, including when both split panes are open.
@MainActor private final class ReaderControls {
    weak var view: CodeTextView?
}

struct SourceReader: View {
    let path: String
    let text: String
    let line: Int
    let onSelect: (Int, Int) -> Void
    let onAsk: (String) -> Void
    let onBookmark: (Int) -> Void
    var onPosition: ((Int) -> Void)? = nil
    var jumpID: Int = 0
    var bookmarks: Set<Int> = []
    var projectID: String? = nil
    var onNavigate: ((Int) -> Void)? = nil
    var onVisible: ((ClosedRange<Int>) -> Void)? = nil
    var dependency = false

    @Environment(\.colorScheme) private var appearance
    @AppStorage("readerRevision") private var revision = 0
    @State private var settings = loadReaderSettings()
    @State private var source: ReaderDocument?
    @State private var overview: SkeletonOverview?
    @State private var extracting = false
    private var skeleton: SkeletonOverview? { level == .overview && focusRestore == nil ? overview : nil }
    @State private var level = ReadingHeightLevel.full
    @State private var folds: Set<FoldID> = []
    @State private var controls = ReaderControls()
    @State private var findRequest = 0
    @State private var focusRestore: Set<FoldID>?
    @State private var internalLine: Int?
    @State private var internalJump = 0
    @State private var colors: [String: Int] = [:]
    @State private var message: String?
    @State private var visible = 1...1
    @State private var scrubLine: Int?
    @State private var colorRows: [Int: [Int]] = [:]
    @AppStorage("readerWrap") private var wrap = true
    @AppStorage("readerHighlightRevision") private var highlightRevision = 0

    private var highlightKey: String? { projectID.map { "readerHighlights." + $0 } }

    private func setColors(_ updated: [String: Int]) {
        colors = updated
        if let highlightKey {
            UserDefaults.standard.set(updated, forKey: highlightKey)
            highlightRevision += 1
        }
    }

    private func highlight(_ name: String, slot: Int?) {
        var updated = colors
        if let slot {
            updated = updated.filter { $0.value != slot }
            updated[name] = slot
        } else if updated.removeValue(forKey: name) == nil {
            guard let free = (0..<Int(ReaderTheme.highlightSlotCount)).first(where: { !colors.values.contains($0) })
            else { message = readerString("All highlight colors are in use."); return }
            updated[name] = free
        }
        setColors(updated)
    }

    private func navigate(_ row: Int) {
        if skeleton != nil { level = .full; focusRestore = nil; folds = [] }
        if let onNavigate { onNavigate(row) }
        else {
            internalLine = row
            internalJump += 1
            onPosition?(row)
        }
    }

    private func find(_ direction: UITextStorageDirection? = nil) {
        if let direction, let session = controls.view?.findInteraction?.activeFindSession {
            session.highlightNextResult(in: direction)
            return
        }
        // UIKit finds in the displayed string. Restore the source before searching.
        level = .full
        focusRestore = nil
        folds = []
        findRequest += 1
    }

    private func updateViewport(_ range: ClosedRange<Int>) {
        visible = range
        onVisible?(range)
    }

    // A horizontal scrubber leaves the native vertical scroll indicator usable.
    private func ruler(_ source: ReaderDocument) -> some View {
        let starts = source.lineTable.lineStarts
        let row = min(starts.count, max(1, scrubLine ?? visible.lowerBound))
        let byte = starts[row - 1]
        let scopes = ReadingPlan.enclosingAssociatedFacets(at: byte, in: source)
        return VStack(spacing: 0) {
            if scrubLine != nil {
                let end = row < starts.count ? Int(starts[row]) : source.bytes.count
                let preview = source.bytes[Int(byte)..<min(end, Int(byte) + 256)]
                Text(String(decoding: preview, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.caption.monospaced()).lineLimit(2).padding(.horizontal)
            }
            HStack {
                Menu {
                    ForEach(scopes, id: \.nameRange) { scope in
                        Button(scope.name) {
                            if let n = source.lineTable.lineColumn(at: scope.nameRange.lowerBound)?.line { navigate(Int(n)) }
                        }
                    }
                    ForEach(bookmarks.sorted(), id: \.self) { n in
                        Button("L\(n)", systemImage: "bookmark") { navigate(n) }
                    }
                } label: {
                    Text(scopes.last?.name ?? "L\(row)").lineLimit(1).font(.caption.monospaced())
                        .frame(maxWidth: 100, minHeight: 40, alignment: .leading)
                }
                .disabled(scopes.isEmpty && bookmarks.isEmpty)
                Slider(value: Binding(get: { Double(row) }, set: { scrubLine = Int($0.rounded()) }),
                       in: 1...Double(starts.count), step: 1) { editing in
                    if !editing, let destination = scrubLine {
                        scrubLine = nil
                        navigate(destination)
                    }
                }
                .accessibilityLabel(readerString("Go to line"))
                .accessibilityValue("\(row)")
                .overlay(alignment: .bottom) {
                    Canvas { context, size in
                        func mark(_ lines: [Int], _ color: Color) {
                            var drawn: Set<Int> = []
                            for line in lines {
                                let x = Int((size.width - 3) * CGFloat(line - 1) / CGFloat(starts.count - 1))
                                if drawn.insert(x).inserted {
                                    context.fill(Path(CGRect(x: x, y: 0, width: 3, height: 3)), with: .color(color))
                                }
                            }
                        }
                        let theme = ReaderTheme(settings: settings)
                        for (slot, lines) in colorRows {
                            let rgb = theme.palette(isDark: appearance == .dark).overviewHighlight(slot: UInt8(clamping: slot))
                            mark(lines, Color(uiColor: UIColor(rgb: rgb)))
                        }
                        mark(Array(bookmarks), .accentColor)
                    }.frame(height: 3).allowsHitTesting(false)
                }
                Text("\(row)/\(starts.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
        }
    }

    private func menu(_ source: ReaderDocument) -> some View {
        Menu {
            Section {
                Button(readerString("Toggle fold")) { controls.view?.toggleCurrentFold() }
                    .disabled(skeleton != nil).cairnShortcut(.viewToggleFold)
                Button(readerString(focusRestore == nil ? "Focus current scope" : "Leave focus")) {
                    if let focusRestore { folds = focusRestore; self.focusRestore = nil }
                    else if let scope = controls.view?.scope(in: source) {
                        focusRestore = folds
                        folds = ReadingPlan.focusFoldIDs(around: scope, in: source)
                    } else { message = readerString("No enclosing declaration.") }
                }
                .cairnShortcut(.viewFocusCurrentScope)
                Button(readerString("Fold all")) { folds = Set(source.foldRegions.map(\.id)); focusRestore = nil }
                    .disabled(skeleton != nil)
                Button(readerString("Expand all")) { folds = []; focusRestore = nil }
                    .disabled(skeleton != nil)
            }
            .disabled(source.foldRegions.isEmpty)
            Section {
                Button(readerString("Matching bracket")) { controls.view?.matchBracket() }
                    .cairnShortcut(.goMatchingBracket)
                Button(readerString("Select inside brackets")) { controls.view?.selectInside() }
                    .cairnShortcut(.goSelectInsideBrackets)
                Button(readerString("Highlight name")) { controls.view?.highlightName() }
                    .cairnShortcut(.findToggleHighlight)
                Button(readerString("Clear highlights")) { setColors([:]) }
                    .disabled(colors.isEmpty).cairnShortcut(.findClearHighlights)
            }
            .disabled(skeleton != nil)
            Section {
                Button(readerString("Find next")) { find(.forward) }.cairnShortcut(.findNext)
                Button(readerString("Find previous")) { find(.backward) }.cairnShortcut(.findPrevious)
            }
        } label: {
            Image(systemName: "arrow.up.and.down.text.horizontal").frame(width: 44, height: 44)
        }
        .accessibilityLabel(readerString("Reading tools"))
    }

    private var highlightedNames: some View {
        let theme = ReaderTheme(settings: settings)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(colors.keys.sorted(), id: \.self) { name in
                    let rgb = theme.palette(isDark: appearance == .dark).highlight(slot: UInt8(clamping: colors[name] ?? 0))
                    Button { controls.view?.nextOccurrence(of: name) } label: {
                        HStack {
                            Circle().fill(Color(uiColor: UIColor(rgb: rgb))).frame(width: 12, height: 12)
                            Text(name).font(.callout.monospaced())
                        }.frame(minHeight: 40)
                    }
                    .contextMenu {
                        Button(readerString("Previous occurrence")) { controls.view?.nextOccurrence(of: name, reverse: true) }
                        Button(readerString("Remove highlight")) { highlight(name, slot: nil) }
                    }
                }
            }.padding(.horizontal)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let source {
                HStack {
                    Picker(readerString("Reading mode"), selection: $level) {
                        Text(readerString("Full")).tag(ReadingHeightLevel.full)
                        Text(readerString("Structure")).tag(ReadingHeightLevel.structure)
                        Text(readerString("Overview")).tag(ReadingHeightLevel.overview)
                    }
                    .pickerStyle(.segmented)
                    menu(source)
                    Button {
                        find()
                    } label: {
                        Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(readerString("Find in file"))
                    .cairnShortcut(.findInFile)
                }
                .padding(.horizontal, 12)
                if focusRestore != nil {
                    Button(readerString("Leave focus"), systemImage: "arrow.uturn.backward") {
                        folds = focusRestore ?? []
                        focusRestore = nil
                    }.font(.callout).frame(minHeight: 38)
                }
                if !colors.isEmpty && skeleton == nil { highlightedNames }
                if extracting && level == .overview { ProgressView(readerString("Preparing overview…")).font(.caption) }
                Divider()
                ReaderCanvas(document: skeleton?.document ?? source, map: skeleton?.map,
                             settings: settings, dark: appearance == .dark, line: internalLine ?? line,
                             findRequest: findRequest, folds: $folds, onSelect: onSelect,
                             onAsk: onAsk, onBookmark: onBookmark, onPosition: onPosition,
                             jumpID: jumpID &+ internalJump, bookmarks: bookmarks,
                             controls: controls, colors: colors, highlight: highlight, navigate: navigate,
                             onVisible: updateViewport, showMessage: { message = $0 }, wrap: wrap,
                             onColorRows: { colorRows = $0 }, dependency: dependency)
                    .task(id: level) {
                        focusRestore = nil
                        folds = ReadingPlan.baselineFoldIDs(for: level, in: source.foldRegions)
                        guard level == .overview, case .syntaxTree = TextFormat.detect(fileName: path) else { return }
                        extracting = overview == nil
                        let local: SkeletonOverview?
                        if let overview { local = overview }
                        else { local = await Task.detached { SkeletonOverview(source: source) }.value }
                        guard !Task.isCancelled else { return }
                        extracting = false
                        overview = local
                        guard !dependency, local != nil, let scored = await scoredOverview(source) else { return }
                        if !Task.isCancelled { overview = scored }
                    }
                if settings.overviewRuler && source.lineTable.lineStarts.count > 40 {
                    Divider()
                    ruler(source)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {}
        .onChange(of: jumpID) {
            internalLine = nil
            if skeleton != nil { level = .full; focusRestore = nil; folds = [] }
        }
        .onChange(of: highlightRevision, initial: true) {
            if let highlightKey {
                colors = UserDefaults.standard.dictionary(forKey: highlightKey) as? [String: Int] ?? [:]
            }
        }
        .onChange(of: revision) { settings = loadReaderSettings() }
        .task(id: text) {
            source = nil
            overview = nil
            folds = []
            let worker = Task.detached(priority: .userInitiated) { [path, text] in
                let bytes = Array(text.utf8)
                let format = TextFormat.detect(fileName: (path as NSString).lastPathComponent,
                                               firstLine: String(text.prefix(256).prefix { !$0.isNewline }))
                if case .syntaxTree(let mode) = format,
                   let loaded = try? DocumentLoader(source: { _ in bytes }).load(
                    file: URL(fileURLWithPath: path), languageMode: mode
                   ) {
                    return loaded.document
                }
                return TextFormat.previewDocument(bytes: bytes, format: format)
            }
            let document = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            source = document
            // The loader intentionally returns plain text for large files. Install it before parsing.
            guard document.analysisKey.phase == .plain,
                  FileTier(lineCount: document.lineTable.lineStarts.count) == .large else { return }
            let parser = Task.detached(priority: .utility) {
                try? DocumentLoader().loadSyntax(for: document, shouldCancel: { Task.isCancelled })
            }
            let styled = await withTaskCancellationHandler { await parser.value } onCancel: { parser.cancel() }
            if !Task.isCancelled, let styled {
                source = styled
                folds = ReadingPlan.baselineFoldIDs(for: level, in: styled.foldRegions)
            }
        }
    }
}

private struct ReaderCanvas: UIViewRepresentable {
    let document: ReaderDocument
    let map: SkeletonLineMap?
    let settings: CodeInsightReaderCore.ReaderSettings
    let dark: Bool
    let line: Int
    let findRequest: Int
    @Binding var folds: Set<FoldID>
    let onSelect: (Int, Int) -> Void
    let onAsk: (String) -> Void
    let onBookmark: (Int) -> Void

    let onPosition: ((Int) -> Void)?
    let jumpID: Int
    let bookmarks: Set<Int>
    let controls: ReaderControls
    let colors: [String: Int]
    let highlight: (String, Int?) -> Void
    let navigate: (Int) -> Void
    let onVisible: ((ClosedRange<Int>) -> Void)?
    let showMessage: (String) -> Void
    let wrap: Bool
    let onColorRows: ([Int: [Int]]) -> Void
    let dependency: Bool

    func makeUIView(context: Context) -> CodeTextView {
        let view = CodeTextView(frame: .zero, textContainer: nil)
        controls.view = view
        view.configure(dependency: dependency)
        view.findRequest = findRequest
        return view
    }

    func updateUIView(_ view: CodeTextView, context: Context) {
        view.onSelect = dependency ? nil : onSelect
        view.onBookmark = dependency ? nil : onBookmark
        view.onAsk = dependency ? nil : onAsk
        view.onPosition = onPosition
        view.bookmarks = dependency ? [] : bookmarks
        view.navigate = navigate
        view.onVisible = onVisible
        view.onHighlight = highlight
        view.showMessage = showMessage
        view.onColorRows = onColorRows
        view.expandFolds = { ids in folds.subtract(ids) }
        view.colors = map == nil ? colors : [:]
        view.toggleFold = { id in
            if folds.contains(id) { folds.remove(id) } else { folds.insert(id) }
        }
        let jump = view.line != line || view.jumpID != jumpID
        if jump, let offset = document.lineTable.byteOffset(line: UInt32(clamping: line), column: 1),
           let enclosing = document.foldTopology?.containing(offset) {
            let hidden = Set(enclosing.filter { $0.bodyRange.contains(offset) }.map(\.id)).intersection(folds)
            if !hidden.isEmpty {
                DispatchQueue.main.async { folds.subtract(hidden) }
                return
            }
        }
        view.install(document, map: map, settings: settings, dark: dark, folds: folds, line: line, jumpID: jumpID, wrap: wrap)
        if view.findRequest != findRequest {
            view.findRequest = findRequest
            view.findInteraction?.presentFindNavigator(showingReplace: false)
        }
    }
}

private func scoredOverview(_ source: ReaderDocument) async -> SkeletonOverview? {
    let service = ScoringSettings.service
    guard AIKeychain.scoring(service).read()?.isEmpty == false else { return nil }
    let hash = Data(source.contentID.bytes).base64EncodedString()
    let mode = source.languageMode
    let cache = ScoreCache()
    if let scores = cache.scores(contentHash: hash, language: mode.language, variant: mode.variant, service: service) {
        return SkeletonOverview(source: source, scores: scores)
    }
    guard let questions = SkeletonQuestions(bytes: source.bytes, language: mode.language,
                                           variant: mode.variant, service: service),
          !Task.isCancelled, let scores = try? await ScoringClient().scores(for: questions) else { return nil }
    cache.save(scores, contentHash: hash, language: mode.language, variant: mode.variant, service: service)
    return SkeletonOverview(source: source, scores: scores)
}
