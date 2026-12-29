--------------------------- MODULE LSPSessionClient ---------------------------
(*
 * One analysis session over a language server that may crash:
 *   Sources/CodeInsightExact/LSPLanguageSession.swift
 *
 * Several threads use a session: requests, a switch to another version of the files, a cancel, a
 * close. `operationLock` lets one of them at a time talk to the server, except for cancel and
 * close, which never wait for it. `stateLock` guards the rest; a step here is what one thread
 * does under stateLock or between two events that others can see. A session starts its server
 * again once.
 *
 * LSPPipe.tla has the pipes between one LSPClient and its server, ExactCoordinator.tla the
 * sessions of a window.
 *
 * Left out: what a server says while it loads, except that `ready` may come at any time before a
 * request has seen it; a diagnostic that makes the session unavailable for good.
 *
 * Each Fix* constant is a protection in the code. All are TRUE in LSPSessionClient_Fixed.cfg,
 * which is the code as it is; without any one of them a property below breaks.
 * LSPSessionTrace.tla checks recorded runs of the real class against this module.
 *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Reqs,                       \* Threads that ask, one request after the other
    FixSwitchRecheckClosed,     \* A switch looks again whether the session is closed once it has the lock
    FixPreserveCancelFlag,      \* A request clears `cancelled` only if nothing was cancelled since its view
    FixPublishClientAfterInit,  \* A new server is the session's client only once it is initialized
    FixStaleRequests,           \* A request made before a switch, a cancel or a close is not sent
    FixSwitchClosesFiles,       \* A switch closes the documents that are open
    FixRestartOpensFiles,       \* A new server is sent the documents again
    FixRestartRecheckClosed,    \* A restart looks again whether the session is closed
    FixTakeReplacement,         \* A request whose server another one has replaced takes the new one
    FixSwitchResult             \* A switch fails if the session became unavailable meanwhile

Clients == {1, 2}
None == 0

VARIABLES
    server,     \* [Clients -> "none", "starting", "running" or "gone"]
    docs,       \* [Clients -> "none", "new" or "old": the documents that the server has open are
                \*   those of the session's snapshot, or of an earlier one]
    client,     \* The session's client
    initing,    \* initializingClient, or None
    state,      \* "preparing", "ready", "unavailable" or "closed"
    cancelled,  \* BOOLEAN
    didRestart, \* BOOLEAN
    opened,     \* BOOLEAN: openedFiles is not empty
    lock,       \* operationLock: "none", "switch" or the request that holds it
    req,        \* [Reqs -> a request, see NoReq]
    switch,     \* [pc, stopped]: "idle", "waiting", "changing" its files, "settling",
                \*   "done" or "failed"; stopped if a cancel came since it began
    closing     \* The clients that close() still has to close

vars == <<server, docs, client, initing, state, cancelled, didRestart, opened, lock, req, switch, closing>>

(* pc       "idle"
            "view"      waits until no switch runs
            "prepare"   wants the lock, to open its document
            "opening"   has it
            "loading"   waits until the server has loaded, without the lock
            "ask"       wants the lock, to ask
            "asking"    has it, and has asked
            "crashed"   wants the lock, to start the server again
            "starting", "started", "initing", "inited"   has it, and does that
   client   the one it uses, None before it has chosen
   again    this request has seen a restart
   first    it restarts before it asked anything
   stale    a cancel or a switch came after it read the snapshot, or the session is closed
   dropped  whoever asked does not want it any more *)
NoReq == [pc |-> "idle", client |-> None, again |-> FALSE, first |-> FALSE, stale |-> FALSE, dropped |-> FALSE]

Init ==
    /\ server = [c \in Clients |-> IF c = 1 THEN "running" ELSE "none"]
    /\ docs = [c \in Clients |-> "none"]
    /\ client = 1
    /\ initing = None
    /\ state \in {"preparing", "ready"}
    /\ cancelled = FALSE
    /\ didRestart = FALSE
    /\ opened = FALSE
    /\ lock = "none"
    /\ req = [r \in Reqs |-> NoReq]
    /\ switch = [pc |-> "idle", stopped |-> FALSE]
    /\ closing = {}

-----------------------------------------------------------------------------
Runs(c) == c /= None /\ server[c] \in {"starting", "running"}
Switching == switch.pc /= "idle"
Ends(c) == server' = [server EXCEPT ![c] = "gone"]

(* Those that have read the snapshot *)
Outdated == [r \in Reqs |-> IF req[r].pc \in {"idle", "view"} THEN req[r] ELSE [req[r] EXCEPT !.stale = TRUE]]
Unavailable == state' = IF state = "closed" THEN state ELSE "unavailable"
MarksReady == state' = IF ~Switching /\ state = "preparing" THEN "ready" ELSE state
MarksPreparing == state' = IF ~Switching /\ state = "ready" THEN "preparing" ELSE state

(* A client that close() already closes is left to it. *)
Closed(c) == IF c \in closing THEN server[c] ELSE "gone"

Goes(r, pc) == req' = [req EXCEPT ![r].pc = pc]
Returns(r) == req' = [req EXCEPT ![r] = NoReq]
Unlocks == lock' = "none"

-----------------------------------------------------------------------------
(* Requests *)

Begins(r) ==
    /\ req[r].pc = "idle"
    /\ Goes(r, "view")
    /\ UNCHANGED <<server, docs, client, initing, state, cancelled, didRestart, opened, lock, switch, closing>>

Views(r) ==
    /\ req[r].pc = "view" /\ ~Switching
    /\ req' = [req EXCEPT ![r].pc = "prepare", ![r].stale = (state = "closed")]
    /\ UNCHANGED <<server, docs, client, initing, state, cancelled, didRestart, opened, lock, switch, closing>>

(* cancel(batch:) *)
Drops(r) ==
    /\ req[r].pc /= "idle" /\ ~req[r].dropped
    /\ req' = [req EXCEPT ![r].dropped = TRUE]
    /\ UNCHANGED <<server, docs, client, initing, state, cancelled, didRestart, opened, lock, switch, closing>>

Unwanted(r) == req[r].dropped \/ (FixStaleRequests /\ req[r].stale)

(* Nothing it waits for is wanted any more: nil *)
GivesUp(r) ==
    /\ \/ req[r].pc \in {"view", "crashed"} /\ req[r].dropped
       \/ req[r].pc \in {"loading", "asking"} /\ Unwanted(r)
       \/ req[r].pc = "ask" /\ lock = "none" /\ Unwanted(r)
    /\ Returns(r)
    /\ IF lock = r THEN Unlocks ELSE UNCHANGED lock
    /\ UNCHANGED <<server, docs, client, initing, state, cancelled, didRestart, opened, switch, closing>>

Prepares(r) ==
    /\ req[r].pc = "prepare" /\ lock = "none"
    /\ cancelled' = IF ~req[r].dropped /\ (~req[r].stale \/ ~FixPreserveCancelFlag) THEN FALSE ELSE cancelled
    /\ LET mine == req[r].client
           cannot == mine = None /\ state = "unavailable" /\ didRestart
       IN IF Unwanted(r) \/ cannot
          THEN Returns(r) /\ UNCHANGED <<lock, didRestart, state>>
          ELSE /\ lock' = r
               /\ IF mine = None /\ state = "unavailable"
                  THEN /\ req' = [req EXCEPT ![r].pc = "starting", ![r].first = TRUE]
                       /\ didRestart' = TRUE /\ state' = "preparing"
                  ELSE /\ req' = [req EXCEPT ![r].pc = "opening", ![r].client = IF mine = None THEN client ELSE mine]
                       /\ UNCHANGED <<didRestart, state>>
    /\ UNCHANGED <<server, docs, client, initing, opened, switch, closing>>

(* Writing to a server that has just crashed may still seem to work, but not once a restart has
   closed its client. *)
Opens(r) ==
    /\ req[r].pc = "opening"
    /\ opened \/ req[r].client = client
    /\ IF opened THEN UNCHANGED docs ELSE docs' = [docs EXCEPT ![req[r].client] = "new"]
    /\ opened' = TRUE
    /\ Goes(r, "loading") /\ Unlocks
    /\ UNCHANGED <<server, client, initing, state, cancelled, didRestart, switch, closing>>

Loaded(r) ==
    /\ req[r].pc = "loading"
    /\ Goes(r, "ask")
    /\ MarksReady
    /\ UNCHANGED <<server, docs, client, initing, cancelled, didRestart, opened, lock, switch, closing>>

Asks(r) ==
    /\ req[r].pc = "ask" /\ lock = "none" /\ ~Unwanted(r)
    /\ server[req[r].client] = "running"
    /\ Goes(r, "asking") /\ lock' = r
    /\ UNCHANGED <<server, docs, client, initing, state, cancelled, didRestart, opened, switch, closing>>

(* An answer, or an error that a restart does not help *)
Answered(r) ==
    /\ req[r].pc = "asking"
    /\ Returns(r) /\ Unlocks
    /\ MarksReady \/ UNCHANGED state
    /\ UNCHANGED <<server, docs, client, initing, cancelled, didRestart, opened, switch, closing>>

(* The server was still loading, or its files have just changed. *)
AsksAgain(r) ==
    /\ req[r].pc = "asking"
    /\ Goes(r, "prepare") /\ Unlocks
    /\ MarksPreparing
    /\ UNCHANGED <<server, docs, client, initing, cancelled, didRestart, opened, switch, closing>>

TimesOut(r) ==
    /\ req[r].pc \in {"opening", "loading"}
    /\ Returns(r)
    /\ IF lock = r THEN Unlocks ELSE UNCHANGED lock
    /\ UNCHANGED <<server, docs, client, initing, state, cancelled, didRestart, opened, switch, closing>>

FindsItGone(r) ==
    /\ \/ req[r].pc \in {"opening", "loading", "asking"}
       \/ req[r].pc = "ask" /\ lock = "none" /\ ~Unwanted(r)
    /\ server[req[r].client] = "gone"
    /\ IF req[r].again THEN Returns(r) /\ Unavailable ELSE Goes(r, "crashed") /\ UNCHANGED state
    /\ IF lock = r THEN Unlocks ELSE UNCHANGED lock
    /\ UNCHANGED <<server, docs, client, initing, cancelled, didRestart, opened, switch, closing>>

-----------------------------------------------------------------------------
(* restartAfterCrash() *)

HasReplacement(r) == FixTakeReplacement /\ client /= req[r].client /\ state \in {"preparing", "ready"}

TakesReplacement(r) ==
    /\ req[r].pc = "crashed" /\ lock = "none" /\ ~req[r].dropped
    /\ HasReplacement(r)
    /\ req' = [req EXCEPT ![r].pc = "prepare", ![r].client = client, ![r].again = TRUE]
    /\ UNCHANGED <<server, docs, client, initing, state, cancelled, didRestart, opened, lock, switch, closing>>

(* "restart exhausted", or the session is closed *)
Exhausted(r) ==
    /\ req[r].pc = "crashed" /\ lock = "none" /\ ~req[r].dropped
    /\ ~HasReplacement(r) /\ (didRestart \/ state = "closed")
    /\ Returns(r)
    /\ UNCHANGED <<server, docs, client, initing, state, cancelled, didRestart, opened, lock, switch, closing>>

RestartBegins(r) ==
    /\ req[r].pc = "crashed" /\ lock = "none" /\ ~req[r].dropped
    /\ ~HasReplacement(r) /\ ~didRestart /\ state /= "closed"
    /\ didRestart' = TRUE /\ state' = "preparing"
    /\ Goes(r, "starting") /\ lock' = r
    /\ UNCHANGED <<server, docs, client, initing, cancelled, opened, switch, closing>>

RestartStarts(r) ==
    /\ req[r].pc = "starting"
    /\ server' = [server EXCEPT ![1] = Closed(1), ![2] = "starting"]
    /\ Goes(r, "started")
    /\ UNCHANGED <<docs, client, initing, state, cancelled, didRestart, opened, lock, switch, closing>>

(* It could not start, or did not answer `initialize`. *)
RestartFails(r) ==
    /\ req[r].pc \in {"starting", "initing"}
    /\ server' = [server EXCEPT ![1] = Closed(1), ![2] = Closed(2)]
    /\ initing' = None
    /\ Unavailable
    /\ Returns(r) /\ Unlocks
    /\ UNCHANGED <<docs, client, cancelled, didRestart, opened, switch, closing>>

(* The session closed meanwhile. *)
RestartStops(r) ==
    /\ req[r].pc \in {"started", "inited"}
    /\ FixRestartRecheckClosed /\ state = "closed"
    /\ server' = [server EXCEPT ![2] = Closed(2)] /\ initing' = None
    /\ Returns(r) /\ Unlocks
    /\ UNCHANGED <<docs, client, state, cancelled, didRestart, opened, switch, closing>>

RestartInitializes(r) ==
    /\ req[r].pc = "started"
    /\ ~FixRestartRecheckClosed \/ state /= "closed"
    /\ initing' = 2
    /\ client' = IF FixPublishClientAfterInit THEN client ELSE 2
    /\ Goes(r, "initing")
    /\ UNCHANGED <<server, docs, state, cancelled, didRestart, opened, lock, switch, closing>>

RestartInitialized(r) ==
    /\ req[r].pc = "initing" /\ server[2] = "starting"
    /\ server' = [server EXCEPT ![2] = "running"]
    /\ Goes(r, "inited")
    /\ UNCHANGED <<docs, client, initing, state, cancelled, didRestart, opened, lock, switch, closing>>

RestartEnds(r) ==
    /\ req[r].pc = "inited"
    /\ ~FixRestartRecheckClosed \/ state /= "closed"
    /\ client' = 2 /\ initing' = None
    /\ state' = IF state = "closed" THEN state ELSE "preparing"
    /\ opened' = (opened /\ ~FixRestartOpensFiles)
    /\ IF req[r].first
       THEN /\ req' = [req EXCEPT ![r].pc = "opening", ![r].client = 2, ![r].first = FALSE]
            /\ UNCHANGED lock
       ELSE /\ req' = [req EXCEPT ![r].pc = "prepare", ![r].client = 2, ![r].again = TRUE]
            /\ Unlocks
    /\ UNCHANGED <<server, docs, cancelled, didRestart, switch, closing>>

-----------------------------------------------------------------------------
(* switchSnapshot() *)

SwitchBegins ==
    /\ switch.pc = "idle"
    /\ state \in {"ready", "preparing"}
    /\ switch' = [pc |-> "waiting", stopped |-> FALSE]
    /\ state' = "preparing"
    /\ cancelled' = FALSE
    /\ req' = Outdated
    /\ UNCHANGED <<server, docs, client, initing, didRestart, opened, lock, closing>>

(* Closes the documents, and lets the caller change the files. *)
SwitchGoes ==
    /\ switch.pc = "waiting" /\ lock = "none"
    /\ ~FixSwitchRecheckClosed \/ state /= "closed"
    /\ ~cancelled \/ state = "closed"
    /\ lock' = "switch"
    /\ switch' = [switch EXCEPT !.pc = "changing"]
    /\ IF FixSwitchClosesFiles
       THEN opened' = FALSE /\ docs' = [docs EXCEPT ![client] = "none"]
       ELSE UNCHANGED <<opened, docs>>
    /\ UNCHANGED <<server, client, initing, state, cancelled, didRestart, req, closing>>

SwitchChanges ==
    /\ switch.pc = "changing"
    /\ docs' = [c \in Clients |-> IF docs[c] = "new" THEN "old" ELSE docs[c]]
    /\ switch' = [switch EXCEPT !.pc = "settling"]
    /\ UNCHANGED <<server, client, initing, state, cancelled, didRestart, opened, lock, req, closing>>

(* Without a change to the files nothing is sent, so nothing tells whether the server runs. *)
SwitchSettles ==
    /\ switch.pc = "settling"
    /\ FixSwitchResult => state = "preparing"
    /\ state' = IF state = "preparing" THEN "ready" ELSE state
    /\ switch' = [switch EXCEPT !.pc = "done"] /\ Unlocks
    /\ UNCHANGED <<server, docs, client, initing, cancelled, didRestart, opened, req, closing>>

(* The files may be half changed: nobody restarts this session. *)
SwitchFails ==
    /\ switch.pc \in {"changing", "settling"} \/ (switch.pc = "waiting" /\ lock = "none")
    /\ Unavailable
    /\ didRestart' = (didRestart \/ state /= "closed")
    /\ switch' = [switch EXCEPT !.pc = "failed"]
    /\ IF lock = "switch" THEN Unlocks ELSE UNCHANGED lock
    /\ UNCHANGED <<server, docs, client, initing, cancelled, opened, req, closing>>

SwitchReturns ==
    /\ switch.pc \in {"done", "failed"}
    /\ switch' = [pc |-> "idle", stopped |-> FALSE]
    /\ UNCHANGED <<server, docs, client, initing, state, cancelled, didRestart, opened, lock, req, closing>>

-----------------------------------------------------------------------------
(* cancel() and close() *)

Cancels ==
    /\ cancelled' = TRUE
    /\ req' = Outdated
    /\ switch' = [switch EXCEPT !.stopped = Switching]
    /\ UNCHANGED <<server, docs, client, initing, state, didRestart, opened, lock, closing>>

Closes ==
    /\ state /= "closed"
    /\ state' = "closed" /\ cancelled' = TRUE
    /\ req' = Outdated
    /\ switch' = [switch EXCEPT !.stopped = Switching]
    /\ closing' = {client, initing} \ {None}
    /\ initing' = None
    /\ UNCHANGED <<server, docs, client, didRestart, opened, lock>>

CloseEnds(c) ==
    /\ c \in closing
    /\ Ends(c)
    /\ closing' = closing \ {c}
    /\ UNCHANGED <<docs, client, initing, state, cancelled, didRestart, opened, lock, req, switch>>

-----------------------------------------------------------------------------
(* The server *)

Crashes(c) ==
    /\ Runs(c)
    /\ Ends(c)
    /\ UNCHANGED <<docs, client, initing, state, cancelled, didRestart, opened, lock, req, switch, closing>>

(* The session hears that its client's process has exited, perhaps late. *)
HearsOfExit ==
    /\ server[client] = "gone" /\ state \in {"preparing", "ready"}
    /\ state' = "unavailable"
    /\ UNCHANGED <<server, docs, client, initing, cancelled, didRestart, opened, lock, req, switch, closing>>

(* The server says that it has loaded. *)
HearsReady ==
    /\ state = "preparing" /\ ~Switching
    /\ state' = "ready"
    /\ UNCHANGED <<server, docs, client, initing, cancelled, didRestart, opened, lock, req, switch, closing>>

-----------------------------------------------------------------------------
Own ==
    \/ \E r \in Reqs :
        \/ Views(r) \/ GivesUp(r) \/ Prepares(r) \/ Opens(r) \/ Loaded(r) \/ Asks(r) \/ Answered(r)
        \/ AsksAgain(r) \/ TimesOut(r) \/ FindsItGone(r)
        \/ TakesReplacement(r) \/ Exhausted(r) \/ RestartBegins(r) \/ RestartStarts(r) \/ RestartFails(r)
        \/ RestartStops(r) \/ RestartInitializes(r) \/ RestartInitialized(r) \/ RestartEnds(r)
    \/ SwitchGoes \/ SwitchChanges \/ SwitchSettles \/ SwitchFails \/ SwitchReturns
    \/ \E c \in Clients : CloseEnds(c)

Next ==
    \/ Own
    \/ \E r \in Reqs : Begins(r) \/ Drops(r)
    \/ SwitchBegins \/ Cancels \/ Closes
    \/ \E c \in Clients : Crashes(c)
    \/ HearsOfExit \/ HearsReady

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
Sends(r) == req[r].pc = "ask" /\ req'[r].pc = "asking"

(* PROP 1: a request is sent only while it is wanted, to a server that is initialized and has the
   documents of the snapshot that the request was made for *)
RequestIsCurrent ==
    [][\A r \in Reqs : Sends(r) =>
        ~req[r].stale /\ ~req[r].dropped /\ server[req[r].client] = "running" /\ docs[req[r].client] = "new"]_vars

(* PROP 2: a switch changes no files after a close or a cancel *)
SwitchIsWanted ==
    [][switch.pc = "waiting" /\ switch'.pc = "changing" => state /= "closed" /\ ~switch.stopped]_vars

(* PROP 3: a switch that succeeds leaves a session that answers *)
SwitchTellsTruth == [][switch.pc /= "done" /\ switch'.pc = "done" => state' = "ready"]_vars

(* PROP 4: a switch never stops a server that is about to replace a crashed one *)
SwitchLeavesRestart == [][switch.pc = "idle" /\ switch'.pc = "waiting" => server[client] /= "starting"]_vars

(* PROP 5: a request says that the server cannot come back only if there is none *)
ExhaustedIsTrue ==
    [][\A r \in Reqs : req[r].pc = "crashed" /\ req'[r].pc = "idle" /\ ~req[r].dropped =>
        state = "closed" \/ ~(client /= req[r].client /\ server[client] = "running" /\ state \in {"preparing", "ready"})]_vars

(* INV 1: every server that runs is known to whoever will close it *)
NoOrphan ==
    \A c \in Clients : Runs(c) =>
        \/ state /= "closed" /\ c \in {client, initing}
        \/ c \in closing
        \/ \E r \in Reqs : req[r].pc \in {"started", "inited"} /\ c = 2

(* INV 2: the files change, or a server starts, while nobody else talks to one *)
OneAtATime ==
    /\ \A r \in Reqs : (lock = r) = (req[r].pc \in {"opening", "asking", "starting", "started", "initing", "inited"})
    /\ (lock = "switch") = (switch.pc \in {"changing", "settling"})

(* INV 3: no waits in a circle *)
Settled == ~Switching /\ closing = {} /\ \A r \in Reqs : req[r].pc = "idle"
NothingHangs == Settled \/ ENABLED Own

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanCancelAQueuedRequest == \E r \in Reqs : req[r].pc = "prepare" /\ req[r].stale /\ lock /= "none"
CanCloseBeforeASwitchGoes == switch.pc = "waiting" /\ state = "closed"
CanSwitchDuringARestart == switch.pc = "waiting" /\ initing /= None
CanCloseDuringARestart == state = "closed" /\ \E r \in Reqs : req[r].pc = "started"
CanAskTheSecondServer == \E r \in Reqs : req[r].pc = "asking" /\ req[r].client = 2
CanSwitchTheSecondServer == client = 2 /\ switch.pc = "settling" /\ state = "preparing"
CanTwoSeeTheSameCrash == \A r \in Reqs : req[r].pc = "crashed"

=============================================================================
