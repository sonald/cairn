--------------------------- MODULE LSPSessionClient ---------------------------
(*
 * Formal TLA+ model of Cairn's LSPLanguageSession:
 *   Sources/CodeInsightExact/LSPLanguageSession.swift
 *
 * Models the session's three-lock protocol (`operationLock -> condition -> stateLock`):
 * `switchSnapshot`, `close`, `cancel`, `request`, and `restartAfterCrash`.
 * LSPPipe.tla models the pipes between one LSPClient and its server.
 *
 * Toggle the three Fix* constants in the .cfg file:
 *   - All FALSE : the implementation before the fixes
 *   - All TRUE  : the current implementation
 *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    FixSwitchRecheckClosed,     \* Recheck state != closed under operationLock in switchSnapshot
    FixPreserveCancelFlag,      \* Do not clobber session.cancelled=TRUE in request()
    FixPublishClientAfterInit   \* Initialize newClient before exposing it to switchSnapshot

VARIABLES
    \* --- LSPLanguageSession State ---
    opLock,             \* "none" | "req" | "switch" | "restart"
    sessState,          \* "ready" | "preparing" | "unavailable" | "closed"
    cancelled,          \* BOOLEAN: LSPLanguageSession.cancelled
    switching,          \* BOOLEAN: LSPLanguageSession.switching
    switchGen,          \* 0..2
    clientID,           \* 1..2 (active LSPClient instance)
    clientAlive,        \* [1..2 -> BOOLEAN]
    clientInited,       \* [1..2 -> BOOLEAN]
    didRestart,         \* BOOLEAN

    \* --- In-flight Operations ---
    reqPC,              \* "idle" | "waitOpLock" | "inOpLock" | "sent" | "aborted"
    reqGen,             \* 0..2
    reqSentAfterCancel, \* BOOLEAN: violation witness for request() erasing a cancel

    switchPC,           \* "idle" | "waitOpLock" | "prepareFiles" | "done"
    switchMutatedClosed,\* BOOLEAN: violation witness for prepareFiles() on a closed session
    switchUsedUninited, \* BOOLEAN: violation witness for cancelling/using initializing client

    restartPC,          \* "idle" | "spawning" | "initializing" | "done"
    restartCancelledBySwitch, \* BOOLEAN: switchSnapshot killed restartAfterCrash's initialize()

    closedAt            \* BOOLEAN: close() has been invoked and completed

vars == <<
    opLock, sessState, cancelled, switching, switchGen, clientID, clientAlive, clientInited, didRestart,
    reqPC, reqGen, reqSentAfterCancel,
    switchPC, switchMutatedClosed, switchUsedUninited,
    restartPC, restartCancelledBySwitch,
    closedAt
>>

-----------------------------------------------------------------------------
Init ==
    /\ opLock = "none"
    /\ sessState = "ready"
    /\ cancelled = FALSE
    /\ switching = FALSE
    /\ switchGen = 0
    /\ clientID = 1
    /\ clientAlive = [i \in {1, 2} |-> (i = 1)]
    /\ clientInited = [i \in {1, 2} |-> (i = 1)]
    /\ didRestart = FALSE
    /\ reqPC = "idle"
    /\ reqGen = 0
    /\ reqSentAfterCancel = FALSE
    /\ switchPC = "idle"
    /\ switchMutatedClosed = FALSE
    /\ switchUsedUninited = FALSE
    /\ restartPC = "idle"
    /\ restartCancelledBySwitch = FALSE
    /\ closedAt = FALSE

-----------------------------------------------------------------------------
(* session.cancel() *)
SessionCancel ==
    /\ ~closedAt
    /\ ~cancelled
    /\ cancelled' = TRUE
    /\ UNCHANGED <<
        opLock, sessState, switching, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

(* session.close(): takes stateLock ONLY (not operationLock!),
   sets state = .closed, cancelled = true, closes current client. *)
SessionClose ==
    /\ ~closedAt
    /\ sessState' = "closed"
    /\ cancelled' = TRUE
    /\ clientAlive' = [clientAlive EXCEPT ![clientID] = FALSE]
    /\ closedAt' = TRUE
    /\ UNCHANGED <<
        opLock, switching, switchGen, clientID, clientInited, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch
       >>

(* request() Phase 0: currentView() reads snapshot & switchGeneration *)
RequestBegin ==
    /\ reqPC = "idle"
    /\ ~switching
    /\ sessState \in {"ready", "preparing"}
    /\ reqPC' = "waitOpLock"
    /\ reqGen' = switchGen
    /\ UNCHANGED <<
        opLock, sessState, cancelled, switching, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

(* request() Phase 1: acquires operationLock.
   Before FixPreserveCancelFlag it set `cancelled = false` BEFORE checking for
   a cancel! So a session.cancel() called while waiting for operationLock was
   silently wiped out. *)
RequestAcquireOpLock ==
    /\ reqPC = "waitOpLock"
    /\ opLock = "none"
    /\ IF FixPreserveCancelFlag
       THEN IF cancelled \/ sessState = "closed" \/ reqGen /= switchGen
            THEN /\ reqPC' = "aborted"
                 /\ opLock' = "none"
                 /\ UNCHANGED <<cancelled, reqSentAfterCancel>>
            ELSE /\ reqPC' = "inOpLock"
                 /\ opLock' = "req"
                 /\ UNCHANGED <<cancelled, reqSentAfterCancel>>
       ELSE \* Before the fix: overwrites cancelled = FALSE before the check
            /\ cancelled' = FALSE
            /\ IF cancelled /\ sessState /= "closed" /\ reqGen = switchGen
               THEN /\ reqSentAfterCancel' = TRUE
                    /\ reqPC' = "sent"
                    /\ opLock' = "none"
               ELSE IF sessState = "closed" \/ reqGen /= switchGen
                    THEN /\ reqPC' = "aborted"
                         /\ opLock' = "none"
                         /\ UNCHANGED reqSentAfterCancel
                    ELSE /\ reqPC' = "sent"
                         /\ opLock' = "none"
                         /\ UNCHANGED reqSentAfterCancel
    /\ UNCHANGED <<
            sessState, switching, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqGen,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

RequestSend ==
    /\ reqPC = "inOpLock"
    /\ opLock = "req"
    /\ opLock' = "none"
    /\ reqPC' = "sent"
    /\ UNCHANGED <<
            sessState, cancelled, switching, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

(* switchSnapshot() Step 1: takes stateLock, checks ready/preparing, sets
   switching = TRUE, bumps switchGen, releases stateLock, cancels inFlight *)
SwitchBegin ==
    /\ switchPC = "idle"
    /\ ~switching
    /\ switchGen < 2
    /\ sessState \in {"ready", "preparing"}
    /\ (~FixPublishClientAfterInit \/ clientInited[clientID])
    /\ switching' = TRUE
    /\ switchGen' = switchGen + 1
    /\ sessState' = "preparing"
    /\ cancelled' = FALSE
    /\ switchPC' = "waitOpLock"
    /\ IF ~clientInited[clientID]
       THEN \* Ambushed restartAfterCrash while newClient.initialize() is still running!
            /\ switchUsedUninited' = TRUE
            /\ restartCancelledBySwitch' = TRUE
       ELSE UNCHANGED <<switchUsedUninited, restartCancelledBySwitch>>
    /\ UNCHANGED <<
        opLock, clientID, clientAlive, clientInited, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchMutatedClosed,
        restartPC, closedAt
       >>

(* switchSnapshot() Step 2: acquires operationLock and runs prepareFiles().
   Before FixSwitchRecheckClosed it never re-checked `state != .closed` under
   operationLock! If close() ran while it waited, prepareFiles() mutated disk on a
   closed session. *)
SwitchRunPrepareFiles ==
    /\ switchPC = "waitOpLock"
    /\ opLock = "none"
    /\ IF FixSwitchRecheckClosed /\ sessState = "closed"
       THEN /\ switching' = FALSE
            /\ switchPC' = "done"
            /\ UNCHANGED <<opLock, switchMutatedClosed, sessState>>
       ELSE /\ opLock' = "switch"
            /\ switchPC' = "prepareFiles"
            /\ IF sessState = "closed"
               THEN switchMutatedClosed' = TRUE
               ELSE UNCHANGED switchMutatedClosed
            /\ UNCHANGED <<switching, sessState>>
    /\ UNCHANGED <<
            cancelled, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

SwitchFinish ==
    /\ switchPC = "prepareFiles"
    /\ opLock = "switch"
    /\ opLock' = "none"
    /\ switching' = FALSE
    /\ sessState' = IF sessState = "preparing" THEN "ready" ELSE sessState
    /\ switchPC' = "done"
    /\ UNCHANGED <<
            cancelled, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

(* restartAfterCrash() (runs under operationLock).
   Step 1: marks didRestart = TRUE, state = .preparing, closes old client, spawns client 2. *)
RestartBegin ==
    /\ restartPC = "idle"
    /\ opLock = "none"
    /\ ~didRestart
    /\ sessState \in {"ready", "preparing", "unavailable"}
    /\ opLock' = "restart"
    /\ didRestart' = TRUE
    /\ sessState' = "preparing"
    /\ clientAlive' = [clientAlive EXCEPT ![1] = FALSE, ![2] = TRUE]
    /\ IF FixPublishClientAfterInit
       THEN \* Keep clientID unpublished until initialize() completes
            /\ restartPC' = "initializing"
            /\ UNCHANGED clientID
       ELSE \* Before the fix: publishes client = newClient BEFORE initialize()!
            /\ clientID' = 2
            /\ restartPC' = "initializing"
    /\ UNCHANGED <<
            cancelled, switching, switchGen, clientInited,
        reqPC, reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartCancelledBySwitch, closedAt
       >>

(* restartAfterCrash() Step 2: newClient.initialize() finishes. *)
RestartFinishInit ==
    /\ restartPC = "initializing"
    /\ opLock = "restart"
    /\ opLock' = "none"
    /\ restartPC' = "done"
    /\ IF sessState = "closed" \/ restartCancelledBySwitch
       THEN /\ clientAlive' = [clientAlive EXCEPT ![2] = FALSE]
            /\ sessState' = IF sessState = "closed" THEN "closed" ELSE "unavailable"
            /\ UNCHANGED <<clientID, clientInited>>
       ELSE /\ clientID' = 2
            /\ clientInited' = [clientInited EXCEPT ![2] = TRUE]
            /\ UNCHANGED <<clientAlive, sessState>>
    /\ UNCHANGED <<
            cancelled, switching, switchGen, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartCancelledBySwitch, closedAt
       >>

-----------------------------------------------------------------------------
Next ==
    \/ SessionCancel
    \/ SessionClose
    \/ RequestBegin
    \/ RequestAcquireOpLock
    \/ RequestSend
    \/ SwitchBegin
    \/ SwitchRunPrepareFiles
    \/ SwitchFinish
    \/ RestartBegin
    \/ RestartFinishInit

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety Invariants *)

(* switchSnapshot() must never run
   prepareFiles() / mutate disk on a closed session. *)
NoSwitchMutationOnClosed == ~switchMutatedClosed

(* A queued request must not
   silently erase session.cancel() and proceed to talk to the server. *)
NoResurrectionAfterCancel == ~reqSentAfterCancel

(* switchSnapshot() must never
   observe or cancel a replacement client before `initialize()` completes. *)
NoSwitchOnUninitializedClient == ~switchUsedUninited

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanCancelAQueuedRequest == reqPC = "waitOpLock" /\ cancelled /\ ~closedAt
CanCloseDuringSwitch == switchPC = "waitOpLock" /\ sessState = "closed"
CanSwitchDuringRestart == restartPC = "initializing" /\ switchPC = "waitOpLock"
CanUseTheSecondClient == clientID = 2 /\ reqPC = "sent"

=============================================================================
