import CodeInsightAI
import SwiftUI

/// The route stays in the guide panel while the main reader follows the user's
/// own jumps. Only a confirmed reader navigation changes the saved index.
struct JourneyView: View {
    weak var panel: GuidePanelController?
    let model: AIJourneyModel
    var blocker: AIAccess.Blocker?
    var active = false
    var exploring = false
    var pending = false
    @State private var strategy: AIJourneyModel.Strategy = .planned
    @State private var hasJev = false
    @State private var confirmJev = false
    @State private var question = ""
    @State private var composing = false
    @State private var missingContext = false
    @FocusState private var focused: Bool

    private var canOpen: Bool { !model.isStale && !model.isVerifying && !pending && !model.state.isRunning }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.snapshot == nil {
                Text(localized("ai.empty.noProject")).foregroundStyle(.secondary)
                Spacer()
            } else {
                if !model.journeys.isEmpty { library }
                if model.state.isRunning {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(model.question).lineLimit(2)
                        Spacer()
                        Button(localized("guide.stop")) { model.cancel() }
                            .accessibilityIdentifier("journey.stop")
                    }
                    if let stage = model.stage {
                        Text(localized("journey.stage." + stage)).font(.callout.weight(.medium))
                    }
                    Text(model.runningStep.map { AITurnView.describe($0, running: true) }
                         ?? model.steps.last.map { AITurnView.describe($0) }
                         ?? localized("ai.status.thinking"))
                        .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                } else {
                    strategyMenu
                    status
                    if composing || model.journey == nil { composer }
                }
                if let route = model.journey, !composing, !model.state.isRunning {
                    routeBody(route)
                    if !model.isStale || active { Divider(); navigation(route) }
                } else {
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { refreshJevAvailability() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            refreshJevAvailability()
        }
        .alert(localized("journey.jev.confirm"), isPresented: $confirmJev) {
            Button(localized("app.cancel"), role: .cancel) {}
            Button(localized("journey.jev.enable")) {
                if AIKeychain.jev.exists() { strategy = .selective }
            }
        } message: {
            Text(localized("journey.jev.notice"))
        }
        .onChange(of: model.isStale) {
            if model.isStale { panel?.hideReaderNote() }
        }
        .onChange(of: model.snapshot?.root) {
            confirmJev = false
            strategy = .planned
            question = ""
            composing = false
            missingContext = false
        }
        .onChange(of: model.journey?.id) {
            guard model.state == .done else { return }
            question = ""
            // A route the reader just asked for starts at its source.
            panel?.openGeneratedJourney()
        }
    }

    // Check only item attributes. The scoring client reads the key on demand.
    private func refreshJevAvailability() {
        hasJev = AIKeychain.jev.exists()
    }

    private var canGenerate: Bool { blocker == nil && (strategy != .selective || hasJev) }

    private var strategyMenu: some View {
        VStack(alignment: .leading, spacing: 5) {
            Menu {
                Button(localized("journey.strategy.original")) { strategy = .original }
                Button(localized("journey.strategy.planned")) { strategy = .planned }
                Button(localized("journey.strategy.semantic")) { strategy = .semantic }
                Button(localized("journey.strategy.selective")) { confirmJev = true }
                    .disabled(!hasJev)
                if !hasJev {
                    Divider()
                    Button(localized("journey.jev.setup")) { panel?.onShowSettings?() }
                }
            } label: {
                Label(localized("journey.strategy." + strategy.rawValue), systemImage: "slider.horizontal.3")
            }
            .menuStyle(.borderlessButton).fixedSize().controlSize(.small)
            .accessibilityIdentifier("journey.strategy")
            if strategy == .selective {
                Text(localized(hasJev ? "journey.jev.summary" : "journey.jev.setup"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var library: some View {
        HStack {
            Menu {
                ForEach(model.journeys) { route in
                    Button {
                        panel?.onJourneyDismiss?()
                        composing = false
                        model.select(route.id)
                    } label: {
                        Text((route.id == model.journey?.id ? "✓ " : "") + String(route.question.prefix(54))
                             + " · " + route.createdAt.formatted(date: .numeric, time: .standard))
                    }
                }
            } label: {
                Label(localized("journey.saved"), systemImage: "books.vertical")
            }
            .menuStyle(.borderlessButton).fixedSize().accessibilityIdentifier("journey.saved")
            Spacer()
            Button {
                composing.toggle()
                focused = composing
            } label: {
                Label(localized(composing ? "journey.close" : "journey.new"),
                      systemImage: composing ? "xmark" : "plus")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("journey.new")
            if let route = model.journey, !composing {
                Menu {
                    Button(localized("journey.share")) { panel?.onShareJourney?() }
                        .disabled(!canOpen).accessibilityIdentifier("journey.share")
                    Button(localized("journey.freeze")) { panel?.onFreeze?() }
                        .disabled(!canOpen).accessibilityIdentifier("journey.freeze")
                    Button(localized("guide.regenerate")) { generate(route.question) }
                        .disabled(!canGenerate).accessibilityIdentifier("journey.regenerate")
                    Divider()
                    Text(localizedFormat("guide.written", route.model,
                                         route.createdAt.formatted(date: .abbreviated, time: .shortened)))
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 14))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(localized("journey.actions"))
                .help(localized("journey.actions"))
            }
        }
        .font(.callout).foregroundStyle(.secondary).disabled(model.state.isRunning)
    }

    @ViewBuilder private var status: some View {
        if blocker?.isInSettings == true {
            Button(localized("ai.openSettings")) { panel?.onShowSettings?() }
        } else if blocker == .helperMissing {
            Text(localized("ai.helper.missing"))
        }
        switch model.state {
        case .failed(let message): retry(localized("ai.status.failed") + " " + reason(message))
        case .cancelled: retry(localized("ai.status.stopped"))
        default: EmptyView()
        }
    }

    private func reason(_ message: String) -> String {
        switch message {
        case "journeyTimeout": localized("journey.timeout")
        case "providerChanged": localized("journey.providerChanged")
        case "decisionFailed": localized("journey.jev.failed")
        case "questionTooLong": localized("journey.tooLong")
        case "noDraft": localized("journey.noDraft")
        case "stale": localized("journey.stale")
        case "roundLimit": localized("journey.limit")
        default: AISettingsView.describe(message)
        }
    }

    private func retry(_ message: String) -> some View {
        HStack {
            Text(message).lineLimit(3).help(message).font(.callout).textSelection(.enabled)
            Spacer()
            Button(localized("journey.retry")) { generate(model.question) }
                .disabled(!canGenerate || model.question.isEmpty)
                .accessibilityIdentifier("journey.retry")
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.journey == nil {
                Text(localized("journey.intro")).font(.callout).foregroundStyle(.secondary)
            }
            TextField(localized("journey.placeholder"), text: $question, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(3...7).focused($focused)
                .padding(10).background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused ? Color.accentColor : Color.secondary.opacity(0.4)))
                .accessibilityIdentifier("journey.question")
            HStack {
                Button(localized("journey.context")) {
                    guard let context = panel?.journeyContext?() else { missingContext = true; return }
                    missingContext = false
                    question = question.isEmpty ? localizedFormat("journey.seed", context) : question + " · " + context
                    focused = true
                }
                .buttonStyle(.link).accessibilityIdentifier("journey.context")
                Spacer()
                Button(localized("journey.generate")) { generate(question) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canGenerate || question.utf8.count > 4096 || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("journey.generate")
            }
            .controlSize(.small)
            if question.utf8.count > 4096 { Text(localized("journey.tooLong")).font(.caption).foregroundStyle(.orange) }
            if missingContext { Text(localized("journey.missing")).font(.caption) }
        }
    }

    private func generate(_ text: String) {
        if strategy == .selective { refreshJevAvailability() }
        guard canGenerate, !model.state.isRunning else { return }
        panel?.onJourneyDismiss?()
        composing = false
        missingContext = false
        question = text
        let chinese = Bundle.module.preferredLocalizations.first?.hasPrefix("zh") == true
        model.generate(question: text, language: chinese ? "Simplified Chinese" : "English", strategy: strategy)
    }

    private func routeBody(_ route: Journey) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(route.question).font(.system(size: 15, weight: .semibold))
                .lineSpacing(3).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                .help(route.question).textSelection(.enabled)
            if let flagged = route.reviewSteps, !flagged.isEmpty {
                Text(localizedFormat("journey.reviewSteps", flagged.map { String($0 + 1) }.joined(separator: ", ")))
                    .foregroundStyle(.orange).font(.callout)
            }
            if let shared = route.shared {
                Text(localizedFormat("journey.shared", shared.checked.filter { $0 }.count + (shared.answerChecked ? 1 : 0),
                                     shared.checked.count + 1))
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("journey.shared")
                if !shared.note.isEmpty {
                    DisclosureGroup(localized("journey.page.note")) {
                        ScrollView {
                            JourneyNote.prose(shared.note).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 160)
                    }
                    .font(.callout)
                }
            }
            if model.isStale {
                Label(localized("journey.stale"), systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
            HStack(spacing: 10) {
                if model.isVerifying || pending {
                    ProgressView().controlSize(.mini)
                }
                ProgressView(value: Double(route.index + 1), total: Double(route.steps.count))
                    .controlSize(.mini)
                Text("\(route.index + 1) / \(route.steps.count)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .frame(height: 18)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        // A saved route is immutable. The same source can appear more than once.
                        let rows = route.steps.enumerated().map {
                            (id: "\(route.id):\($0.offset)", position: $0.offset, item: $0.element)
                        }
                        ForEach(rows, id: \.id) { row in
                            step(row.item, index: row.position, current: row.position == route.index,
                                 unchecked: route.shared.map { !$0.checked[row.position] } ?? false)
                                .id(row.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: route.index, initial: true) { _, index in
                    proxy.scrollTo("\(route.id):\(index)", anchor: .top)
                }
            }
            .id(route.id)
        }
    }

    private func step(_ item: Journey.Step, index: Int, current: Bool, unchecked: Bool) -> some View {
        let location = "\(item.path):\(item.startLine)–\(item.endLine)"
        let filename = (item.path as NSString).lastPathComponent
        let note = model.isStale || (current && (!active || exploring))
            ? JourneyNote(panel: panel, item: item, canAsk: canOpen && blocker == nil) : nil
        return VStack(alignment: .leading, spacing: 8) {
            // The explanation belongs to the button: a click on it opens the step too.
            Button { panel?.onJourneyStep?(index) } label: {
              VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 9) {
                    Text("\(index + 1)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .frame(width: 21, height: 21)
                        .foregroundStyle(current ? Color(nsColor: .selectedMenuItemTextColor) : .secondary)
                        .background(current ? Color.accentColor : Color.secondary.opacity(0.10), in: Circle())
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        JourneyNote.prose(item.title).font(.system(size: 13, weight: current ? .semibold : .medium))
                            .multilineTextAlignment(.leading).lineSpacing(2)
                        HStack(spacing: 5) {
                            Text(filename).lineLimit(1).truncationMode(.middle)
                            Text("·").fixedSize()
                            Text("\(item.startLine)–\(item.endLine)").fixedSize()
                            if unchecked { Text("· " + localized("journey.page.unchecked")).fixedSize() }
                        }
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // A stale route cannot open: its text stays outside the disabled button.
                if let note, !model.isStale { note.prose.multilineTextAlignment(.leading) }
              }
              .padding(9).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!canOpen).help(location)
            .accessibilityLabel("\(index + 1). \(item.title), \(location)")
            .accessibilityValue(note == nil || model.isStale ? "" : item.explanation + " " + item.connection)
            .accessibilityIdentifier("journey.step.\(index)")
            if let note, model.isStale || note.hasFollowUp {
                VStack(alignment: .leading, spacing: 6) {
                    if model.isStale { note.prose.textSelection(.enabled) }
                    note.followUp
                }
                .padding(.horizontal, 10).padding(.bottom, 10)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.accentColor.opacity(current ? 0.085 : 0), in: RoundedRectangle(cornerRadius: 8))
    }

    private func navigation(_ route: Journey) -> some View {
        HStack {
            if active {
                Button(localized("journey.exit")) { panel?.onJourneyExit?() }
                    .accessibilityIdentifier("journey.exit")
                Spacer()
            }
            if exploring || !active {
                Button { panel?.onJourneyStep?(route.index) } label: {
                    Text(localizedFormat(exploring ? "journey.return" : "journey.start", route.index + 1))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).disabled(!canOpen)
                .accessibilityIdentifier(exploring ? "journey.return" : "journey.start")
            } else {
                Button(localized("journey.previous")) { panel?.onJourneyStep?(route.index - 1) }
                    .disabled(!canOpen || route.index == 0).accessibilityIdentifier("journey.previous")
                let last = route.index == route.steps.count - 1
                Button(localized(last ? "journey.restart" : "journey.next")) {
                    panel?.onJourneyStep?(last ? 0 : route.index + 1)
                }
                .buttonStyle(.borderedProminent).disabled(!canOpen).accessibilityIdentifier("journey.next")
            }
        }
        .controlSize(.regular)
    }
}

/// Keep the route compact while reading. The same explanation is available
/// inline when previewing a saved route without opening the source.
struct JourneyNote: View {
    weak var panel: GuidePanelController?
    let item: Journey.Step
    let canAsk: Bool

    // Older journeys may quote identifiers with Markdown delimiters.
    // Only style inline code. All other model text, including links, stays inert.
    fileprivate static func prose(_ text: String) -> Text {
        var result = AttributedString()
        var rest = text[...]
        while let match = rest.firstMatch(of: #/`([^`\n]+)`/#) {
            result += AttributedString(rest[..<match.range.lowerBound])
            var code = AttributedString(match.1)
            code.font = .system(size: 12, design: .monospaced)
            result += code
            rest = rest[match.range.upperBound...]
        }
        result += AttributedString(rest)
        return Text(result)
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    Self.prose(item.title).font(.headline)
                    VStack(alignment: .leading, spacing: 6) {
                        prose.textSelection(.enabled)
                        followUp
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18).padding(.vertical, 12)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    var prose: some View {
        VStack(alignment: .leading, spacing: 6) {
            Self.prose(item.explanation).lineSpacing(3)
            Self.prose(item.connection).font(.callout).lineSpacing(2).foregroundStyle(.secondary)
        }
    }

    var hasFollowUp: Bool {
        item.followUp?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    @ViewBuilder var followUp: some View {
        if hasFollowUp, let question = item.followUp {
            Button {
                panel?.onAsk?("\(item.path):\(item.startLine)–\(item.endLine)\n" + question)
            } label: {
                Label { Self.prose(question) } icon: { Image(systemName: "bubble.left") }
                    .font(.callout).multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain).foregroundStyle(.tint).disabled(!canAsk)
        }
    }
}
