--------------------------- MODULE LSPSessionClient ---------------------------
(*
 * Formal TLA+ model of Cairn's LSPLanguageSession + LSPClient concurrency:
 *   Sources/CodeInsightExact/LSPLanguageSession.swift
 *   Sources/CodeInsightExact/LSP.swift
 *
 * Models:
 *   1. LSPClient bounded stdin/stdout pipes + `writing` mutex + `receive()`
 *      calling `respondToServerRequest() -> send()` synchronously.
 *   2. LSPLanguageSession three-lock protocol (`operationLock -> condition -> stateLock`),
 *      `switchSnapshot`, `close`, `cancel`, `request`, and `restartAfterCrash`.
 *
 * Toggle the four Fix* constants in the .cfg file:
 *   - All FALSE : faithful to the current Swift implementation
 *   - All TRUE  : verifies the proposed fixes eliminate all counterexamples
 *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    PipeCap,                    \* Bounded pipe capacity (e.g. 1)
    FixAsyncServerReply,        \* Dispatch respondToServerRequest off reader thread
    FixSwitchRecheckClosed,     \* Recheck state != closed under operationLock in switchSnapshot
    FixPreserveCancelFlag,      \* Do not clobber session.cancelled=TRUE in request()
    FixPublishClientAfterInit   \* Initialize newClient before exposing it to switchSnapshot

ASSUME PipeCap \in Nat /\ PipeCap >= 1

VARIABLES
    \* --- LSPClient + Server Pipe Transport (LSP.swift:1024-1235) ---
    stdinBuf,           \* 0..PipeCap: bytes/frames queued client -> server
    stdoutBuf,          \* 0..PipeCap: bytes/frames queued server -> client
    serverWaitReply,    \* BOOLEAN: server sent workspace/configuration and awaits reply
    writerPC,           \* "idle" | "writing_partial" | "done"
    readerPC,           \* "idle" | "sending_reply" | "done"
    writingLock,        \* BOOLEAN: LSPClient.writing flag
    pipeDeadlocked,     \* BOOLEAN: writer waiting POLLOUT, reader waiting writingLock, server waiting reply

    \* --- LSPLanguageSession State (LSPLanguageSession.swift:146-171) ---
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
    reqSentAfterCancel, \* BOOLEAN: violation witness for L823

    switchPC,           \* "idle" | "waitOpLock" | "prepareFiles" | "done"
    switchMutatedClosed,\* BOOLEAN: violation witness for L603 on closed session
    switchUsedUninited, \* BOOLEAN: violation witness for cancelling/using initializing client

    restartPC,          \* "idle" | "spawning" | "initializing" | "done"
    restartCancelledBySwitch, \* BOOLEAN: switchSnapshot killed restartAfterCrash's initialize()

    closedAt            \* BOOLEAN: close() has been invoked and completed

vars == <<
    stdinBuf, stdoutBuf, serverWaitReply, writerPC, readerPC, writingLock, pipeDeadlocked,
    opLock, sessState, cancelled, switching, switchGen, clientID, clientAlive, clientInited, didRestart,
    reqPC, reqGen, reqSentAfterCancel,
    switchPC, switchMutatedClosed, switchUsedUninited,
    restartPC, restartCancelledBySwitch,
    closedAt
>>

-----------------------------------------------------------------------------
Init ==
    /\ stdinBuf = 0
    /\ stdoutBuf = 0
    /\ serverWaitReply = FALSE
    /\ writerPC = "idle"
    /\ readerPC = "idle"
    /\ writingLock = FALSE
    /\ pipeDeadlocked = FALSE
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
(* PART A: LSPClient Pipe Transport & Reverse-Request Deadlock (LSP.swift:1024-1235) *)

(* Client writer starts a large write (e.g. didOpen), acquires `writing = true`,
   writes partial prefix until stdin pipe fills (EAGAIN -> poll(POLLOUT)). *)
WriterStartPartial ==
    /\ writerPC = "idle"
    /\ ~writingLock
    /\ writingLock' = TRUE
    /\ stdinBuf' = PipeCap   \* Pipe fills mid-frame (offset > 0, EAGAIN)
    /\ writerPC' = "writing_partial"
    /\ UNCHANGED <<
        stdoutBuf, serverWaitReply, readerPC, pipeDeadlocked,
        opLock, sessState, cancelled, switching, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

(* Server sends a reverse request (e.g. workspace/configuration) on stdout and
   blocks awaiting the client's reply before reading further stdin frames. *)
ServerSendReverseRequest ==
    /\ ~serverWaitReply
    /\ stdoutBuf < PipeCap
    /\ stdoutBuf' = stdoutBuf + 1
    /\ serverWaitReply' = TRUE
    /\ UNCHANGED <<
        stdinBuf, writerPC, readerPC, writingLock, pipeDeadlocked,
        opLock, sessState, cancelled, switching, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

(* Server drains stdin ONLY if it is not blocked waiting for a reverse-request reply. *)
ServerDrainStdin ==
    /\ ~serverWaitReply
    /\ stdinBuf > 0
    /\ stdinBuf' = stdinBuf - 1
    /\ UNCHANGED <<
        stdoutBuf, serverWaitReply, writerPC, readerPC, writingLock, pipeDeadlocked,
        opLock, sessState, cancelled, switching, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

(* Writer completes once stdin has capacity. *)
WriterFinish ==
    /\ writerPC = "writing_partial"
    /\ stdinBuf < PipeCap
    /\ writingLock' = FALSE
    /\ writerPC' = "done"
    /\ UNCHANGED <<
        stdinBuf, stdoutBuf, serverWaitReply, readerPC, pipeDeadlocked,
        opLock, sessState, cancelled, switching, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

(* Client readabilityHandler receives reverse request (L1160-1166) and calls
   respondToServerRequest() -> send() (L1224).
   In CURRENT code: blocks synchronously waiting for `writing == FALSE` while
   blocking further stdout reads; if writer is waiting on POLLOUT and server
   is waiting for this reply -> full circular deadlock until 30s timeout + SIGKILL!
   With FixAsyncServerReply: reply is queued/handled without blocking stdout or
   relying on the stalled writer frame (or server drains concurrently / writer aborts cleanly). *)
ReaderHandleReverseReq ==
    /\ readerPC = "idle"
    /\ stdoutBuf > 0
    /\ serverWaitReply
    /\ IF ~FixAsyncServerReply /\ writingLock /\ stdinBuf = PipeCap
       THEN \* Circular wait: Writer -> Server(stdin) -> Reader(reply) -> Writer(writingLock)
            /\ pipeDeadlocked' = TRUE
            /\ readerPC' = "sending_reply"
            /\ UNCHANGED <<stdoutBuf, serverWaitReply>>
       ELSE IF ~writingLock
            THEN /\ stdoutBuf' = stdoutBuf - 1
                 /\ serverWaitReply' = FALSE
                 /\ readerPC' = "done"
                 /\ UNCHANGED pipeDeadlocked
            ELSE \* FixAsyncServerReply: non-blocking dispatch, reader drains stdout
                 /\ stdoutBuf' = stdoutBuf - 1
                 /\ readerPC' = "sending_reply"
                 /\ UNCHANGED <<serverWaitReply, pipeDeadlocked>>
    /\ UNCHANGED <<
        stdinBuf, writerPC, writingLock,
        opLock, sessState, cancelled, switching, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

-----------------------------------------------------------------------------
(* PART B: LSPLanguageSession Lifecycle & Lock Races (LSPLanguageSession.swift) *)

(* session.cancel() — L529-535 *)
SessionCancel ==
    /\ ~closedAt
    /\ ~cancelled
    /\ cancelled' = TRUE
    /\ UNCHANGED <<
        stdinBuf, stdoutBuf, serverWaitReply, writerPC, readerPC, writingLock, pipeDeadlocked,
        opLock, sessState, switching, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

(* session.close() — L537-549: takes stateLock ONLY (not operationLock!),
   sets state = .closed, cancelled = true, closes current client. *)
SessionClose ==
    /\ ~closedAt
    /\ sessState' = "closed"
    /\ cancelled' = TRUE
    /\ clientAlive' = [clientAlive EXCEPT ![clientID] = FALSE]
    /\ closedAt' = TRUE
    /\ UNCHANGED <<
        stdinBuf, stdoutBuf, serverWaitReply, writerPC, readerPC, writingLock, pipeDeadlocked,
        opLock, switching, switchGen, clientID, clientInited, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch
       >>

(* request() Phase 0: currentView() reads snapshot & switchGeneration — L761 *)
RequestBegin ==
    /\ reqPC = "idle"
    /\ ~switching
    /\ sessState \in {"ready", "preparing"}
    /\ reqPC' = "waitOpLock"
    /\ reqGen' = switchGen
    /\ UNCHANGED <<
        stdinBuf, stdoutBuf, serverWaitReply, writerPC, readerPC, writingLock, pipeDeadlocked,
        opLock, sessState, cancelled, switching, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

(* request() Phase 1: acquires operationLock — L818-840.
   BUG (L823): unconditionally sets `cancelled = false` BEFORE checking
   `throwIfCancelled(method)` at L838! So a session.cancel() called while
   waiting for operationLock is silently wiped out! *)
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
       ELSE \* CURRENT CODE (L823): overwrites cancelled = FALSE before L838!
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
        stdinBuf, stdoutBuf, serverWaitReply, writerPC, readerPC, writingLock, pipeDeadlocked,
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
        stdinBuf, stdoutBuf, serverWaitReply, writerPC, readerPC, writingLock, pipeDeadlocked,
        sessState, cancelled, switching, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

(* switchSnapshot() Step 1: takes stateLock, checks ready/preparing, sets
   switching = TRUE, bumps switchGen, releases stateLock, cancels inFlight — L566-582 *)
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
        stdinBuf, stdoutBuf, serverWaitReply, writerPC, readerPC, writingLock, pipeDeadlocked,
        opLock, clientID, clientAlive, clientInited, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchMutatedClosed,
        restartPC, closedAt
       >>

(* switchSnapshot() Step 2: acquires operationLock and runs prepareFiles() — L583-603.
   BUG (L583-603): never re-checks `state != .closed` under operationLock!
   If close() ran between L579 and L583, prepareFiles() mutates disk on a
   closed session! *)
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
        stdinBuf, stdoutBuf, serverWaitReply, writerPC, readerPC, writingLock, pipeDeadlocked,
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
        stdinBuf, stdoutBuf, serverWaitReply, writerPC, readerPC, writingLock, pipeDeadlocked,
        cancelled, switchGen, clientID, clientAlive, clientInited, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchMutatedClosed, switchUsedUninited,
        restartPC, restartCancelledBySwitch, closedAt
       >>

(* restartAfterCrash() — L1015-1087 (runs under operationLock).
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
       ELSE \* CURRENT CODE (L1054-1059): publishes client = newClient BEFORE initialize()!
            /\ clientID' = 2
            /\ restartPC' = "initializing"
    /\ UNCHANGED <<
        stdinBuf, stdoutBuf, serverWaitReply, writerPC, readerPC, writingLock, pipeDeadlocked,
        cancelled, switching, switchGen, clientInited,
        reqPC, reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartCancelledBySwitch, closedAt
       >>

(* restartAfterCrash() Step 2: newClient.initialize() finishes (L1063-1086). *)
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
        stdinBuf, stdoutBuf, serverWaitReply, writerPC, readerPC, writingLock, pipeDeadlocked,
        cancelled, switching, switchGen, didRestart,
        reqPC, reqGen, reqSentAfterCancel,
        switchPC, switchMutatedClosed, switchUsedUninited,
        restartCancelledBySwitch, closedAt
       >>

-----------------------------------------------------------------------------
Next ==
    \/ WriterStartPartial
    \/ ServerSendReverseRequest
    \/ ServerDrainStdin
    \/ WriterFinish
    \/ ReaderHandleReverseReq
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

(* INV 1 (LSP.swift:1031-1060, 1160-1235): No circular deadlock between client
   writer (holding `writing`), server reverse-request, and stdout reader. *)
NoPipeDeadlock == ~pipeDeadlocked

(* INV 2 (LSPLanguageSession.swift:566-603): switchSnapshot must never run
   prepareFiles() / mutate disk on a closed session. *)
NoSwitchMutationOnClosed == ~switchMutatedClosed

(* INV 3 (LSPLanguageSession.swift:529-535, 823): A queued request must not
   silently erase session.cancel() and proceed to talk to the server. *)
NoResurrectionAfterCancel == ~reqSentAfterCancel

(* INV 4 (LSPLanguageSession.swift:1054-1067): switchSnapshot must never
   observe or cancel a replacement client before `initialize()` completes. *)
NoSwitchOnUninitializedClient == ~switchUsedUninited

=============================================================================
