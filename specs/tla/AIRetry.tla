------------------------------- MODULE AIRetry -------------------------------
(*
 * How the AI helper sends a round again:
 *   Helpers/cairn-ai/src/main.rs run_round, stream_round, resend_wait
 *
 * AIRunProtocol.tla has the pipes and the history; there a round goes out in one step.
 * Here that step is taken apart, with what may happen in between:
 *   - A round's task waits for its turn, checks that it is still the conversation's running
 *     round, copies the history and starts the request.
 *   - While a request is in flight the service may stream part of a reply, which the reader
 *     sees at once, and may still fail after that.
 *   - An ask, a cancel or a close (Replace, Cancel) may come at any moment. abort() stops a
 *     task only where it yields: while it waits or reads, not between the check and the start.
 *
 * Not here: which failures are worth another try and how long to wait (Rust tests). Cutting
 * down a question that was too long goes the same way as a wait of no length.
 *
 * Toggle the Fix* constants in the .cfg file; all TRUE is the current helper.
 *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxRound,           \* rounds asked for in one conversation (e.g. 3)
    MaxResends,         \* RESEND_WAITS has this many
    FixShown,           \* a round that has shown something is not sent again
    FixStartUnderLock,  \* the check and the start of the request share one hold of the lock
    FixBudget           \* a round is sent again at most MaxResends times

Rounds == 1..MaxRound

VARIABLES
    asked,          \* 0..MaxRound: rounds started so far
    tracked,        \* 0..MaxRound: Conversation.round, the one that may run (0 = none)
    aborted,        \* SUBSET Rounds: abort() was called on the task
    phase,          \* what each round's task is doing
    shown,          \* the attempt in flight has streamed something to the reader
    resends,        \* times each round was sent again
    staleStart,     \* witness: a request started for a round that was replaced or cancelled
    shownTwice      \* witness: a round was sent again after the reader saw part of its reply

vars == <<asked, tracked, aborted, phase, shown, resends, staleStart, shownTwice>>

Init ==
    /\ asked = 0
    /\ tracked = 0
    /\ aborted = {}
    /\ phase = [r \in Rounds |-> "none"]
    /\ shown = [r \in Rounds |-> FALSE]
    /\ resends = [r \in Rounds |-> 0]
    /\ staleStart = FALSE
    /\ shownTwice = FALSE

(* handle() takes the lock: a new round replaces the running one *)
Replace ==
    /\ asked < MaxRound
    /\ asked' = asked + 1
    /\ tracked' = asked + 1
    /\ aborted' = aborted \cup ({tracked} \ {0})
    /\ phase' = [phase EXCEPT ![asked + 1] = "ready"]
    /\ UNCHANGED <<shown, resends, staleStart, shownTwice>>

Cancel ==
    /\ tracked /= 0
    /\ tracked' = 0
    /\ aborted' = aborted \cup {tracked}
    /\ UNCHANGED <<asked, phase, shown, resends, staleStart, shownTwice>>

(* The task is dropped at a yield. "checked" is not one. *)
AbortLands(r) ==
    /\ r \in aborted
    /\ phase[r] \in {"ready", "inflight", "waiting"}
    /\ phase' = [phase EXCEPT ![r] = "ended"]
    /\ UNCHANGED <<asked, tracked, aborted, shown, resends, staleStart, shownTwice>>

Start(r) ==
    /\ staleStart' = (staleStart \/ tracked /= r)
    /\ shown' = [shown EXCEPT ![r] = FALSE]

(* stream_round takes the lock *)
Check(r) ==
    /\ phase[r] = "ready"
    /\ IF tracked /= r
       THEN /\ phase' = [phase EXCEPT ![r] = "ended"]
            /\ UNCHANGED <<shown, staleStart>>
       ELSE IF FixStartUnderLock
       THEN /\ phase' = [phase EXCEPT ![r] = "inflight"]
            /\ Start(r)
       ELSE /\ phase' = [phase EXCEPT ![r] = "checked"]
            /\ UNCHANGED <<shown, staleStart>>
    /\ UNCHANGED <<asked, tracked, aborted, resends, shownTwice>>

(* Only without FixStartUnderLock: the lock is free again before the stream is first read *)
StartLater(r) ==
    /\ phase[r] = "checked"
    /\ phase' = [phase EXCEPT ![r] = "inflight"]
    /\ Start(r)
    /\ UNCHANGED <<asked, tracked, aborted, resends, shownTwice>>

Show(r) ==
    /\ phase[r] = "inflight"
    /\ ~shown[r]
    /\ shown' = [shown EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<asked, tracked, aborted, phase, resends, staleStart, shownTwice>>

(* The task ends and, if it is still the running round, gives the place back *)
End(r) ==
    /\ phase' = [phase EXCEPT ![r] = "ended"]
    /\ tracked' = IF tracked = r THEN 0 ELSE tracked
    /\ UNCHANGED <<asked, aborted, shown, resends, staleStart, shownTwice>>

(* A failure that may pass. resends stops counting past the limit, to keep the model finite. *)
Fail(r) ==
    /\ phase[r] = "inflight"
    /\ IF (FixShown => ~shown[r]) /\ (FixBudget => resends[r] < MaxResends)
       THEN /\ phase' = [phase EXCEPT ![r] = "waiting"]
            /\ resends' = [resends EXCEPT ![r] = IF @ > MaxResends THEN @ ELSE @ + 1]
            /\ shownTwice' = (shownTwice \/ shown[r])
            /\ UNCHANGED <<asked, tracked, aborted, shown, staleStart>>
       ELSE End(r)

Succeed(r) == phase[r] = "inflight" /\ End(r)

WaitOver(r) ==
    /\ phase[r] = "waiting"
    /\ phase' = [phase EXCEPT ![r] = "ready"]
    /\ UNCHANGED <<asked, tracked, aborted, shown, resends, staleStart, shownTwice>>

Next ==
    \/ Replace
    \/ Cancel
    \/ \E r \in Rounds :
        AbortLands(r) \/ Check(r) \/ StartLater(r) \/ Show(r) \/ Fail(r) \/ Succeed(r) \/ WaitOver(r)

(* The scheduler runs a ready task, a wait ends and a request is answered at some point. How it is
   answered is open: a service may fail every time. *)
Fairness ==
    \A r \in Rounds :
        WF_vars(Check(r)) /\ WF_vars(StartLater(r)) /\ WF_vars(WaitOver(r)) /\ WF_vars(Fail(r) \/ Succeed(r))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* INV 1: once an ask, a cancel or a close is handled, the old round sends nothing more *)
NoStaleStart == ~staleStart

(* INV 2: the reader never sees a round's reply begin twice *)
NothingShownTwice == ~shownTwice

(* INV 3 *)
ResendsAreBounded == \A r \in Rounds : resends[r] <= MaxResends

(* INV 4: a round that waits or reads and was not stopped is the tracked one, so cancel reaches it *)
LiveRoundIsCancellable ==
    \A r \in Rounds : phase[r] \in {"ready", "inflight", "waiting"} /\ r \notin aborted => tracked = r

(* A service that is down for good does not keep the question running *)
EveryRoundEnds == \A r \in Rounds : phase[r] = "ready" ~> phase[r] = "ended"

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanStopAWaitingRound == \E r \in Rounds : phase[r] = "waiting" /\ r \in aborted
CanUseUpResends == \E r \in Rounds : resends[r] = MaxResends /\ phase[r] = "ended"
CanFailAfterShowing == \E r \in Rounds : shown[r] /\ phase[r] = "ended" /\ r \notin aborted

=============================================================================
