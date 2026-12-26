---------------------------- MODULE AIRunProtocol ----------------------------
(*
 * Formal TLA+ model of Cairn's asynchronous AI tool-loop & conversation history:
 *   Sources/CodeInsightAI/AIRun.swift
 *   Sources/CodeInsightAI/AIHelper.swift
 *   Helpers/cairn-ai/src/main.rs
 *
 * Models the two-process FIFO pipe protocol (Cairn @MainActor <-> cairn-ai Rust):
 *   - Ask, ToolResults, Cancel, Terminal tool submission, MaxTokens truncation,
 *     and provider error paths.
 *   - Conversation history validity required by LLM providers (Anthropic/OpenAI):
 *     strict turn alternation, no orphan tool_result, no dangling tool_use,
 *     and single active streaming round per conversation.
 *
 *   - `abort()` stops a tokio task only at its next yield, so an aborted round may
 *     still reach the conversation lock and try to commit or roll back.
 *
 *   - A round that the service could not take (5xx) waits and sends its request again. An
 *     ask, a cancel or a close may land during the wait. AIRetry.tla takes that step apart.
 *
 *   - The helper checks that tool results answer the pending call and rejects them
 *     otherwise. FixRoundOwnership already keeps that from happening, so the check is a
 *     backup: the model always has it, and NoRejectedToolResults says it is never needed.
 *
 * Toggle the four Fix* constants in the .cfg file:
 *   - All FALSE : the implementation before the fixes
 *   - All TRUE  : the current Swift + Rust implementation
 *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxRound,                   \* Small bound on round counter (e.g. 3)
    FixTerminalSendResult,      \* AIRun.swift:236 send terminal tool result (or close/ack) before ending
    FixRollbackFailedUserTurn,  \* main.rs:190,200,371 rollback unanswered User turn on cancel/error
    FixDropDanglingOnCancel,    \* main.rs:227,371 drop unanswered AsstToolCall on cancel/truncation
    FixRoundOwnership           \* main.rs owned_by_this_round: only the tracked round may commit or roll back

ASSUME MaxRound \in Nat /\ MaxRound >= 2

(* History entry types *)
\* Each element is a record: [kind \in {"User", "AsstText", "AsstTool", "ToolRes"}, r \in 1..MaxRound]

VARIABLES
    \* --- Cairn (@MainActor AIRun) state ---
    swiftRound,         \* 0..MaxRound
    isRunning,          \* BOOLEAN
    toolTaskRound,      \* 0..MaxRound (0 = no toolTask running)
    toolIsTerminal,     \* BOOLEAN: pending tool call is the terminal tool

    \* --- Pipes (FIFO queues) ---
    toRust,             \* Seq of [type \in {"ask", "tool_results", "cancel"}, r \in 0..MaxRound]
    toSwift,            \* Seq of [type \in {"done", "tool_calls", "error"}, r \in 1..MaxRound, term \in BOOLEAN]

    \* --- cairn-ai (Rust helper) state ---
    history,            \* Seq of [kind, r]
    activeRounds,       \* SUBSET (1..MaxRound): spawned run_round tasks not yet aborted (should be <= 1!)
    abortedRounds,      \* SUBSET (1..MaxRound): aborted tasks that have not yielded yet
    trackedRound,       \* 0..MaxRound: Conversation.round, the handle cancel can abort (0 = None)
    lastSentValid,      \* BOOLEAN: witness that every request sent to LLM had valid history and was the tracked round's
    rejectedToolRes,    \* BOOLEAN: witness that the helper rejected tool_results Cairn sent
    consecSameRole      \* BOOLEAN: witness that two User or two Asst messages appeared consecutively

vars == <<
    swiftRound, isRunning, toolTaskRound, toolIsTerminal,
    toRust, toSwift,
    history, activeRounds, lastSentValid, rejectedToolRes, consecSameRole,
    abortedRounds, trackedRound
>>

-----------------------------------------------------------------------------
(* Helpers *)

IsAsst(k) == k \in {"AsstText", "AsstTool"}

HistoryHasConsecSameRole(h) ==
    \E i \in 1..Len(h) :
        /\ i < Len(h)
        /\ \/ (h[i].kind = "User" /\ h[i+1].kind = "User")
           \/ (IsAsst(h[i].kind) /\ IsAsst(h[i+1].kind))

HistoryHasOrphanToolRes(h) ==
    \E i \in 1..Len(h) :
        h[i].kind = "ToolRes" /\
        (i = 1 \/ h[i-1].kind /= "AsstTool" \/ h[i-1].r /= h[i].r)

HistoryTailKind(h) == IF Len(h) = 0 THEN "Empty" ELSE h[Len(h)].kind

DropTrailingAsstTool(h) ==
    IF Len(h) > 0 /\ h[Len(h)].kind = "AsstTool"
    THEN SubSeq(h, 1, Len(h) - 1)
    ELSE h

DropTrailingUser(h) ==
    IF Len(h) > 0 /\ h[Len(h)].kind = "User"
    THEN SubSeq(h, 1, Len(h) - 1)
    ELSE h

-----------------------------------------------------------------------------
Init ==
    /\ swiftRound = 0
    /\ isRunning = FALSE
    /\ toolTaskRound = 0
    /\ toolIsTerminal = FALSE
    /\ toRust = <<>>
    /\ toSwift = <<>>
    /\ history = <<>>
    /\ activeRounds = {}
    /\ abortedRounds = {}
    /\ trackedRound = 0
    /\ lastSentValid = TRUE
    /\ rejectedToolRes = FALSE
    /\ consecSameRole = FALSE

-----------------------------------------------------------------------------
(* --- Cairn (Swift @MainActor) Actions --- *)

(* AIRun.ask() — L115-148: cancels any active run, bumps round, sends "ask" *)
SwiftAsk ==
    /\ swiftRound < MaxRound
    /\ Len(toRust) < 3
    /\ LET r == swiftRound + 1
           q1 == IF isRunning THEN Append(toRust, [type |-> "cancel", r |-> 0]) ELSE toRust
       IN /\ swiftRound' = r
          /\ isRunning' = TRUE
          /\ toolTaskRound' = 0
          /\ toolIsTerminal' = FALSE
          /\ toRust' = Append(q1, [type |-> "ask", r |-> r])
    /\ UNCHANGED <<toSwift, history, activeRounds, lastSentValid, rejectedToolRes, consecSameRole, abortedRounds, trackedRound>>

(* AIRun.cancel() — L152-160 *)
SwiftCancel ==
    /\ isRunning
    /\ swiftRound < MaxRound
    /\ Len(toRust) < 3
    /\ isRunning' = FALSE
    /\ swiftRound' = swiftRound + 1
    /\ toolTaskRound' = 0
    /\ toolIsTerminal' = FALSE
    /\ toRust' = Append(toRust, [type |-> "cancel", r |-> 0])
    /\ UNCHANGED <<toSwift, history, activeRounds, lastSentValid, rejectedToolRes, consecSameRole, abortedRounds, trackedRound>>

(* AIRun.handle(event, round) — L201-217 *)
SwiftRecvEvent ==
    /\ Len(toSwift) > 0
    /\ LET ev == Head(toSwift)
       IN /\ toSwift' = Tail(toSwift)
          /\ IF ev.r /= swiftRound \/ ~isRunning
             THEN UNCHANGED <<isRunning, toolTaskRound, toolIsTerminal>>
             ELSE IF ev.type = "done" \/ ev.type = "error"
                  THEN /\ isRunning' = FALSE
                       /\ toolTaskRound' = 0
                       /\ toolIsTerminal' = FALSE
                  ELSE \* ev.type = "tool_calls" -> spawns toolTask
                       /\ toolTaskRound' = ev.r
                       /\ toolIsTerminal' = ev.term
                       /\ UNCHANGED isRunning
    /\ UNCHANGED <<swiftRound, toRust, history, activeRounds, lastSentValid, rejectedToolRes, consecSameRole, abortedRounds, trackedRound>>

(* AIRun.runTools() finishes normal tool call & sends tool_results — L260-262 *)
SwiftSendToolResults ==
    /\ toolTaskRound /= 0
    /\ ~toolIsTerminal
    /\ swiftRound < MaxRound
    /\ Len(toRust) < 3
    /\ toolTaskRound = swiftRound
    /\ isRunning
    /\ LET nextR == swiftRound + 1
       IN /\ swiftRound' = nextR
          /\ toolTaskRound' = 0
          /\ toRust' = Append(toRust, [type |-> "tool_results", r |-> toolTaskRound, nextR |-> nextR])
    /\ UNCHANGED <<isRunning, toolIsTerminal, toSwift, history, activeRounds, lastSentValid, rejectedToolRes, consecSameRole, abortedRounds, trackedRound>>

(* AIRun.runTools() accepts terminal tool — L230-239.
   BUG in current code: sets isRunning = FALSE and returns WITHOUT sending
   a tool_result or notifying Rust -> leaves unanswered AsstTool in history!
   With FixTerminalSendResult: sends cancel/close or drops the pending turn cleanly. *)
SwiftAcceptTerminal ==
    /\ toolTaskRound /= 0
    /\ toolIsTerminal
    /\ toolTaskRound = swiftRound
    /\ isRunning
    /\ Len(toRust) < 3
    /\ isRunning' = FALSE
    /\ toolTaskRound' = 0
    /\ toolIsTerminal' = FALSE
    /\ toRust' = IF FixTerminalSendResult
                 THEN Append(toRust, [type |-> "cancel", r |-> 0])
                 ELSE toRust
    /\ UNCHANGED <<swiftRound, toSwift, history, activeRounds, lastSentValid, rejectedToolRes, consecSameRole, abortedRounds, trackedRound>>

-----------------------------------------------------------------------------
(* --- cairn-ai (Rust Helper) Actions --- *)

(* round.abort() on Conversation.round, then `next` becomes the tracked round (0 = none).
   Only the tracked round can be aborted; the task itself stops later (RustAbortLands). *)
AbortTracked(next) ==
    /\ activeRounds' = (activeRounds \ {trackedRound}) \cup (IF next = 0 THEN {} ELSE {next})
    /\ abortedRounds' = abortedRounds \cup (activeRounds \cap {trackedRound})
    /\ trackedRound' = next

(* main.rs:329-391 handle(line) *)
RustHandleRequest ==
    /\ Len(toRust) > 0
    /\ LET req == Head(toRust)
       IN /\ toRust' = Tail(toRust)
          /\ IF req.type = "ask"
             THEN \* L336-359: aborts previous round, drops unanswered AsstTool, pushes User, spawns run_round
                  LET h1 == DropTrailingAsstTool(history)
                      h2 == IF FixRollbackFailedUserTurn THEN DropTrailingUser(h1) ELSE h1
                      h3 == Append(h2, [kind |-> "User", r |-> req.r])
                  IN /\ history' = h3
                     /\ AbortTracked(req.r)
                     /\ consecSameRole' = (consecSameRole \/ HistoryHasConsecSameRole(h3))
                     /\ lastSentValid' = (lastSentValid /\ ~HistoryHasConsecSameRole(h3) /\ ~HistoryHasOrphanToolRes(h3))
                     /\ UNCHANGED <<rejectedToolRes, toSwift>>
             ELSE IF req.type = "tool_results"
             THEN \* matches_pending_tool_calls: results that answer no pending call are rejected
                  LET validTail == Len(history) > 0
                                   /\ history[Len(history)].kind = "AsstTool"
                                   /\ history[Len(history)].r = req.r
                                   /\ trackedRound = 0
                  IN IF validTail
                     THEN /\ history' = Append(history, [kind |-> "ToolRes", r |-> req.r])
                          /\ activeRounds' = activeRounds \cup {req.nextR}
                          /\ trackedRound' = req.nextR
                          /\ UNCHANGED <<abortedRounds, rejectedToolRes, consecSameRole, lastSentValid, toSwift>>
                     ELSE /\ rejectedToolRes' = TRUE
                          /\ UNCHANGED <<history, activeRounds, abortedRounds, trackedRound, consecSameRole, lastSentValid, toSwift>>
             ELSE \* req.type = "cancel" (L370-375)
                  LET h1 == IF FixDropDanglingOnCancel THEN DropTrailingAsstTool(history) ELSE history
                      h2 == IF FixRollbackFailedUserTurn THEN DropTrailingUser(h1) ELSE h1
                  IN /\ AbortTracked(0)
                     /\ history' = h2
                     /\ UNCHANGED <<rejectedToolRes, consecSameRole, lastSentValid, toSwift>>
    /\ UNCHANGED <<swiftRound, isRunning, toolTaskRound, toolIsTerminal>>

(* An aborted task stops, at a yield or because it finds it is no longer tracked *)
RustAbortLands(r) ==
    /\ r \in abortedRounds
    /\ abortedRounds' = abortedRounds \ {r}
    /\ UNCHANGED <<swiftRound, isRunning, toolTaskRound, toolIsTerminal, toRust, toSwift,
                   history, activeRounds, trackedRound, lastSentValid, rejectedToolRes, consecSameRole>>

(* A round, aborted or not, takes the lock to commit or roll back. Before the fix it did so
   unconditionally and cleared Conversation.round, whichever round that belonged to. *)
RoundEnds(r) ==
    /\ r \in activeRounds \cup abortedRounds
    /\ FixRoundOwnership => r = trackedRound
    /\ activeRounds' = activeRounds \ {r}
    /\ abortedRounds' = abortedRounds \ {r}
    /\ trackedRound' = 0

(* main.rs stream_round after resend_wait: holding the lock, the round checks that it is still the
   tracked one and sends the history as it is now. Nothing of the refused attempt was recorded, so
   the history still ends with what this round has to answer. *)
RustRoundResends(r) ==
    /\ r \in activeRounds \cup abortedRounds
    /\ FixRoundOwnership => r = trackedRound
    /\ lastSentValid' = (/\ lastSentValid
                         /\ r = trackedRound
                         /\ HistoryTailKind(history) \in {"User", "ToolRes"}
                         /\ ~HistoryHasConsecSameRole(history)
                         /\ ~HistoryHasOrphanToolRes(history))
    /\ UNCHANGED <<swiftRound, isRunning, toolTaskRound, toolIsTerminal, toRust, toSwift,
                   history, activeRounds, abortedRounds, trackedRound, rejectedToolRes, consecSameRole>>

(* main.rs:161-240 run_round finishes with Done (text answer) *)
RustRoundDone(r) ==
    /\ RoundEnds(r)
    /\ Len(toSwift) < 3
    /\ LET h1 == Append(history, [kind |-> "AsstText", r |-> r])
       IN /\ history' = h1
          /\ toSwift' = Append(toSwift, [type |-> "done", r |-> r, term |-> FALSE])
          /\ consecSameRole' = (consecSameRole \/ HistoryHasConsecSameRole(h1))
    /\ UNCHANGED <<swiftRound, isRunning, toolTaskRound, toolIsTerminal, toRust, lastSentValid, rejectedToolRes>>

(* main.rs:161-240 run_round finishes with ToolCalls (normal or terminal) *)
RustRoundToolCalls(r, isTerm) ==
    /\ RoundEnds(r)
    /\ Len(toSwift) < 3
    /\ LET h1 == Append(history, [kind |-> "AsstTool", r |-> r])
       IN /\ history' = h1
          /\ toSwift' = Append(toSwift, [type |-> "tool_calls", r |-> r, term |-> isTerm])
          /\ consecSameRole' = (consecSameRole \/ HistoryHasConsecSameRole(h1))
    /\ UNCHANGED <<swiftRound, isRunning, toolTaskRound, toolIsTerminal, toRust, lastSentValid, rejectedToolRes>>

(* main.rs:200, 227-230 run_round fails with provider error OR MaxTokens truncation *)
RustRoundError(r, wasTruncatedToolCall) ==
    /\ RoundEnds(r)
    /\ Len(toSwift) < 3
    /\ LET h1 == IF wasTruncatedToolCall
                 THEN IF FixDropDanglingOnCancel THEN history
                      ELSE Append(history, [kind |-> "AsstTool", r |-> r])
                 ELSE IF FixRollbackFailedUserTurn THEN DropTrailingUser(history)
                      ELSE history
       IN /\ history' = h1
          /\ toSwift' = Append(toSwift, [type |-> "error", r |-> r, term |-> FALSE])
          /\ consecSameRole' = (consecSameRole \/ HistoryHasConsecSameRole(h1))
    /\ UNCHANGED <<swiftRound, isRunning, toolTaskRound, toolIsTerminal, toRust, lastSentValid, rejectedToolRes>>

-----------------------------------------------------------------------------
Next ==
    \/ SwiftAsk
    \/ SwiftCancel
    \/ SwiftRecvEvent
    \/ SwiftSendToolResults
    \/ SwiftAcceptTerminal
    \/ RustHandleRequest
    \/ \E r \in 1..MaxRound : RustAbortLands(r)
    \/ \E r \in 1..MaxRound : RustRoundResends(r)
    \/ \E r \in 1..MaxRound : RustRoundDone(r)
    \/ \E r \in 1..MaxRound, t \in BOOLEAN : RustRoundToolCalls(r, t)
    \/ \E r \in 1..MaxRound, tr \in BOOLEAN : RustRoundError(r, tr)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety Invariants *)

(* INV 1: tool results always answer the pending call, so the helper never rejects any *)
NoRejectedToolResults == ~rejectedToolRes

(* INV 2 (main.rs:190,200,357): No consecutive User/User or Asst/Asst messages *)
NoConsecutiveSameRole == ~consecSameRole

(* INV 3 (AIRun.swift:236, main.rs:227,371): When conversation settles idle,
   history must NEVER end with a dangling unanswered AsstTool call *)
NoDanglingToolCallAtIdle ==
    (~isRunning /\ toolTaskRound = 0 /\ activeRounds = {} /\ Len(toRust) = 0 /\ Len(toSwift) = 0)
        => HistoryTailKind(history) /= "AsstTool"

(* INV 4 (main.rs:360-390): At most one streaming run_round active per conversation *)
SingleActiveRustRound == Cardinality(activeRounds) <= 1

(* INV 5: a running round is the tracked one, so cancel can always stop it *)
RunningRoundIsCancellable == activeRounds \subseteq {trackedRound}

(* INV 6: what is sent, the first time or again, is a history providers accept, and never a
   request of a round that was cancelled or replaced *)
SentRequestsAreValid == lastSentValid

=============================================================================
