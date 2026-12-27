--------------------------- MODULE TrustRevocation ---------------------------
(*
 * Formal TLA+ model of repository trust across windows and processes:
 *   Sources/CodeInsightExact/TrustRegistry.swift
 *   Sources/CodeInsightApp/CodeInsightApp.swift (revokeRepositoryTrustAppLevel,
 *   applyTrustFile)
 *   Sources/CodeInsightAppModel/ExactCoordinator.swift (revokeTrust, stopRevokedWork)
 *
 * Every Cairn process of a user (release and development builds alike) shares
 * one trust.json. Models the registry's read-modify-write of that file, the
 * windows of repository A in each process, an app-level revoke of A racing a
 * window that closes and reopens, and each process following changes that
 * others make to the file. Repository B only exists in the file.
 * ExactCoordinator.tla models the sessions inside one window.
 *
 * Toggle the six Fix* constants in the .cfg file:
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
    FixRevokeFirst,     \* A revoke writes the registry before it looks for windows to stop
    FixWatchFile,       \* A process stops trusted servers when the file stops granting trust
    FixRequery          \* A file change makes a prepare that has not recorded its answer ask again

Repos == {"A", "B"}

VARIABLES
    disk,       \* SUBSET Repos: trusted repositories in trust.json
    intent,     \* SUBSET Repos: what the user's grants and revokes add up to (ghost)
    mem,        \* [Procs -> SUBSET Repos]: the copy a process read at launch
    op,         \* [Procs -> registry change in flight]; the actor runs one at a time
    win,        \* [Procs -> [Windows -> [st, trust]]]: windows of A and their server
    rev,        \* [Procs -> "idle" | "write" | "find" | "stop" | "apply" | "finish"]: revoke of
                \* A, or ("apply", "finish") the answer to a file change; one at a time
    toStop,     \* [Procs -> SUBSET Windows]: windows whose server that work still awaits
    notice,     \* [Procs -> BOOLEAN]: the file changed since the process last answered a change
    settled,    \* [Procs -> BOOLEAN]: this process revoked A and nobody trusted it since (ghost)
    staleTrust  \* BOOLEAN: a server got trust that the file no longer grants (ghost)

vars == <<disk, intent, mem, op, win, rev, toStop, notice, settled, staleTrust>>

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
    /\ notice = [p \in Procs |-> FALSE]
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
    /\ UNCHANGED <<disk, intent, mem, win, rev, toStop, settled, notice, staleTrust>>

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
    /\ notice' = IF FixWatchFile /\ disk' /= disk THEN [q \in Procs |-> TRUE] ELSE notice
    /\ UNCHANGED <<win, toStop, staleTrust>>

-----------------------------------------------------------------------------
(* Windows: a project has one window; a closing one keeps its claim *)

SetWindow(p, w, value) == win' = [win EXCEPT ![p][w] = value]

OpenWindow(p, w) ==
    /\ \A v \in Windows : win[p][v].st = "closed"
    /\ SetWindow(p, w, [st |-> "loading", trust |-> FALSE])
    /\ UNCHANGED <<disk, intent, mem, op, rev, toStop, settled, notice, staleTrust>>

(* ExactCoordinator.prepareSupported: the registry answers. Safe mode needs no
   further step, since only trust can turn stale. *)
QueryTrust(p, w) ==
    /\ win[p][w].st = "loading"
    /\ LET trusted == "A" \in (IF FixReadFile THEN disk ELSE mem[p])
       IN /\ SetWindow(p, w, [st |-> IF trusted THEN "answered" ELSE "running", trust |-> trusted])
          /\ staleTrust' = (staleTrust \/ (trusted /\ "A" \notin disk))
    /\ UNCHANGED <<disk, intent, mem, op, rev, toStop, settled, notice>>

(* The coordinator records the answer; from here on it knows the server's trust,
   so "running" includes a server that is still starting *)
StartServer(p, w) ==
    /\ win[p][w].st = "answered"
    /\ SetWindow(p, w, [win[p][w] EXCEPT !.st = "running"])
    /\ UNCHANGED <<disk, intent, mem, op, rev, toStop, settled, notice, staleTrust>>

CloseWindow(p, w) ==
    /\ win[p][w].st \in {"loading", "answered", "running", "stopping", "stopped"}
    /\ SetWindow(p, w, [win[p][w] EXCEPT !.st = "closing"])
    /\ UNCHANGED <<disk, intent, mem, op, rev, toStop, settled, notice, staleTrust>>

(* The server of a closing window, or of one the revoke stops, exits *)
ServerExits(p, w) ==
    /\ win[p][w].st \in {"closing", "stopping"}
    /\ SetWindow(p, w, IF win[p][w].st = "closing" THEN Closed
                       ELSE [st |-> "stopped", trust |-> FALSE])
    /\ toStop' = [toStop EXCEPT ![p] = @ \ {w}]
    /\ UNCHANGED <<disk, intent, mem, op, rev, settled, notice, staleTrust>>

(* Quit and launch again *)
Relaunch(p) ==
    /\ UsesCopy
    /\ op[p].kind = "none" /\ rev[p] = "idle"
    /\ \A w \in Windows : win[p][w].st = "closed"
    /\ mem[p] /= disk
    /\ mem' = [mem EXCEPT ![p] = disk]
    /\ UNCHANGED <<disk, intent, op, win, rev, toStop, settled, notice, staleTrust>>

-----------------------------------------------------------------------------
(* revokeRepositoryTrustAppLevel(A) *)

RevokeStart(p) ==
    /\ rev[p] = "idle"
    /\ rev' = [rev EXCEPT ![p] = IF FixRevokeFirst THEN "write" ELSE "find"]
    /\ UNCHANGED <<disk, intent, mem, op, win, toStop, settled, notice, staleTrust>>

RevokeWrite(p) ==
    /\ rev[p] = "write"
    /\ BeginChange(p, "revoke", "A")
    /\ UNCHANGED <<disk, intent, mem, win, rev, toStop, settled, notice, staleTrust>>

(* Tell every window of A to stop; its prepares are refused until the revoke ends *)
RevokeFindWindows(p) ==
    /\ rev[p] = "find"
    /\ toStop' = [toStop EXCEPT ![p] = {w \in Windows : win[p][w].st /= "closed"}]
    /\ win' = [win EXCEPT ![p] = [w \in Windows |->
                IF win[p][w].st \in {"loading", "answered", "running"}
                THEN [win[p][w] EXCEPT !.st = "stopping"] ELSE win[p][w]]]
    /\ rev' = [rev EXCEPT ![p] = "stop"]
    /\ UNCHANGED <<disk, intent, mem, op, settled, notice, staleTrust>>

RevokeAwaitServers(p) ==
    /\ rev[p] = "stop"
    /\ toStop[p] = {}
    /\ rev' = [rev EXCEPT ![p] = IF FixRevokeFirst THEN "finish" ELSE "write"]
    /\ UNCHANGED <<disk, intent, mem, op, win, toStop, settled, notice, staleTrust>>

(* Stopped windows prepare again, now in Safe mode *)
RevokeReturn(p) ==
    /\ rev[p] = "finish"
    /\ win' = [win EXCEPT ![p] = [w \in Windows |->
                IF win[p][w].st = "stopped"
                THEN [st |-> "loading", trust |-> FALSE] ELSE win[p][w]]]
    /\ rev' = [rev EXCEPT ![p] = "idle"]
    /\ UNCHANGED <<disk, intent, mem, op, toStop, settled, notice, staleTrust>>

-----------------------------------------------------------------------------
(* applyTrustFile: answer a change of trust.json, whichever process made it *)

ApplyTrustFile(p) ==
    /\ notice[p]
    /\ rev[p] = "idle"
    /\ LET revoked == {w \in Windows : "A" \notin disk /\ win[p][w].st = "running"
                                       /\ win[p][w].trust}
       IN /\ win' = [win EXCEPT ![p] = [w \in Windows |->
                        IF w \in revoked THEN [win[p][w] EXCEPT !.st = "stopping"]
                        ELSE IF FixRequery /\ win[p][w].st = "answered"
                        THEN [st |-> "loading", trust |-> FALSE] ELSE win[p][w]]]
          /\ toStop' = [toStop EXCEPT ![p] = revoked]
          /\ rev' = [rev EXCEPT ![p] = IF revoked = {} THEN "idle" ELSE "apply"]
    /\ notice' = [notice EXCEPT ![p] = FALSE]
    /\ UNCHANGED <<disk, intent, mem, op, settled, staleTrust>>

(* RevokeReturn then prepares the stopped windows again *)
ApplyAwaitServers(p) ==
    /\ rev[p] = "apply"
    /\ toStop[p] = {}
    /\ rev' = [rev EXCEPT ![p] = "finish"]
    /\ UNCHANGED <<disk, intent, mem, op, win, toStop, notice, settled, staleTrust>>

-----------------------------------------------------------------------------
Next ==
    \E p \in Procs :
        \/ \E kind \in {"grant", "revoke"}, repo \in Repos : UserChange(p, kind, repo)
        \/ WriteChange(p)
        \/ \E w \in Windows :
            \/ OpenWindow(p, w)
            \/ QueryTrust(p, w)
            \/ StartServer(p, w)
            \/ CloseWindow(p, w)
            \/ ServerExits(p, w)
        \/ Relaunch(p)
        \/ RevokeStart(p)
        \/ RevokeWrite(p)
        \/ RevokeFindWindows(p)
        \/ RevokeAwaitServers(p)
        \/ RevokeReturn(p)
        \/ ApplyTrustFile(p)
        \/ ApplyAwaitServers(p)

(* Cairn's own steps finish; users need not act. A lock that is free again and
   again is eventually taken. *)
Fairness ==
    \A p \in Procs :
        /\ WF_vars(WriteChange(p))
        /\ SF_vars(RevokeWrite(p))
        /\ WF_vars(RevokeFindWindows(p))
        /\ WF_vars(RevokeAwaitServers(p))
        /\ WF_vars(RevokeReturn(p))
        /\ WF_vars(ApplyAwaitServers(p))
        /\ \A w \in Windows : WF_vars(ServerExits(p, w))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* INV 1: No change is lost, so a revoked repository never comes back by itself *)
FileMatchesIntent == disk = intent

(* INV 2: A query never answers with trust that the file no longer grants *)
NoStaleTrust == ~staleTrust

(* INV 3: Once a revoke returned, its process runs no trusted server for A *)
NoTrustedServerAfterRevoke ==
    \A p \in Procs :
        settled[p] /\ rev[p] = "idle" => \A w \in Windows : ~win[p][w].trust

(* INV 4: Once a process has answered every change of the file, it runs no trusted
   server that the file does not grant, whichever process revoked it *)
TrustFollowsFile ==
    \A p \in Procs :
        "A" \notin disk /\ ~notice[p] /\ rev[p] = "idle" =>
            \A w \in Windows : ~(win[p][w].st = "running" /\ win[p][w].trust)

(* LIVE: Every revoke, and every answer to a file change, returns *)
RevokeReturns == \A p \in Procs : rev[p] /= "idle" ~> rev[p] = "idle"

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanRevokeWhileAServerStarts == \E p \in Procs, w \in Windows : rev[p] = "find" /\ win[p][w] = [st |-> "answered", trust |-> TRUE]
CanLearnOfAForeignRevoke ==
    \E p \in Procs, w \in Windows :
        notice[p] /\ "A" \notin disk /\ rev[p] = "idle" /\ win[p][w] = [st |-> "running", trust |-> TRUE]
CanWorkAfterRevoke == \E p \in Procs, w \in Windows : settled[p] /\ rev[p] = "idle" /\ win[p][w].st = "running"

=============================================================================
