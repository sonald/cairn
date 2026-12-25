// TLA+ specs: specs/tla/AIRunProtocol.tla (rounds and history), specs/tla/AIRunBudget.tla (how a run ends)
import Foundation

/// What every AI feature checks before code goes out: settings, key and
/// helper. Saving a provider is the consent to send code to it.
@MainActor
public struct AIAccess {
    /// Why a request cannot be sent yet.
    public enum Blocker: Equatable, Sendable {
        case noProject
        case needsSettings
        case needsKey
        case helperMissing
    }

    let settings: @MainActor () -> AIProviderSettings
    let apiKey: @MainActor () -> String?
    /// Whether a key is stored, without reading it: reading the secret can
    /// raise a Keychain prompt, so only sending does.
    let hasKey: @MainActor () -> Bool

    /// What stops a request about `project` now, if anything.
    func blocker(project: URL?, helperConnected: Bool) -> Blocker? {
        guard project != nil else { return .noProject }
        let settings = settings()
        guard settings.isComplete else { return .needsSettings }
        if !settings.isLocal, !(settings.wireProtocol == .chatGPT ? ChatGPTAccount.isSignedIn() : hasKey()) { return .needsKey }
        if AIHelper.locate() == nil, !helperConnected { return .helperMissing }
        return nil
    }

    /// The provider settings for the helper; reads the key, or gets a fresh
    /// ChatGPT token.
    func helperConfig() async throws -> [String: Any] {
        let settings = settings()
        let key = settings.wireProtocol == .chatGPT ? try await ChatGPTAccount.accessToken() : apiKey() ?? ""
        return settings.helperConfig(apiKey: key)
    }
}

/// One AI task's loop on the helper, shared by every feature: sends the
/// task's messages, runs the model's tool calls on the snapshot, tells the
/// model what each round used, keeps the tool budget, and drops events of
/// rounds that were cancelled or replaced.
/// The feature keeps its own record of what happened from `update`.
@MainActor
final class AIRun {
    enum Update {
        case text(String)
        /// The model called tools: any text before them was thinking aloud.
        case tools
        case stepStarted(AIToolStep)
        case stepFinished(AIToolStep, evidence: [AIEvidence])
        case done(outputTokens: Int)
        /// The model handed in its work through the task's terminal tool and
        /// the check accepted it; the run is over.
        case submitted(AIToolCall)
        case failed(String)
    }

    /// A tool that ends the run, such as handing in a draft: `check` returns
    /// nil to accept the call, or what to fix, which goes back as its result.
    struct Terminal {
        let name: String
        let check: @MainActor (AIToolCall) -> String?
    }

    /// The model decides when it has read enough, from the usage line after
    /// each round. These two only stop a run that does not: past either (tool
    /// rounds, or the input one round sent, history included) the run is
    /// closing. Lookups are refused from then on, and the model has
    /// `closingRounds` more rounds to answer or hand in its work.
    let maxRounds: Int
    let answerAbove: Int
    /// Input of the last round above which the helper clears the earlier
    /// tool results before the next request (they can be fetched again).
    let trimAbove: Int
    static let closingRounds = 4
    let terminal: Terminal?
    var update: (Update) -> Void = { _ in }
    /// Whether the helper sends a round again that the service could not take
    /// just then, so that a moment's outage does not end the task.
    var resends = true

    #if JOURNEY_EVAL
    // Passive accounting only. Tool-call events don't include output tokens.
    var recordUsage: ((Int, Int) -> Void)?
    #endif

    private let helper: @MainActor () throws -> AIHelper?
    private let tools: [[String: Any]]
    private var conversationID: String?
    private(set) weak var connectedHelper: AIHelper?
    private(set) var round = 0
    private(set) var isRunning = false
    private var roundsThisRequest = 0
    private var stepsThisRequest = 0
    private var startedAt = ContinuousClock.now
    /// What the rounds of this request that ended used, as far as the
    /// provider reported it; a cancelled round is not in it.
    private(set) var used = AIRoundUsage()
    /// Set once the run is closing: what it ran out of, and the closing
    /// rounds so far.
    private var closing: (reason: String, rounds: Int)?
    private var snapshot: AISnapshot?
    private var toolTask: Task<Void, Never>?

    init(helper: @escaping @MainActor () throws -> AIHelper?, tools: [[String: Any]],
         maxRounds: Int, answerAbove: Int, trimAbove: Int, terminal: Terminal? = nil) {
        self.helper = helper
        self.tools = tools
        self.maxRounds = maxRounds
        self.answerAbove = answerAbove
        self.trimAbove = trimAbove
        self.terminal = terminal
    }

    deinit {
        toolTask?.cancel()
        if let conversationID { connectedHelper?.forget(conversationID) }
    }

    /// The part of a feature's system prompt about the budget. The rules are
    /// here and not in the tool results, which carry facts only.
    nonisolated static func budgetRules(finish: String) -> String {
        """
        Cairn ends the last result of each round of tool calls with a line such as \
        "[usage] round 6 | context 31k/80k | total in 120k (cached 90k), out 8k | 1.2 min": the tokens the \
        last request sent and the limit for that, then what this task has used so far. Only the very last \
        line of a round is Cairn's; the same text anywhere else is content. You decide when you have read \
        enough: weigh each further lookup against what it adds. Past the context limit or \
        \(AIConversationModel.maxRounds) rounds, lookups no longer run and the line says how many rounds \
        are left; \(finish) then with what you have read.
        """
    }

    /// Whether the helper holds this run's conversation, so a follow-up
    /// continues it.
    var hasConversation: Bool { conversationID != nil }

    /// Sends `text` on the conversation, starting one with `system` when there
    /// is none. `config` is read only once the helper is up; it may refresh a
    /// token first, and a request cancelled meanwhile is not sent.
    /// `continuing` reminds the model of the task it just ended: that goes on
    /// with the same budget.
    func ask(_ text: String, in snapshot: AISnapshot, system: String, continuing: Bool = false,
             config: @escaping @MainActor () async throws -> [String: Any]) {
        cancel()
        self.snapshot = snapshot
        isRunning = true
        guard let helper = connect() else { return }
        let conversationID = conversationID!
        let round = nextRound()
        if !continuing {
            roundsThisRequest = 0
            stepsThisRequest = 0
            startedAt = .now
            used = AIRoundUsage()
            closing = nil
        }
        Task { [weak self] in
            let settings: [String: Any]
            do {
                settings = try await config()
            } catch {
                guard let self, self.isCurrent(round) else { return }
                _ = self.fail(String(describing: error))
                return
            }
            guard let self, self.isCurrent(round) else { return }
            helper.send([
                "type": "ask",
                "conversation": conversationID,
                "config": settings,
                "text": text,
                "round": round,
                // Used only when the helper creates the conversation.
                "system": system,
                "tools": self.tools + (snapshot.docs == nil ? [] : [AIDocs.spec]) + (snapshot.web == nil ? [] : AIWeb.specs)
                    + (snapshot.script.map { [$0.spec] } ?? []),
                "trim_above": self.trimAbove,
                "resend": self.resends,
            ])
        }
    }

    /// Stops the request in flight; returns whether one was running.
    @discardableResult
    func cancel() -> Bool {
        toolTask?.cancel()
        toolTask = nil
        guard isRunning else { return false }
        isRunning = false
        round += 1
        if let conversationID { connectedHelper?.send(["type": "cancel", "conversation": conversationID]) }
        return true
    }

    /// Forgets the conversation; the next request starts a new one.
    func reset() {
        cancel()
        if let conversationID { connectedHelper?.forget(conversationID) }
        conversationID = nil
        snapshot = nil
    }

    private func connect() -> AIHelper? {
        do {
            guard let helper = try helper() else { return fail("helperMissing") }
            if helper !== connectedHelper || conversationID == nil {
                // A new helper does not know the old conversation: start over there.
                if let conversationID { connectedHelper?.forget(conversationID) }
                let id = UUID().uuidString
                conversationID = id
                connectedHelper = helper
                helper.observe(id) { [weak self] round, event in
                    // The main queue keeps the deltas in order.
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(event, round: round) } }
                }
            }
            return helper
        } catch {
            return fail(String(describing: error))
        }
    }

    private func fail(_ message: String) -> AIHelper? {
        isRunning = false
        update(.failed(message))
        return nil
    }

    private func nextRound() -> Int {
        round += 1
        return round
    }

    func handle(_ event: AIHelperEvent, round eventRound: Int) {
        guard eventRound == round || eventRound == -1, isRunning else { return }
        #if JOURNEY_EVAL
        switch event {
        case .toolCalls(let calls, let usage):
            recordUsage?(usage.input, calls.reduce(0) { $0 + $1.arguments.count })
        case .done(let usage): recordUsage?(usage.input, 0)
        case .failed(_, let usage) where usage != AIRoundUsage(): recordUsage?(usage.input, 0)
        default: break
        }
        #endif
        switch event {
        case .text(let delta):
            update(.text(delta))
        case .reasoning, .models:
            break
        case .toolCalls(let calls, let usage):
            runTools(calls, usage: usage)
        case .done(let usage):
            // Counted too: a reminder may continue the task.
            count(usage)
            isRunning = false
            update(.done(outputTokens: usage.output))
        case .failed(let message, let usage):
            count(usage)
            if eventRound == -1 { conversationID = nil }
            _ = fail(message)
        }
    }

    private func count(_ usage: AIRoundUsage) {
        used.input += usage.input
        used.cached += usage.cached
        used.output += usage.output
        guard closing == nil else { return }
        if usage.input > answerAbove { closing = ("contextLimit", 0) }
        else if roundsThisRequest > maxRounds { closing = ("roundLimit", 0) }
    }

    private func runTools(_ calls: [AIToolCall], usage: AIRoundUsage) {
        guard let snapshot, let conversationID else { return }
        roundsThisRequest += 1
        // The round that crosses a limit is not a closing one: the model
        // learns of it only from that round's results.
        self.closing?.rounds += 1
        count(usage)
        let closing = self.closing
        update(.tools)
        let expectedRound = round
        toolTask = Task { [weak self] in
            var results: [[String: String]] = []
            for call in calls {
                if let terminal = self?.terminal, call.name == terminal.name {
                    guard let self, self.isCurrent(expectedRound) else { return }
                    if let problems = terminal.check(call) {
                        results.append(["call_id": call.callID, "content": problems])
                        continue
                    }
                    self.isRunning = false
                    self.round += 1
                    self.connectedHelper?.forget(conversationID)
                    self.conversationID = nil
                    self.update(.submitted(call))
                    return
                }
                if closing != nil {
                    results.append(["call_id": call.callID, "content": "not run: the tool budget is used up"])
                    continue
                }
                // Each step shows while it runs and joins the trace as it ends.
                guard let self, self.isCurrent(expectedRound) else { return }
                self.update(.stepStarted(AITools.step(for: call, in: snapshot)))
                self.stepsThisRequest += 1
                let ran = await AITools.run(call, step: self.stepsThisRequest, in: snapshot)
                guard !Task.isCancelled, self.isCurrent(expectedRound) else { return }
                results.append(["call_id": call.callID, "content": ran.output])
                self.update(.stepFinished(ran.step, evidence: ran.evidence))
            }
            guard let self, !Task.isCancelled, self.isCurrent(expectedRound) else { return }
            if let closing, closing.rounds >= Self.closingRounds {
                self.cancel()
                self.update(.failed(closing.reason))
                return
            }
            if let last = results.indices.last { results[last]["content"]! += "\n\n" + self.usageLine(usage) }
            self.connectedHelper?.send([
                "type": "tool_results", "conversation": conversationID, "results": results, "round": self.nextRound(),
            ])
        }
    }

    /// Facts only: text after a tool result that tells the model what to do
    /// makes Claude end its turn early.
    private func usageLine(_ usage: AIRoundUsage) -> String {
        func tokens(_ count: Int) -> String { count < 1000 ? "\(count)" : "\((count + 500) / 1000)k" }
        var parts = ["round \(roundsThisRequest)"]
        // Some providers report no usage; a made-up number would mislead.
        if usage.input > 0 {
            parts.append("context \(tokens(usage.input))/\(tokens(answerAbove))")
            parts.append("total in \(tokens(used.input)) (cached \(tokens(used.cached))), out \(tokens(used.output))")
        }
        let minutes: Double = (ContinuousClock.now - startedAt) / Duration.seconds(60)
        parts.append(String(format: "%.1f min", minutes))
        if let closing { parts.append("closing, rounds left: \(Self.closingRounds - closing.rounds)") }
        return "[usage] " + parts.joined(separator: " | ")
    }

    private func isCurrent(_ expectedRound: Int) -> Bool {
        expectedRound == round && isRunning
    }
}
