--------------------------- MODULE TrustRevocation ---------------------------
(*
 * Repository trust across the windows and processes of a user:
 *   Sources/CodeInsightExact/TrustRegistry.swift
 *   Sources/CodeInsightAppModel/SharedTrust.swift
 *   Sources/CodeInsightAppModel/ExactCoordinator.swift (prepare, queryTrust, stopRevokedWork,
 *   stopAfterRevoke)
 *
 * Every Cairn process of a user (release and development builds alike) shares
 * one trust.json. Models the registry's read-modify-write of that file, the
 * window that has repository A open in each process, a revoke of A in the
 * settings, and each process following changes that others make to the file.
 * Repository B only exists in the file.
 *
 * A process has one window for A: opening A again waits until the window that
 * closes is gone. Its server is replaced whenever the window prepares again
 * (another commit, a new index, a grant), and the old one goes on meanwhile.
 * Only trusted servers matter here, so Safe ones do not appear.
 * ExactCoordinator.tla models the sessions inside one window.
 *
 * Left out: a trust file that cannot be read or written, a watch of it that
 * could not start, and the restart of a server that crashed.
 *
 * Each Fix* constant is a protection in the code. All are TRUE in
 * TrustRevocation_Fixed.cfg, which is the code as it is; without any one of
 * them a property below breaks.
 * TrustTrace.tla checks recorded runs of the real classes against this module.
 *)
EXTENDS FiniteSets

CONSTANTS
    Procs,              \* Cairn processes, e.g. {"p1", "p2"}
    FixMergeFile,       \* A change starts from the file, not from the copy read at launch
    FixFileLock,        \* A file lock spans the read and the write
    FixReadFile,        \* A trust query reads the file, not the copy read at launch
    FixRevokeFirst,     \* A revoke writes the registry before it stops the window's work
    FixWriteOnce,       \* Stopping the window's work does not write the revoke again
    FixWatchFile,       \* A process stops trusted servers when the file stops granting trust
    FixWatchWrites,     \* The watch tells writes apart also when the file says what it said before
    FixRequery          \* A file change makes a prepare that has not recorded its answer ask again

Repos == {"A", "B"}

VARIABLES
    disk,       \* SUBSET Repos: trusted repositories in trust.json
    intent,     \* SUBSET Repos: what the user's grants and revokes add up to (ghost)
    mem,        \* [Procs -> SUBSET Repos]: the copy a process read at launch
    seen,       \* [Procs -> SUBSET Repos]: what the file said when the process last answered a change
    op,         \* [Procs -> registry change in flight]; the actor runs one at a time
    win,        \* [Procs -> the window of A], see NoWindow
    rev,        \* [Procs -> "idle" | "write" | "stop" | "late" | "finish"]: a revoke of A, or
                \* ("finish") the answer to a file change; one at a time
    notice,     \* [Procs -> BOOLEAN]: the file changed since the process last answered a change
    settled,    \* [Procs -> BOOLEAN]: this process revoked A and nobody trusted it since (ghost)
    staleTrust  \* BOOLEAN: a server got trust that the file no longer grants (ghost)

vars == <<disk, intent, mem, seen, op, win, rev, notice, settled, staleTrust>>

NoOp == [kind |-> "none", repo |-> "A", base |-> {}]

(* life  "closed", "open" or "closing"
   prep  the current prepare: "none" (one may start and ask the registry at any time), "read"
         before the coordinator has recorded the answer, or "building" the server
   ans   the registry's answer to this prepare: whether A is trusted
   held  the coordinator has a trusted server, or a replaced prepare that is starting one
   dying a trusted server, or a prepare that starts one, is on its way out
   off   the work was stopped, and prepares are refused *)
NoWindow == [life |-> "closed", prep |-> "none", ans |-> FALSE,
             held |-> FALSE, dying |-> FALSE, off |-> FALSE]

(* With their fixes nothing reads mem or seen, so they stay put and add no states *)
UsesCopy == ~(FixMergeFile /\ FixReadFile)

Init ==
    /\ disk = {"A"}
    /\ intent = {"A"}
    /\ mem = [p \in Procs |-> {"A"}]
    /\ seen = [p \in Procs |-> {"A"}]
    /\ op = [p \in Procs |-> NoOp]
    /\ win = [p \in Procs |-> NoWindow]
    /\ rev = [p \in Procs |-> "idle"]
    /\ notice = [p \in Procs |-> FALSE]
    /\ settled = [p \in Procs |-> FALSE]
    /\ staleTrust = FALSE

-----------------------------------------------------------------------------
(* TrustRegistry: grant and revoke *)

FileIsFree == FixFileLock => \A q \in Procs : op[q].kind = "none"

Noticed ==
    [q \in Procs |-> FixWatchFile /\ IF FixWatchWrites THEN notice[q] \/ disk' /= disk ELSE disk' /= seen[q]]

(* Lock the file and read what the change starts from *)
BeginChange(p, kind, repo) ==
    /\ op[p].kind = "none"
    /\ FileIsFree
    /\ op' = [op EXCEPT ![p] = [kind |-> kind, repo |-> repo,
                                base |-> IF FixMergeFile THEN disk ELSE mem[p]]]

(* The user grants A, whose window may close meanwhile, or changes B, which no window has open *)
UserChange(p, kind, repo) ==
    /\ repo = "A" => kind = "grant"
    /\ BeginChange(p, kind, repo)
    /\ UNCHANGED <<disk, intent, mem, seen, win, rev, notice, settled, staleTrust>>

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
              THEN [rev EXCEPT ![p] = IF FixRevokeFirst THEN "stop" ELSE "finish"]
              ELSE rev
    /\ op' = [op EXCEPT ![p] = NoOp]
    /\ notice' = Noticed
    /\ UNCHANGED <<seen, win, staleTrust>>

-----------------------------------------------------------------------------
(* The window of A *)

SetWindow(p, value) ==
    /\ win' = [win EXCEPT ![p] = value]
    /\ UNCHANGED <<disk, intent, mem, seen, op, rev, notice, settled>>

(* A trusted server that runs or starts, as far as the coordinator knows *)
Trusts(p) == win[p].held \/ (win[p].prep = "building" /\ win[p].ans)

(* All work ends: what trusted servers there are, and what a prepare is starting *)
Stopped(p) == [win[p] EXCEPT !.prep = "none", !.ans = FALSE, !.held = FALSE, !.dying = @ \/ Trusts(p)]

OpenWindow(p) ==
    /\ win[p].life = "closed"
    /\ SetWindow(p, [NoWindow EXCEPT !.life = "open"])
    /\ UNCHANGED staleTrust

(* A new prepare replaces the one in flight, whose server may still come and waits like the one
   that ran before *)
ReplacePrepare(p) ==
    /\ win[p].prep \in {"read", "building"}
    /\ SetWindow(p, [win[p] EXCEPT !.held = Trusts(p), !.prep = "none", !.ans = FALSE])
    /\ UNCHANGED staleTrust

(* ExactCoordinator.prepare: the registry answers *)
QueryTrust(p) ==
    /\ win[p].life = "open" /\ ~win[p].off /\ win[p].prep = "none"
    /\ LET trusted == "A" \in (IF FixReadFile THEN disk ELSE mem[p])
       IN /\ SetWindow(p, [win[p] EXCEPT !.prep = "read", !.ans = trusted])
          /\ staleTrust' = (staleTrust \/ (trusted /\ "A" \notin disk))

(* The coordinator records the answer; from here on it knows what the server
   gets. A Safe prepare closes the trusted servers. *)
StartServer(p) ==
    /\ win[p].prep = "read"
    /\ SetWindow(p, IF win[p].ans THEN [win[p] EXCEPT !.prep = "building"]
                    ELSE [win[p] EXCEPT !.prep = "building", !.held = FALSE,
                                        !.dying = @ \/ win[p].held])
    /\ UNCHANGED staleTrust

(* The new server takes the place of the old one *)
ServerReady(p) ==
    /\ win[p].prep = "building"
    /\ SetWindow(p, [win[p] EXCEPT !.held = Trusts(p), !.prep = "none", !.ans = FALSE])
    /\ UNCHANGED staleTrust

(* A server that waited too long, or cannot follow to another commit, is closed *)
RetireServer(p) ==
    /\ win[p].held
    /\ SetWindow(p, [win[p] EXCEPT !.held = FALSE, !.dying = TRUE])
    /\ UNCHANGED staleTrust

ServerExits(p) ==
    /\ win[p].dying
    /\ SetWindow(p, [win[p] EXCEPT !.dying = FALSE])
    /\ UNCHANGED staleTrust

CloseWindow(p) ==
    /\ win[p].life = "open"
    /\ SetWindow(p, [Stopped(p) EXCEPT !.life = "closing"])
    /\ UNCHANGED staleTrust

(* Only once its servers have exited *)
WindowCloses(p) ==
    /\ win[p].life = "closing" /\ ~win[p].dying
    /\ SetWindow(p, NoWindow)
    /\ UNCHANGED staleTrust

(* Quit and launch again *)
Relaunch(p) ==
    /\ UsesCopy
    /\ op[p].kind = "none" /\ rev[p] = "idle"
    /\ win[p].life = "closed"
    /\ mem[p] /= disk
    /\ mem' = [mem EXCEPT ![p] = disk]
    /\ UNCHANGED <<disk, intent, seen, op, win, rev, notice, settled, staleTrust>>

-----------------------------------------------------------------------------
(* SharedTrust.revoke(A) *)

RevokeStart(p) ==
    /\ rev[p] = "idle"
    /\ rev' = [rev EXCEPT ![p] = IF FixRevokeFirst THEN "write" ELSE "stop"]
    /\ UNCHANGED <<disk, intent, mem, seen, op, win, notice, settled, staleTrust>>

(* The window may have closed meanwhile *)
ServersExited(p) == win[p].off => ~win[p].dying

RevokeWrite(p) ==
    /\ rev[p] = "write" \/ (rev[p] = "late" /\ ServersExited(p))
    /\ BeginChange(p, "revoke", "A")
    /\ UNCHANGED <<disk, intent, mem, seen, win, rev, notice, settled, staleTrust>>

(* All work for A stops, also in a window that closes. One that opens later reads the file. *)
RevokeStops(p) ==
    /\ rev[p] = "stop"
    /\ win' = IF win[p].life = "closed" THEN win
              ELSE [win EXCEPT ![p] = [Stopped(p) EXCEPT !.off = TRUE]]
    /\ rev' = [rev EXCEPT ![p] = IF ~FixRevokeFirst THEN "late"
                                ELSE IF win[p].life = "closed" THEN "idle" ELSE "finish"]
    /\ IF FixWriteOnce \/ win[p].life = "closed" THEN UNCHANGED <<disk, notice>>
       ELSE FileIsFree /\ disk' = disk \ {"A"} /\ notice' = Noticed
    /\ UNCHANGED <<intent, mem, seen, op, settled, staleTrust>>

(* The stopped window prepares again once its servers have exited *)
Finish(p) ==
    /\ rev[p] = "finish"
    /\ ServersExited(p)
    /\ win' = [win EXCEPT ![p].off = FALSE]
    /\ rev' = [rev EXCEPT ![p] = "idle"]
    /\ UNCHANGED <<disk, intent, mem, seen, op, notice, settled, staleTrust>>

-----------------------------------------------------------------------------
(* SharedTrust.applyFile: answer a change of trust.json, whichever process made it. A trusted
   server that the file does not grant is stopped like in a revoke. *)

ApplyTrustFile(p) ==
    /\ notice[p]
    /\ rev[p] = "idle"
    /\ LET revoked == "A" \notin disk /\ win[p].life = "open" /\ Trusts(p)
       IN /\ win' = [win EXCEPT ![p] =
                        IF revoked THEN [Stopped(p) EXCEPT !.off = TRUE]
                        ELSE IF FixRequery /\ win[p].prep = "read"
                             THEN [win[p] EXCEPT !.prep = "none", !.ans = FALSE]
                        ELSE win[p]]
          /\ rev' = [rev EXCEPT ![p] = IF revoked THEN "finish" ELSE "idle"]
    /\ notice' = [notice EXCEPT ![p] = FALSE]
    /\ seen' = IF FixWatchWrites THEN seen ELSE [seen EXCEPT ![p] = disk]
    /\ UNCHANGED <<disk, intent, mem, op, settled, staleTrust>>

-----------------------------------------------------------------------------
Next ==
    \E p \in Procs :
        \/ \E kind \in {"grant", "revoke"}, repo \in Repos : UserChange(p, kind, repo)
        \/ WriteChange(p)
        \/ OpenWindow(p)
        \/ ReplacePrepare(p)
        \/ QueryTrust(p)
        \/ StartServer(p)
        \/ ServerReady(p)
        \/ RetireServer(p)
        \/ ServerExits(p)
        \/ CloseWindow(p)
        \/ WindowCloses(p)
        \/ Relaunch(p)
        \/ RevokeStart(p)
        \/ RevokeWrite(p)
        \/ RevokeStops(p)
        \/ Finish(p)
        \/ ApplyTrustFile(p)

(* Cairn's own steps finish; users need not act. A lock that is free again and
   again is eventually taken. *)
Fairness ==
    \A p \in Procs :
        /\ WF_vars(WriteChange(p))
        /\ SF_vars(RevokeWrite(p))
        /\ WF_vars(RevokeStops(p) \/ Finish(p))
        /\ WF_vars(ServerExits(p))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* INV 1: No change is lost, so a revoked repository never comes back by itself, and trust that
   the user gave stays *)
FileMatchesIntent == disk = intent

(* INV 2: A query never answers with trust that the file no longer grants *)
NoStaleTrust == ~staleTrust

(* INV 3: Once a revoke returned, its process runs no trusted server for A *)
NoTrustedServerAfterRevoke ==
    \A p \in Procs : settled[p] /\ rev[p] = "idle" => ~Trusts(p) /\ ~win[p].dying

(* INV 4: Once a process has answered every change of the file, it keeps no trusted
   server that the file does not grant, whichever process revoked it *)
TrustFollowsFile ==
    \A p \in Procs : "A" \notin disk /\ ~notice[p] /\ rev[p] = "idle" => ~Trusts(p)

(* LIVE: Every revoke, and every answer to a file change, returns *)
RevokeReturns == \A p \in Procs : rev[p] /= "idle" ~> rev[p] = "idle"

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanRevokeWhileAServerStarts ==
    \E p \in Procs : rev[p] = "stop" /\ win[p].prep = "building" /\ win[p].ans
CanRevokeWhileAWindowCloses == \E p \in Procs : rev[p] = "stop" /\ win[p].life = "closing" /\ win[p].dying
CanLearnOfAForeignRevoke == \E p \in Procs : notice[p] /\ "A" \notin disk /\ rev[p] = "idle" /\ win[p].held
CanReplaceATrustedServer == \E p \in Procs : win[p].held /\ win[p].prep = "read" /\ ~win[p].ans
CanGrantDuringARevoke == \E p \in Procs : rev[p] = "stop" /\ "A" \in disk
CanWorkAfterRevoke == \E p \in Procs : settled[p] /\ rev[p] = "idle" /\ win[p].prep = "building"

=============================================================================
