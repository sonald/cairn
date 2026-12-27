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
 *   - `ask()` takes its round at once and sends the line later, once the provider settings are
 *     read (a ChatGPT token may need a refresh). A cancel in between sends "cancel" alone.
 *
 *   - One conversation at a time: "close" forgets it, and the next ask starts another one under
 *     a new ID. Round numbers go on, so what is left of the old one is stale by its number too.
 *
 *   - The helper checks that tool results answer the pending call and rejects them
 *     otherwise. FixRoundOwnership already keeps that from happening, so the check is a
 *     backup: the model always has it, and NoRejectedToolResults says it is never needed.
 *
 * Not here: the helper process exiting, and a helper that cannot be started.
 *
 * AIRunTrace.tla checks recorded runs of the real Swift and Rust code against this model, so a
 * step the code can take has to be a step here, with the round numbers the code uses.
 *
 * Toggle the four Fix* constants in the .cfg file:
 *   - All FALSE : the implementation before the fixes
 *   - All TRUE  : the current Swift + Rust implementation
 *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxRound,                   \* Small bound on round counter; an ask over a running one takes 2
    MaxQueue,                   \* Messages in flight per pipe
    FixTerminalSendResult,      \* AIRun.runTools closes the conversation once the draft is accepted
    FixRollbackFailedUserTurn,  \* drop_unanswered_tail drops an unanswered User turn on cancel/error
    FixDropDanglingOnCancel,    \* ... and an unanswered AsstTool on cancel/truncation
    FixRoundOwnership           \* main.rs owned_by_this_round: only the tracked round may commit or roll back

ASSUME MaxRound \in Nat /\ MaxRound >= 2

(* History entry types *)
\* Each element is a record: [kind \in {"User", "AsstText", "AsstTool", "ToolRes"}, r \in 1..MaxRound]

VARIABLES
    \* --- Cairn (@MainActor AIRun) state ---
    swiftRound,         \* 0..MaxRound
    isRunning,          \* BOOLEAN
    pendingAsk,         \* 0..MaxRound: an ask whose line is not sent yet (0 = none)
    hasConversation,    \* BOOLEAN: conversationID /= nil
    toolTaskRound,      \* 0..MaxRound (0 = no toolTask running)
    toolIsTerminal,     \* BOOLEAN: pending tool call is the terminal tool

    \* --- Pipes (FIFO queues) ---
    toRust,             \* Seq of [type \in {"ask", "tool_results", "cancel", "close"}, r \in 0..MaxRound]
    toSwift,            \* Seq of [type \in {"done", "tool_calls", "error"}, r \in 1..MaxRound, term \in BOOLEAN]

    \* --- cairn-ai (Rust helper) state ---
    history,            \* Seq of [kind, r]
    activeRounds,       \* SUBSET (1..MaxRound): spawned run_round tasks not yet aborted (should be <= 1!)
    abortedRounds,      \* SUBSET (1..MaxRound): aborted tasks that have not yielded yet
    trackedRound,       \* 0..MaxRound: Conversation.round, the handle cancel can abort (0 = None)
    lastSentValid,      \* BOOLEAN: witness that every request sent to LLM had valid history and was the tracked round's
    rejectedToolRes,    \* BOOLEAN: witness that the helper rejected tool_results Cairn sent
    consecSameRole      \* BOOLEAN: witness that two User or two Asst messages appeared consecutively

swift == <<swiftRound, isRunning, pendingAsk, hasConversation, toolTaskRound, toolIsTerminal>>
rust == <<history, activeRounds, abortedRounds, trackedRound,
          lastSentValid, rejectedToolRes, consecSameRole>>
vars == <<swift, toRust, toSwift, rust>>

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
InitButRound ==
    /\ isRunning = FALSE
    /\ pendingAsk = 0
    /\ hasConversation = FALSE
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

Init == swiftRound = 0 /\ InitButRound

-----------------------------------------------------------------------------
(* --- Cairn (Swift @MainActor) Actions --- *)

Send(message) == Len(toRust) < MaxQueue /\ toRust' = Append(toRust, message)

NoToolTask == toolTaskRound' = 0 /\ toolIsTerminal' = FALSE

(* AIRun.ask(): cancels the running request, which takes a round of its own, and takes the next
   round. *)
SwiftAsk ==
    /\ LET r == swiftRound + (IF isRunning THEN 2 ELSE 1)
       IN /\ r <= MaxRound
          /\ swiftRound' = r
          /\ pendingAsk' = r
    /\ IF isRunning THEN Send([type |-> "cancel", r |-> 0]) ELSE UNCHANGED toRust
    /\ isRunning' = TRUE
    /\ hasConversation' = TRUE
    /\ NoToolTask
    /\ UNCHANGED <<toSwift, rust>>

(* The task in ask() has the settings and the round is still the current one *)
SwiftSendAsk ==
    /\ pendingAsk /= 0
    /\ Send([type |-> "ask", r |-> pendingAsk])
    /\ pendingAsk' = 0
    /\ UNCHANGED <<swiftRound, isRunning, hasConversation, toolTaskRound, toolIsTerminal, toSwift, rust>>

(* ... or it could not get them *)
SwiftAskFails ==
    /\ pendingAsk /= 0
    /\ pendingAsk' = 0
    /\ isRunning' = FALSE
    /\ UNCHANGED <<swiftRound, hasConversation, toolTaskRound, toolIsTerminal, toRust, toSwift, rust>>

(* AIRun.cancel(), also by runTools() after the last closing round *)
SwiftCancel ==
    /\ isRunning
    /\ swiftRound < MaxRound
    /\ Send([type |-> "cancel", r |-> 0])
    /\ isRunning' = FALSE
    /\ swiftRound' = swiftRound + 1
    /\ pendingAsk' = 0
    /\ NoToolTask
    /\ UNCHANGED <<hasConversation, toSwift, rust>>

(* AIRun.reset(), which cancels first, and deinit, which does not: nothing of the run is
   left then, which a round of its own stands for. *)
SwiftClose ==
    /\ hasConversation
    /\ isRunning => swiftRound < MaxRound
    /\ Send([type |-> "close", r |-> 0])
    /\ swiftRound' = IF isRunning THEN swiftRound + 1 ELSE swiftRound
    /\ isRunning' = FALSE
    /\ pendingAsk' = 0
    /\ hasConversation' = FALSE
    /\ NoToolTask
    /\ UNCHANGED <<toSwift, rust>>

(* AIRun.handle(event, round) *)
SwiftRecvEvent ==
    /\ Len(toSwift) > 0
    /\ LET ev == Head(toSwift)
       IN /\ toSwift' = Tail(toSwift)
          /\ IF ev.r /= swiftRound \/ ~isRunning
             THEN UNCHANGED <<isRunning, toolTaskRound, toolIsTerminal>>
             ELSE IF ev.type = "done" \/ ev.type = "error"
                  THEN /\ isRunning' = FALSE
                       /\ NoToolTask
                  ELSE \* ev.type = "tool_calls" -> spawns toolTask
                       /\ toolTaskRound' = ev.r
                       /\ toolIsTerminal' = ev.term
                       /\ UNCHANGED isRunning
    /\ UNCHANGED <<swiftRound, pendingAsk, hasConversation, toRust, rust>>

(* AIRun.runTools() finishes normal tool calls and sends their results as the next round *)
SwiftSendToolResults ==
    /\ toolTaskRound /= 0
    /\ ~toolIsTerminal
    /\ swiftRound < MaxRound
    /\ toolTaskRound = swiftRound
    /\ isRunning
    /\ swiftRound' = swiftRound + 1
    /\ toolTaskRound' = 0
    /\ Send([type |-> "tool_results", r |-> toolTaskRound, nextR |-> swiftRound + 1])
    /\ UNCHANGED <<isRunning, pendingAsk, hasConversation, toolIsTerminal, toSwift, rust>>

(* AIRun.runTools() accepts the terminal tool call. Before the fix it stopped without telling the
   helper, which left the call unanswered in the history. *)
SwiftAcceptTerminal ==
    /\ toolTaskRound /= 0
    /\ toolIsTerminal
    /\ toolTaskRound = swiftRound
    /\ isRunning
    /\ swiftRound < MaxRound
    /\ isRunning' = FALSE
    /\ swiftRound' = swiftRound + 1
    /\ NoToolTask
    /\ IF FixTerminalSendResult
       THEN Send([type |-> "close", r |-> 0]) /\ hasConversation' = FALSE
       ELSE UNCHANGED <<toRust, hasConversation>>
    /\ UNCHANGED <<pendingAsk, toSwift, rust>>

-----------------------------------------------------------------------------
(* --- cairn-ai (Rust Helper) Actions --- *)

(* round.abort() on Conversation.round, then `next` becomes the tracked round (0 = none).
   Only the tracked round can be aborted; the task itself stops later (RustAbortLands). *)
AbortTracked(next) ==
    /\ activeRounds' = (activeRounds \ {trackedRound}) \cup (IF next = 0 THEN {} ELSE {next})
    /\ abortedRounds' = abortedRounds \cup (activeRounds \cap {trackedRound})
    /\ trackedRound' = next

(* main.rs handle(line) *)
RustHandleRequest ==
    /\ Len(toRust) > 0
    /\ LET req == Head(toRust)
       IN /\ toRust' = Tail(toRust)
          /\ IF req.type = "ask"
             THEN \* aborts previous round, drops unanswered AsstTool, pushes User, spawns run_round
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
             ELSE IF req.type = "close"
             THEN \* The conversation leaves the map, so its rounds find nothing to commit to
                  /\ history' = <<>>
                  /\ activeRounds' = {}
                  /\ abortedRounds' = {}
                  /\ trackedRound' = 0
                  /\ UNCHANGED <<rejectedToolRes, consecSameRole, lastSentValid, toSwift>>
             ELSE \* req.type = "cancel"
                  LET h1 == IF FixDropDanglingOnCancel THEN DropTrailingAsstTool(history) ELSE history
                      h2 == IF FixRollbackFailedUserTurn THEN DropTrailingUser(h1) ELSE h1
                  IN /\ AbortTracked(0)
                     /\ history' = h2
                     /\ UNCHANGED <<rejectedToolRes, consecSameRole, lastSentValid, toSwift>>
    /\ UNCHANGED swift

(* An aborted task stops, at a yield or because it finds it is no longer tracked *)
RustAbortLands(r) ==
    /\ r \in abortedRounds
    /\ abortedRounds' = abortedRounds \ {r}
    /\ UNCHANGED <<swift, toRust, toSwift,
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
    /\ UNCHANGED <<swift, toRust, toSwift,
                   history, activeRounds, abortedRounds, trackedRound, rejectedToolRes, consecSameRole>>

(* run_round ends with text. `recorded` is FALSE when the reply was empty: genai then has no
   message for the history. `cutOff` is a text that hit the output limit: it is kept, and Cairn
   gets an error. *)
RustRoundText(r, recorded, cutOff) ==
    /\ RoundEnds(r)
    /\ Len(toSwift) < MaxQueue
    /\ LET h1 == IF recorded THEN Append(history, [kind |-> "AsstText", r |-> r]) ELSE history
       IN /\ history' = h1
          /\ toSwift' = Append(toSwift, [type |-> IF cutOff THEN "error" ELSE "done", r |-> r, term |-> FALSE])
          /\ consecSameRole' = (consecSameRole \/ HistoryHasConsecSameRole(h1))
    /\ UNCHANGED <<swift, toRust, lastSentValid, rejectedToolRes>>

(* run_round finishes with ToolCalls (normal or terminal) *)
RustRoundToolCalls(r, isTerm) ==
    /\ RoundEnds(r)
    /\ Len(toSwift) < MaxQueue
    /\ LET h1 == Append(history, [kind |-> "AsstTool", r |-> r])
       IN /\ history' = h1
          /\ toSwift' = Append(toSwift, [type |-> "tool_calls", r |-> r, term |-> isTerm])
          /\ consecSameRole' = (consecSameRole \/ HistoryHasConsecSameRole(h1))
    /\ UNCHANGED <<swift, toRust, lastSentValid, rejectedToolRes>>

(* run_round fails, or its tool calls were cut off at the output limit. Neither is recorded, and
   an unanswered User turn goes. *)
RustRoundError(r, cutOffToolCall) ==
    /\ RoundEnds(r)
    /\ Len(toSwift) < MaxQueue
    /\ LET h1 == IF cutOffToolCall /\ ~FixDropDanglingOnCancel
                 THEN Append(history, [kind |-> "AsstTool", r |-> r])
                 ELSE IF FixRollbackFailedUserTurn THEN DropTrailingUser(history)
                 ELSE history
       IN /\ history' = h1
          /\ toSwift' = Append(toSwift, [type |-> "error", r |-> r, term |-> FALSE])
          /\ consecSameRole' = (consecSameRole \/ HistoryHasConsecSameRole(h1))
    /\ UNCHANGED <<swift, toRust, lastSentValid, rejectedToolRes>>

-----------------------------------------------------------------------------
Next ==
    \/ SwiftAsk
    \/ SwiftSendAsk
    \/ SwiftAskFails
    \/ SwiftCancel
    \/ SwiftClose
    \/ SwiftRecvEvent
    \/ SwiftSendToolResults
    \/ SwiftAcceptTerminal
    \/ RustHandleRequest
    \/ \E r \in 1..MaxRound : RustAbortLands(r)
    \/ \E r \in 1..MaxRound : RustRoundResends(r)
    \/ \E r \in 1..MaxRound, recorded, cutOff \in BOOLEAN : RustRoundText(r, recorded, cutOff)
    \/ \E r \in 1..MaxRound, t \in BOOLEAN : RustRoundToolCalls(r, t)
    \/ \E r \in 1..MaxRound, tr \in BOOLEAN : RustRoundError(r, tr)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety Invariants *)

(* INV 1: tool results always answer the pending call, so the helper never rejects any *)
NoRejectedToolResults == ~rejectedToolRes

(* INV 2: No consecutive User/User or Asst/Asst messages *)
NoConsecutiveSameRole == ~consecSameRole

(* INV 3: When conversation settles idle,
   history must NEVER end with a dangling unanswered AsstTool call *)
NoDanglingToolCallAtIdle ==
    (~isRunning /\ toolTaskRound = 0 /\ hasConversation /\ activeRounds = {} /\ Len(toRust) = 0 /\ Len(toSwift) = 0)
        => HistoryTailKind(history) /= "AsstTool"

(* INV 4: At most one streaming run_round active per conversation *)
SingleActiveRustRound == Cardinality(activeRounds) <= 1

(* INV 5: a running round is the tracked one, so cancel can always stop it *)
RunningRoundIsCancellable == activeRounds \subseteq {trackedRound}

(* INV 6: what is sent, the first time or again, is a history providers accept, and never a
   request of a round that was cancelled or replaced *)
SentRequestsAreValid == lastSentValid

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanCancelAnUnsentAsk == Len(toRust) > 0 /\ toRust[1].type = "cancel" /\ history = <<>> /\ trackedRound = 0
CanOutliveItsAbort == abortedRounds /= {} /\ activeRounds /= {}
CanCallToolsTooLate == Len(toSwift) > 0 /\ toSwift[1].type = "tool_calls" /\ toSwift[1].r /= swiftRound
CanAnswerAfterTools == Len(history) > 1 /\ HistoryTailKind(history) = "AsstText" /\ history[Len(history) - 1].kind = "ToolRes"
CanAskAgainAfterClose == hasConversation /\ \E i \in 1..Len(toRust) : toRust[i].type = "close"

=============================================================================
