------------------------------- MODULE AIRetry -------------------------------
(*
 * How the AI helper sends a round again:
 *   Helpers/cairn-ai/src/main.rs handle, run_round, stream_round
 *
 * AIRunProtocol.tla has the pipes and the history; there a round goes out in one step.
 * Here that step is taken apart, with what may happen in between:
 *   - A round's task waits for the lock, checks that it is still the conversation's running
 *     round, copies the history and starts the request.
 *   - While a request is in flight the service may stream part of a reply, which the reader
 *     sees at once, and may still fail after that.
 *   - A failure that may pass is worth a wait and another try, twice at most, if the question
 *     asked for it. A question that was too long is cut down and sent again, once.
 *   - An ask, a cancel or a close may come at any moment. abort() stops a task only where it
 *     yields: while it waits or reads, not between two such places.
 *
 * Not here: which failures are worth another try and how long to wait (Rust tests).
 *
 * Each Fix* constant is a protection in the code. All are TRUE in AIRetry_Fixed.cfg, which is the
 * code as it is; without any one of them a property below breaks.
 * AIRetryTrace.tla checks recorded runs of the real code against this module.
 *)
EXTENDS Naturals

CONSTANTS
    MaxRound,           \* Rounds in one conversation
    MaxResends,         \* RESEND_WAITS has this many
    FixShown,           \* A round that has shown something is not sent again
    FixStartUnderLock,  \* The check and the start of the request share one hold of the lock
    FixBudget,          \* A round is sent again after a wait at most MaxResends times
    FixTrimOnce,        \* A question is cut down once
    FixOwned            \* A task that ends leaves the conversation alone if it is not its running round

Rounds == 1..MaxRound

VARIABLES
    asked,      \* The rounds so far
    tracked,    \* Conversation.round, the one that may run; 0 for none
    lookups,    \* BOOLEAN: the last round asked for tool calls, whose results may come
    aborted,    \* SUBSET Rounds: abort() was called on the task
    task        \* [Rounds -> the round's task, see NoTask]

vars == <<asked, tracked, lookups, aborted, task>>

(* pc  "none"
       "ready"      wants the lock, to start its request
       "checked"    only without FixStartUnderLock: has looked, and gave the lock back
       "inflight", "waiting"
       "trimming"   wants the lock, to cut down the question
       "told"       has ended, and said how
       "gone"       has ended and said nothing
   left is how often it may still wait, sent how often its request was started. *)
NoTask == [pc |-> "none", question |-> FALSE, left |-> 0, trimmed |-> FALSE, shown |-> FALSE, sent |-> 0]

(* The first time, after each wait, and cut down *)
MostSent == 1 + MaxResends + 1

Init ==
    /\ asked = 0
    /\ tracked = 0
    /\ lookups = FALSE
    /\ aborted = {}
    /\ task = [r \in Rounds |-> NoTask]

Goes(r, pc) == task' = [task EXCEPT ![r].pc = pc]
Finishes(r, pc) == task' = [task EXCEPT ![r] = [NoTask EXCEPT !.pc = pc]]

-----------------------------------------------------------------------------
(* handle(), with the lock *)

Begins(question, resends) ==
    /\ asked < MaxRound
    /\ asked' = asked + 1
    /\ tracked' = asked + 1
    /\ lookups' = FALSE
    /\ task' = [task EXCEPT ![asked + 1] =
                    [NoTask EXCEPT !.pc = "ready", !.question = question, !.left = resends]]

(* A question replaces the running round. *)
Asks(resends) ==
    /\ Begins(TRUE, resends)
    /\ aborted' = aborted \cup ({tracked} \ {0})

(* The conversation keeps what its question said about sending again. *)
Results ==
    /\ tracked = 0 /\ lookups
    /\ \E resends \in {0, MaxResends} : Begins(FALSE, resends)
    /\ UNCHANGED aborted

(* A cancel or a close *)
Stops ==
    /\ tracked /= 0 \/ lookups
    /\ tracked' = 0
    /\ lookups' = FALSE
    /\ aborted' = aborted \cup ({tracked} \ {0})
    /\ UNCHANGED <<asked, task>>

-----------------------------------------------------------------------------
(* run_round() *)

AbortLands(r) ==
    /\ r \in aborted
    /\ task[r].pc \in {"ready", "inflight", "waiting", "trimming"}
    /\ Finishes(r, "gone")
    /\ UNCHANGED <<asked, tracked, lookups, aborted>>

Sends(r) ==
    [task EXCEPT ![r].pc = "inflight", ![r].sent = IF @ > MostSent THEN @ ELSE @ + 1]

Starts(r) ==
    /\ task[r].pc = "ready"
    /\ IF tracked /= r THEN Finishes(r, "gone")
       ELSE IF FixStartUnderLock THEN task' = Sends(r)
       ELSE Goes(r, "checked")
    /\ UNCHANGED <<asked, tracked, lookups, aborted>>

StartsLater(r) ==
    /\ task[r].pc = "checked"
    /\ task' = Sends(r)
    /\ UNCHANGED <<asked, tracked, lookups, aborted>>

Shows(r) ==
    /\ task[r].pc = "inflight" /\ ~task[r].shown
    /\ task' = [task EXCEPT ![r].shown = TRUE]
    /\ UNCHANGED <<asked, tracked, lookups, aborted>>

(* It gives its place back and says how it ended, with calls or not. *)
Ends(r, calls) ==
    /\ IF tracked = r \/ ~FixOwned
       THEN tracked' = 0 /\ lookups' = calls /\ Finishes(r, "told")
       ELSE UNCHANGED <<tracked, lookups>> /\ Finishes(r, "gone")
    /\ UNCHANGED <<asked, aborted>>

Answered(r, calls) == task[r].pc = "inflight" /\ Ends(r, calls)

(* how: "passing", "long" or "other" *)
Fails(r, how) ==
    /\ task[r].pc = "inflight"
    /\ IF task[r].shown /\ FixShown THEN Ends(r, FALSE)
       ELSE IF how = "long" /\ task[r].question /\ (~task[r].trimmed \/ ~FixTrimOnce)
       THEN Goes(r, "trimming") /\ UNCHANGED <<asked, tracked, lookups, aborted>>
       ELSE IF how = "passing" /\ (task[r].left > 0 \/ ~FixBudget)
       THEN /\ task' = [task EXCEPT ![r].pc = "waiting", ![r].left = IF @ = 0 THEN 0 ELSE @ - 1]
            /\ UNCHANGED <<asked, tracked, lookups, aborted>>
       ELSE Ends(r, FALSE)

WaitOver(r) ==
    /\ task[r].pc = "waiting"
    /\ Goes(r, "ready")
    /\ UNCHANGED <<asked, tracked, lookups, aborted>>

Trims(r) ==
    /\ task[r].pc = "trimming"
    /\ IF tracked = r \/ ~FixOwned THEN task' = [task EXCEPT ![r].pc = "ready", ![r].trimmed = TRUE]
       ELSE Finishes(r, "gone")
    /\ UNCHANGED <<asked, tracked, lookups, aborted>>

Replies(r) ==
    \/ \E calls \in BOOLEAN : Answered(r, calls)
    \/ \E how \in {"passing", "long", "other"} : Fails(r, how)

Next ==
    \/ \E resends \in {0, MaxResends} : Asks(resends)
    \/ Results \/ Stops
    \/ \E r \in Rounds :
        \/ AbortLands(r) \/ Starts(r) \/ StartsLater(r) \/ Shows(r) \/ Replies(r) \/ WaitOver(r) \/ Trims(r)

(* The scheduler runs a ready task, a wait ends and a request is answered at some point. How it is
   answered is open: a service may fail every time. *)
Fairness ==
    \A r \in Rounds : WF_vars(Starts(r) \/ StartsLater(r) \/ WaitOver(r) \/ Trims(r) \/ Replies(r))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
IsSent(r) == task'[r].sent > task[r].sent
Live(r) == task[r].pc \in {"ready", "checked", "inflight", "waiting", "trimming"}

(* PROP 1: once an ask, a cancel or a close is handled, the old round sends nothing more *)
NoStaleStart == [][\A r \in Rounds : IsSent(r) => tracked = r]_vars

(* PROP 2: the reader never sees a round's reply begin twice *)
NothingShownTwice == [][\A r \in Rounds : IsSent(r) => ~task[r].shown]_vars

(* PROP 3: only the running round says how it ended *)
OnlyTheRunningRoundTells ==
    [][\A r \in Rounds : task[r].pc /= "told" /\ task'[r].pc = "told" => tracked = r]_vars

(* INV 1 *)
SentIsBounded == \A r \in Rounds : task[r].sent <= MostSent

(* INV 2: a round that was not stopped is the tracked one, so a cancel reaches it *)
LiveRoundIsCancellable == \A r \in Rounds : Live(r) /\ r \notin aborted => tracked = r

(* INV 3: a round ends without a word only if it was stopped *)
SilentOnlyIfStopped == \A r \in Rounds : task[r].pc = "gone" => r \in aborted

(* LIVE: a service that is down for good does not keep the question running *)
EveryRoundEnds == \A r \in Rounds : task[r].pc = "ready" ~> ~Live(r)

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanStopAWaitingRound == \E r \in Rounds : task[r].pc = "waiting" /\ r \in aborted
CanReplaceARoundBeforeItStarts == \E r \in Rounds : task[r].pc = "ready" /\ tracked > r
CanUseUpEveryTry == \E r \in Rounds : task[r].sent = MostSent
CanStopAfterShowing == \E r \in Rounds : task[r].shown /\ r \in aborted
CanWaitAfterTrimming == \E r \in Rounds : task[r].trimmed /\ task[r].pc = "waiting"
CanSendResultsAgain == \E r \in Rounds : ~task[r].question /\ task[r].sent = 2

=============================================================================
