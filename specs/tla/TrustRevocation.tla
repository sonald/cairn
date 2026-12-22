--------------------------- MODULE TrustRevocation ---------------------------
(*
 * Formal TLA+ model of repository trust across windows and processes:
 *   Sources/CodeInsightExact/TrustRegistry.swift
 *   Sources/CodeInsightApp/CodeInsightApp.swift (revokeRepositoryTrustAppLevel)
 *   Sources/CodeInsightAppModel/ExactCoordinator.swift (revokeTrust)
 *
 * Every Cairn process of a user (release and development builds alike) shares
 * one trust.json. Models the registry's read-modify-write of that file, the
 * windows of repository A in each process, and an app-level revoke of A racing
 * a window that closes and reopens. Repository B only exists in the file.
 * ExactCoordinator.tla models the sessions inside one window.
 *
 * Out of scope: a revoke does not stop servers another process already runs.
 *
 * Toggle the four Fix* constants in the .cfg file:
 *   - All FALSE : the implementation before the fixes
 *   - All TRUE  : the current implementation
 *)
EXTENDS FiniteSets

CONSTANTS
    Procs,              \* Cairn processes, e.g. {"p1", "p2"}
    Windows,            \* Windows of one process, e.g. {"w1", "w2"}
    FixMergeFile,       \* A change starts from the file, not from the copy read at launch
    FixFileLock,        \* A file lock spans the read and the write
    FixReadFile,        \* A trust query reads the file, not the copy read at launch
    FixRevokeFirst      \* A revoke writes the registry before it looks for windows to stop

Repos == {"A", "B"}

VARIABLES
    disk,       \* SUBSET Repos: trusted repositories in trust.json
    intent,     \* SUBSET Repos: what the user's grants and revokes add up to (ghost)
    mem,        \* [Procs -> SUBSET Repos]: the copy a process read at launch
    op,         \* [Procs -> registry change in flight]; the actor runs one at a time
    win,        \* [Procs -> [Windows -> [st, trust]]]: windows of A and their server
    rev,        \* [Procs -> "idle" | "write" | "find" | "stop" | "finish"]: revoke of A
    toStop,     \* [Procs -> SUBSET Windows]: windows whose server the revoke still awaits
    settled,    \* [Procs -> BOOLEAN]: this process revoked A and nobody trusted it since (ghost)
    staleTrust  \* BOOLEAN: a server got trust that the file no longer grants (ghost)

vars == <<disk, intent, mem, op, win, rev, toStop, settled, staleTrust>>

NoOp == [kind |-> "none", repo |-> "A", base |-> {}]
Closed == [st |-> "closed", trust |-> FALSE]

(* With both fixes nothing reads the copy, so it stays put and adds no states *)
UsesCopy == ~(FixMergeFile /\ FixReadFile)

Init ==
    /\ disk = {"A"}
    /\ intent = {"A"}
    /\ mem = [p \in Procs |-> {"A"}]
    /\ op = [p \in Procs |-> NoOp]
    /\ win = [p \in Procs |-> [w \in Windows |-> Closed]]
    /\ rev = [p \in Procs |-> "idle"]
    /\ toStop = [p \in Procs |-> {}]
    /\ settled = [p \in Procs |-> FALSE]
    /\ staleTrust = FALSE

-----------------------------------------------------------------------------
(* TrustRegistry: grant and revoke *)

(* Lock the file and read what the change starts from *)
BeginChange(p, kind, repo) ==
    /\ op[p].kind = "none"
    /\ FixFileLock => \A q \in Procs : op[q].kind = "none"
    /\ op' = [op EXCEPT ![p] = [kind |-> kind, repo |-> repo,
                                base |-> IF FixMergeFile THEN disk ELSE mem[p]]]

(* The user grants A or B, or revokes B, which no window here has open *)
UserChange(p, kind, repo) ==
    /\ <<kind, repo>> /= <<"revoke", "A">>
    /\ BeginChange(p, kind, repo)
    /\ UNCHANGED <<disk, intent, mem, win, rev, toStop, settled, staleTrust>>

(* Replace the file and unlock *)
WriteChange(p) ==
    /\ op[p].kind /= "none"
    /\ LET Apply(S) == IF op[p].kind = "grant" THEN S \cup {op[p].repo} ELSE S \ {op[p].repo}
       IN /\ disk' = Apply(op[p].base)
          /\ mem' = IF UsesCopy THEN [mem EXCEPT ![p] = Apply(op[p].base)] ELSE mem
          /\ intent' = Apply(intent)
    /\ settled' = IF op[p].repo /= "A" THEN settled
                  ELSE IF op[p].kind = "grant" THEN [q \in Procs |-> FALSE]
                  ELSE [settled EXCEPT ![p] = TRUE]
    /\ rev' = IF op[p].kind = "revoke" /\ op[p].repo = "A"
              THEN [rev EXCEPT ![p] = IF FixRevokeFirst THEN "find" ELSE "finish"]
              ELSE rev
    /\ op' = [op EXCEPT ![p] = NoOp]
    /\ UNCHANGED <<win, toStop, staleTrust>>

-----------------------------------------------------------------------------
(* Windows: a project has one window; a closing one keeps its claim *)

SetWindow(p, w, value) == win' = [win EXCEPT ![p][w] = value]

OpenWindow(p, w) ==
    /\ \A v \in Windows : win[p][v].st = "closed"
    /\ SetWindow(p, w, [st |-> "loading", trust |-> FALSE])
    /\ UNCHANGED <<disk, intent, mem, op, rev, toStop, settled, staleTrust>>

(* ExactCoordinator.prepareSupported: query the registry, then start the server *)
StartServer(p, w) ==
    /\ win[p][w].st = "loading"
    /\ LET trusted == "A" \in (IF FixReadFile THEN disk ELSE mem[p])
       IN /\ SetWindow(p, w, [st |-> "running", trust |-> trusted])
          /\ staleTrust' = (staleTrust \/ (trusted /\ "A" \notin disk))
    /\ UNCHANGED <<disk, intent, mem, op, rev, toStop, settled>>

CloseWindow(p, w) ==
    /\ win[p][w].st \in {"loading", "running", "stopping", "stopped"}
    /\ SetWindow(p, w, [win[p][w] EXCEPT !.st = "closing"])
    /\ UNCHANGED <<disk, intent, mem, op, rev, toStop, settled, staleTrust>>

(* The server of a closing window, or of one the revoke stops, exits *)
ServerExits(p, w) ==
    /\ win[p][w].st \in {"closing", "stopping"}
    /\ SetWindow(p, w, IF win[p][w].st = "closing" THEN Closed
                       ELSE [st |-> "stopped", trust |-> FALSE])
    /\ toStop' = [toStop EXCEPT ![p] = @ \ {w}]
    /\ UNCHANGED <<disk, intent, mem, op, rev, settled, staleTrust>>

(* Quit and launch again *)
Relaunch(p) ==
    /\ UsesCopy
    /\ op[p].kind = "none" /\ rev[p] = "idle"
    /\ \A w \in Windows : win[p][w].st = "closed"
    /\ mem[p] /= disk
    /\ mem' = [mem EXCEPT ![p] = disk]
    /\ UNCHANGED <<disk, intent, op, win, rev, toStop, settled, staleTrust>>

-----------------------------------------------------------------------------
(* revokeRepositoryTrustAppLevel(A) *)

RevokeStart(p) ==
    /\ rev[p] = "idle"
    /\ rev' = [rev EXCEPT ![p] = IF FixRevokeFirst THEN "write" ELSE "find"]
    /\ UNCHANGED <<disk, intent, mem, op, win, toStop, settled, staleTrust>>

RevokeWrite(p) ==
    /\ rev[p] = "write"
    /\ BeginChange(p, "revoke", "A")
    /\ UNCHANGED <<disk, intent, mem, win, rev, toStop, settled, staleTrust>>

(* Tell every window of A to stop; its prepares are refused until the revoke ends *)
RevokeFindWindows(p) ==
    /\ rev[p] = "find"
    /\ toStop' = [toStop EXCEPT ![p] = {w \in Windows : win[p][w].st /= "closed"}]
    /\ win' = [win EXCEPT ![p] = [w \in Windows |->
                IF win[p][w].st \in {"loading", "running"}
                THEN [win[p][w] EXCEPT !.st = "stopping"] ELSE win[p][w]]]
    /\ rev' = [rev EXCEPT ![p] = "stop"]
    /\ UNCHANGED <<disk, intent, mem, op, settled, staleTrust>>

RevokeAwaitServers(p) ==
    /\ rev[p] = "stop"
    /\ toStop[p] = {}
    /\ rev' = [rev EXCEPT ![p] = IF FixRevokeFirst THEN "finish" ELSE "write"]
    /\ UNCHANGED <<disk, intent, mem, op, win, toStop, settled, staleTrust>>

(* Stopped windows prepare again, now in Safe mode *)
RevokeReturn(p) ==
    /\ rev[p] = "finish"
    /\ win' = [win EXCEPT ![p] = [w \in Windows |->
                IF win[p][w].st = "stopped"
                THEN [st |-> "loading", trust |-> FALSE] ELSE win[p][w]]]
    /\ rev' = [rev EXCEPT ![p] = "idle"]
    /\ UNCHANGED <<disk, intent, mem, op, toStop, settled, staleTrust>>

-----------------------------------------------------------------------------
Next ==
    \E p \in Procs :
        \/ \E kind \in {"grant", "revoke"}, repo \in Repos : UserChange(p, kind, repo)
        \/ WriteChange(p)
        \/ \E w \in Windows :
            \/ OpenWindow(p, w)
            \/ StartServer(p, w)
            \/ CloseWindow(p, w)
            \/ ServerExits(p, w)
        \/ Relaunch(p)
        \/ RevokeStart(p)
        \/ RevokeWrite(p)
        \/ RevokeFindWindows(p)
        \/ RevokeAwaitServers(p)
        \/ RevokeReturn(p)

(* Cairn's own steps finish; users need not act. A lock that is free again and
   again is eventually taken. *)
Fairness ==
    \A p \in Procs :
        /\ WF_vars(WriteChange(p))
        /\ SF_vars(RevokeWrite(p))
        /\ WF_vars(RevokeFindWindows(p))
        /\ WF_vars(RevokeAwaitServers(p))
        /\ WF_vars(RevokeReturn(p))
        /\ \A w \in Windows : WF_vars(ServerExits(p, w))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* INV 1: No change is lost, so a revoked repository never comes back by itself *)
FileMatchesIntent == disk = intent

(* INV 2: A server never starts trusted once the file says otherwise *)
NoStaleTrust == ~staleTrust

(* INV 3: Once a revoke returned, its process runs no trusted server for A *)
NoTrustedServerAfterRevoke ==
    \A p \in Procs :
        settled[p] /\ rev[p] = "idle" => \A w \in Windows : ~win[p][w].trust

(* LIVE: Every revoke returns *)
RevokeReturns == \A p \in Procs : rev[p] /= "idle" ~> rev[p] = "idle"

=============================================================================
