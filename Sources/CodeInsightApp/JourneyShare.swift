import AppKit
import CodeInsightAI
import CodeInsightCore
import CodeInsightGit
import CodeInsightReaderCore
import Observation
import SwiftUI

extension SharedJourney {
    /// The route as it stands, read again from the snapshot. Never quotes a
    /// file that is not the one the model read.
    static func capture(_ route: Journey, in snapshot: AISnapshot) throws -> (journey: Self, highlights: [[JourneyPage.Highlight]]) {
        var files: [String: (text: String, lines: [Int], spans: [TextFormatSpan])] = [:]
        var steps: [Step] = [], highlights: [[JourneyPage.Highlight]] = []
        for step in route.steps {
            guard let id = route.contentIDs[step.path] else { throw CocoaError(.fileReadCorruptFile) }
            if files[step.path] == nil {
                let bytes = try snapshot.verifiedBytes(of: step.path, expected: id)
                guard let text = String(bytes: bytes, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
                var starts = [0]
                for (index, unit) in text.utf16.enumerated() where unit == 0x0A { starts.append(index + 1) }
                let format = TextFormat.detect(fileName: (step.path as NSString).lastPathComponent)
                files[step.path] = (text, starts + [text.utf16.count], format?.highlight(text) ?? [])
            }
            guard let file = files[step.path], step.startLine > 0, step.startLine <= step.endLine,
                  step.endLine < file.lines.count else { throw CocoaError(.fileReadCorruptFile) }
            let range = file.lines[step.startLine - 1]..<file.lines[step.endLine]
            let units = file.text.utf16
            let start = units.index(units.startIndex, offsetBy: range.lowerBound)
            let source = String(file.text[start..<units.index(start, offsetBy: range.count)])
            guard source.utf8.count <= 16_384 else { throw CocoaError(.fileReadTooLarge) }
            highlights.append(file.spans.filter { $0.range.overlaps(range) }.map {
                let span = $0.range.clamped(to: range)
                return JourneyPage.Highlight(range: span.lowerBound - range.lowerBound..<span.upperBound - range.lowerBound, kind: $0.kind)
            })
            steps.append(Step(
                title: step.title, path: step.path, startLine: step.startLine, endLine: step.endLine,
                explanation: step.explanation, connection: step.connection, followUp: step.followUp,
                source: source, contentID: id.transferHex))
        }
        return (Self(question: route.question, steps: steps, model: route.model, createdAt: route.createdAt), highlights)
    }
}

/// One route on its way to a page. The author's words change only here; the
/// saved journey keeps the model's.
@MainActor
@Observable
final class JourneyShareDraft {
    enum Origin: Equatable {
        case checking
        /// Anyone can open the commit on GitHub.
        case published(PublishedSource)
        /// GitHub does not show it to everyone, or could not be asked.
        case unconfirmed(PublishedSource)
        /// Uncommitted changes, or no Git.
        case uncommitted
    }

    var journey: SharedJourney
    var origin = Origin.checking
    let highlights: [[JourneyPage.Highlight]]
    /// Zero-based steps the generator flagged and could not revise.
    let flagged: Set<Int>

    init(journey: SharedJourney, highlights: [[JourneyPage.Highlight]] = [], flagged: [Int] = []) {
        self.journey = journey
        self.highlights = highlights
        self.flagged = Set(flagged)
    }

    var files: [String] {
        journey.steps.map(\.path).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    func page() throws -> String {
        var shared = journey
        switch origin {
        case .published(let source): (shared.repository, shared.revision) = (source.repository, source.commit)
        case .unconfirmed(let source): (shared.repository, shared.revision) = (nil, source.commit)
        case .checking, .uncommitted: (shared.repository, shared.revision) = (nil, nil)
        }
        return try JourneyPage.html(shared, highlights: highlights)
    }

    var fileName: String {
        let name = journey.question.split { $0.isNewline || "/:\\".contains($0) }.joined(separator: " ")
        return String(name.prefix(60)).trimmingCharacters(in: CharacterSet(charactersIn: ". ")) + ".html"
    }
}

/// Shows the sheet and keeps what the author wrote until the window closes.
@MainActor
final class JourneySharing {
    /// Asks GitHub, without an account, whether it shows the commit.
    var isPublic: @Sendable (PublishedSource) async -> Bool = { source in
        guard let repository = source.repository,
              let url = URL(string: "https://github.com/\(repository)/commit/\(source.commit)") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "HEAD"
        let answer = try? await URLSession(configuration: .ephemeral).data(for: request).1
        return (answer as? HTTPURLResponse)?.statusCode == 200
    }
    private(set) var draft: JourneyShareDraft?
    private var drafts: [UUID: JourneyShareDraft] = [:]
    private var links: [UUID: JourneyLinkSharing] = [:]

    /// nil when the source changed since the route was written.
    func prepare(_ route: Journey, in snapshot: AISnapshot) async -> JourneyShareDraft? {
        let captured = await Task.detached(priority: .userInitiated) {
            try? SharedJourney.capture(route, in: snapshot)
        }.value
        guard let captured else { return nil }
        let draft = drafts[route.id] ?? JourneyShareDraft(
            journey: captured.journey, highlights: captured.highlights, flagged: route.reviewSteps ?? [])
        drafts[route.id] = draft
        draft.origin = .checking
        return draft
    }

    func findOrigin(of draft: JourneyShareDraft, route: Journey, in snapshot: AISnapshot) async {
        let source = await Task.detached(priority: .userInitiated) {
            // A project on another host has no repository here.
            snapshot.root.isFileURL
                ? PublishedSource.find(repositoryURL: snapshot.root, revision: route.revision, files: route.contentIDs) : nil
        }.value
        guard let source else { return draft.origin = .uncommitted }
        draft.origin = await isPublic(source) ? .published(source) : .unconfirmed(source)
    }

    func present(_ draft: JourneyShareDraft, of route: UUID, on window: NSWindow) {
        guard self.draft == nil else { return }
        self.draft = draft
        let link = links[route] ?? JourneyLinkSharing(route: route)
        links[route] = link
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: JourneyShareView(
            draft: draft, link: link,
            cancel: { [weak self, weak window] in self?.dismiss(from: window) },
            save: { [weak self, weak window] in self?.save(draft, from: window) })))
        sheet.styleMask = [.titled, .resizable]
        sheet.title = localized("journey.share.title")
        sheet.setContentSize(NSSize(width: 760, height: 640))
        sheet.contentMinSize = NSSize(width: 560, height: 420)
        window.beginSheet(sheet) { [weak self] _ in
            link.cancelSignIn()
            self?.draft = nil
        }
    }

    private func dismiss(from window: NSWindow?) {
        guard let window, let sheet = window.attachedSheet else { return }
        window.endSheet(sheet)
    }

    private func save(_ draft: JourneyShareDraft, from window: NSWindow?) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.nameFieldStringValue = draft.fileName
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(draft.page().utf8).write(to: url, options: .atomic)
            dismiss(from: window)
            NSWorkspace.shared.open(url)
        } catch { NSAlert(error: error).runModal() }
    }
}

extension MainWindowController {
    func shareJourney(_ journeys: AIJourneyModel) {
        guard let route = journeys.journey, let snapshot = journeys.snapshot,
              !journeys.isStale, !journeys.isVerifying else { return }
        Task { [weak self] in
            guard let draft = await self?.journeySharing.prepare(route, in: snapshot) else {
                guard let self, let window, journeys.journey?.id == route.id else { return }
                journeys.invalidate()
                return NSAlert(localized("journey.share.failed")).beginSheetModal(for: window, completionHandler: nil)
            }
            guard let self, let window, journeys.journey?.id == route.id, window.attachedSheet == nil else { return }
            journeySharing.present(draft, of: route.id, on: window)
            await journeySharing.findOrigin(of: draft, route: route, in: snapshot)
        }
    }
}

struct JourneyShareView: View {
    @Bindable var draft: JourneyShareDraft
    let link: JourneyLinkSharing
    let cancel: () -> Void
    let save: () -> Void
    @State private var confirmsUpload = false

    private var journey: SharedJourney { draft.journey }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(localized("journey.share.intro")).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        field("journey.share.question", text: $draft.journey.question).font(.title3.weight(.semibold))
                        source
                        if !draft.flagged.isEmpty {
                            notice(localizedFormat("journey.reviewSteps",
                                                   draft.flagged.sorted().map { String($0 + 1) }.joined(separator: ", ")))
                        }
                    }
                    item(localized("journey.share.answer"), checked: $draft.journey.answerChecked, id: "answer") {
                        field("journey.share.answer", text: $draft.journey.answer)
                    }
                    // Steps are edited here, never added, removed or moved. The same source can appear twice.
                    let rows = journey.steps.indices.map { (id: "step:\($0)", position: $0) }
                    ForEach(rows, id: \.id) { row in step(row.position) }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(localized("journey.share.note")).font(.headline)
                        Text(localized("journey.share.note.placeholder")).font(.callout).foregroundStyle(.secondary)
                        TextEditor(text: $draft.journey.note).font(.body).frame(height: 84)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
                            .accessibilityLabel(localized("journey.share.note"))
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            if link.isAvailable {
                JourneyLinkStatus(link: link).padding(.horizontal, 20).padding(.top, 12)
            }
            HStack {
                Text(localizedFormat("journey.share.progress", journey.checkedCount, journey.checkCount))
                    .monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityIdentifier("journey.share.progress")
                Spacer()
                Button(localized(link.address == nil ? "main.cancel" : "journey.link.close"), action: cancel)
                    .keyboardShortcut(.cancelAction)
                if link.isAvailable {
                    saveButton
                    Button(localized(link.address == nil ? "journey.link.make" : "journey.link.update")) {
                        if case .published = draft.origin { publish() } else { confirmsUpload = true }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.origin == .checking || link.isBusy)
                    .accessibilityIdentifier("journey.link.make")
                } else {
                    saveButton.buttonStyle(.borderedProminent)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(minWidth: 560, minHeight: 420)
        .alert(localized("journey.link.private"), isPresented: $confirmsUpload) {
            Button(localized("journey.link.make"), action: publish)
            Button(localized("main.cancel"), role: .cancel) {}
        } message: { Text(localizedFormat("journey.link.private.message", draft.files.joined(separator: ", "))) }
    }

    private var saveButton: some View {
        Button(localized("journey.share.save"), action: save)
            .disabled(draft.origin == .checking)
            .accessibilityIdentifier("journey.share.save")
    }

    private func publish() {
        link.publish(title: { draft.journey.question }, page: draft.page)
    }

    @ViewBuilder private var source: some View {
        switch draft.origin {
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(localized("journey.share.checking")).foregroundStyle(.secondary)
            }
        case .published(let source):
            Text(localizedFormat("journey.share.published", source.repository ?? "", String(source.commit.prefix(12))))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        case .unconfirmed(let source):
            notice(source.repository.map { localizedFormat("journey.share.unconfirmed", $0) }
                   ?? localized("journey.share.noRepository"))
        case .uncommitted: notice(localized("journey.share.uncommitted"))
        }
        Text(localizedFormat("journey.share.files", draft.files.joined(separator: ", ")))
            .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func notice(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }

    private func step(_ index: Int) -> some View {
        let step = journey.steps[index]
        return item("\(index + 1). \(step.path):\(step.startLine)–\(step.endLine)",
                    checked: $draft.journey.steps[index].checked, id: String(index)) {
            field("journey.share.stepTitle", text: $draft.journey.steps[index].title).font(.body.weight(.semibold))
            ScrollView([.horizontal, .vertical]) {
                Text(Self.numbered(step)).font(.system(size: 11, design: .monospaced))
                    .fixedSize().textSelection(.enabled).padding(8)
            }
            // Room for a scroll bar that is always shown, which would cover the last line.
            .frame(height: min(CGFloat(step.endLine - step.startLine + 1) * 14 + 34, 260))
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            field("journey.share.explanation", text: $draft.journey.steps[index].explanation)
            // The last one is the answer, above.
            if index < journey.steps.count - 1 {
                field("journey.share.connection", text: $draft.journey.steps[index].connection)
            }
        }
    }

    private static func numbered(_ step: SharedJourney.Step) -> String {
        var lines = step.source.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        let width = String(step.endLine).count
        return lines.enumerated().map { index, line in
            let number = String(step.startLine + index)
            return String(repeating: " ", count: max(0, width - number.count)) + number + "  " + line
        }.joined(separator: "\n")
    }

    private func item(_ title: String, checked: Binding<Bool>, id: String,
                      @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.headline).lineLimit(1).truncationMode(.middle).help(title)
                Spacer()
                Toggle(localized("journey.share.checked"), isOn: checked)
                    .toggleStyle(.checkbox).fixedSize()
                    .accessibilityIdentifier("journey.share.check.\(id)")
            }
            content()
        }
    }

    private func field(_ label: String, text: Binding<String>) -> some View {
        TextField(localized(label), text: text, axis: .vertical)
            .textFieldStyle(.roundedBorder).labelsHidden()
            .help(localized(label)).accessibilityLabel(localized(label))
    }
}
