--------------------------- MODULE ExactCoordinator ---------------------------
(*
 * The language servers of one window:
 *   Sources/CodeInsightAppModel/ExactCoordinator.swift
 *
 * A window has at most one server for its workspace and one for the commit it looks at, whose files
 * are in a checkout directory. One of them answers (`active`), the other is parked. Models how
 * they are started, switched, parked, started again after a crash and stopped: by a new prepare, a
 * revoke of trust, a clear of the checkouts and a shutdown. The window may prepare again after
 * each of these.
 *
 * All state here belongs to the main actor. What takes long runs elsewhere, and a step here comes
 * between two waits there: a prepare asks for trust, builds and ends; `chain` is closeTask, whose
 * items end one after the other.
 *
 * Every wait is for what was under way when it began, so new work does not hold it up.
 *
 * Left out: projects other than the window's one, languages, several analysis units, a project on
 * a remote host. CheckoutStore.tla has the directories of several windows, TrustRevocation.tla the
 * trust file and several processes.
 *
 * Each Fix* constant is a protection in the code. All are TRUE in ExactCoordinator_Fixed.cfg,
 * which is the code as it is; without any one of them a property below breaks.
 * ExactTrace.tla checks recorded runs of the real class against this module.
 *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Servers,                    \* 1..n: names for servers that run at the same time
    Restarts,                   \* names for restarts under way at the same time
    MaxChain,                   \* the user waits when so many items are in the chain
    FixRevokeStopWorkspaces,    \* A revoke also stops what only a prepare or the chain still has
    FixStandbyCloseChain,       \* The chain closes a parked server that is evicted
    FixRestartTracking,         \* A stop waits for restarts under way
    FixClearCheckoutsChain,     \* No prepare during a clear, and a later stop or prepare waits for it
    FixSlotEpoch,               \* A prepare that a stop overtook closes its server
    FixRestartRecheck           \* A restart that was overtaken closes its server

Slots == {"worktree", "checkout"}
None == 0

VARIABLES
    server,     \* [Servers -> [run, slot, trusted]]
    checkout,   \* BOOLEAN: the checkout directory exists
    trust,      \* BOOLEAN: the registry trusts the project
    slots,      \* [Slots -> Servers or None]
    active,     \* "none" or the slot whose server answers
    queued,     \* The latest prepare, until it has its slot's server, see NotQueued
    work,       \* The prepare that builds, see NoWork
    restart,    \* [Restarts -> a restart after a crash, see NoRestart]
    chain,      \* Seq of items, see Item
    sync,       \* SUBSET Servers: closed at once, not in turn (shutdown)
    revoke,     \* [pc, ahead, restarts]: "idle", "stop", "early" or "wait"
    clear,      \* [pc, ahead, alone]: a clear: "idle", "wait" or, until the next prepare,
                \* "returned"; alone if no prepare came since it began
    stop        \* The same for a shutdown

vars == <<server, checkout, trust, slots, active, queued, work, restart, chain, sync, revoke, clear, stop>>

(* `ahead` is always how many items of the chain are still to end.
   ans is "none" before the registry has answered. *)
NotQueued == [on |-> FALSE, slot |-> "worktree", ahead |-> 0, ans |-> "none"]

(* pc       "none", "building", "built", or "dropping": its server has to go
   took     the slot had a server
   old      that server, until it is closed; it may follow to the new version
   new      the server that will take the slot
   retired  the other slot's server, if its trust differs
   latest   no other prepare or stop came since
   mayPark  the slots were not emptied since *)
NoWork == [pc |-> "none", slot |-> "worktree", trusted |-> FALSE, took |-> FALSE, old |-> None,
           new |-> None, retired |-> {}, latest |-> FALSE, mayPark |-> FALSE]

(* pc  "none", "pausing", "starting", "started", or "dropping" as above
   prev is the crashed server; current as long as that is still the active one *)
NoRestart == [pc |-> "none", prev |-> None, new |-> None, slot |-> "worktree", trusted |-> FALSE,
              current |-> FALSE]

(* What one item does, in this order: waits for the prepare that builds, closes servers, waits for
   restarts, and deletes the checkout directory *)
Item == [prepare |-> FALSE, close |-> {}, restarts |-> {}, delete |-> FALSE]

NoServer == [run |-> FALSE, slot |-> "worktree", trusted |-> FALSE]

Init ==
    /\ server = [s \in Servers |-> NoServer]
    /\ checkout = FALSE
    /\ trust = TRUE
    /\ slots = [x \in Slots |-> None]
    /\ active = "none"
    /\ queued = NotQueued
    /\ work = NoWork
    /\ restart = [r \in Restarts |-> NoRestart]
    /\ chain = <<>>
    /\ sync = {}
    /\ revoke = [pc |-> "idle", ahead |-> 0, restarts |-> {}]
    /\ clear = [pc |-> "idle", ahead |-> 0, alone |-> FALSE]
    /\ stop = [pc |-> "idle", ahead |-> 0, alone |-> FALSE]

-----------------------------------------------------------------------------
Free == {s \in Servers : ~server[s].run}
Room == Len(chain) < MaxChain
Suspended == revoke.pc \in {"early", "wait"}
Maintained == FixClearCheckoutsChain /\ clear.pc = "wait"
RestartsUnderWay == {r \in Restarts : restart[r].pc /= "none"}
InSlots == {slots[x] : x \in Slots} \ {None}

(* A process ends; nobody has it any more. *)
Exits(s) ==
    /\ server' = [server EXCEPT ![s] = NoServer]
    /\ slots' = [x \in Slots |-> IF slots[x] = s THEN None ELSE slots[x]]
    /\ sync' = sync \ {s}
    /\ chain' = [n \in DOMAIN chain |-> [chain[n] EXCEPT !.close = @ \ {s}]]

Starts(s, slot, trusted) == server' = [server EXCEPT ![s] = [run |-> TRUE, slot |-> slot, trusted |-> trusted]]

(* invalidate(): parks the active server; the chain waits for a prepare that builds, and one that
   does not yet comes to nothing. *)
Overtaken == [r \in Restarts |-> [restart[r] EXCEPT !.current = FALSE, !.prev = None]]
WaitsForWork == IF work.latest THEN <<[Item EXCEPT !.prepare = TRUE]>> ELSE <<>>

-----------------------------------------------------------------------------
(* prepare() *)

Invalidate ==
    /\ Room
    /\ active' = "none"
    /\ queued' = NotQueued
    /\ work' = [work EXCEPT !.latest = FALSE]
    /\ restart' = Overtaken
    /\ chain' = chain \o WaitsForWork
    /\ UNCHANGED <<server, checkout, trust, slots, sync, revoke, clear, stop>>

NotAlone(call) == [call EXCEPT !.pc = IF @ = "returned" THEN "idle" ELSE @, !.alone = FALSE]

Prepare(slot) ==
    IF Suspended \/ Maintained THEN Invalidate ELSE
    /\ Room
    /\ active' = "none"
    /\ queued' = [on |-> TRUE, slot |-> slot, ahead |-> Len(chain) + Len(WaitsForWork), ans |-> "none"]
    /\ work' = [work EXCEPT !.latest = FALSE]
    /\ restart' = Overtaken
    /\ chain' = chain \o WaitsForWork
    /\ clear' = NotAlone(clear)
    /\ stop' = NotAlone(stop)
    /\ UNCHANGED <<server, checkout, trust, slots, sync, revoke>>

AskTrust ==
    /\ queued.on /\ queued.ahead = 0 /\ queued.ans = "none"
    /\ queued' = [queued EXCEPT !.ans = IF trust THEN "trusted" ELSE "safe"]
    /\ UNCHANGED <<server, checkout, trust, slots, active, work, restart, chain, sync, revoke, clear, stop>>

(* Takes the slot's server *)
Take ==
    /\ queued.on /\ queued.ans /= "none"
    /\ LET trusted == queued.ans = "trusted"
           other == CHOOSE x \in Slots : x /= queued.slot
           retires == slots[other] /= None /\ server[slots[other]].trusted /= trusted
       IN /\ work' = [pc |-> "building", slot |-> queued.slot, trusted |-> trusted,
                      took |-> slots[queued.slot] /= None, old |-> slots[queued.slot], new |-> None,
                      retired |-> IF retires THEN {slots[other]} ELSE {},
                      latest |-> TRUE, mayPark |-> TRUE]
          /\ slots' = [slots EXCEPT ![queued.slot] = None, ![other] = IF retires THEN None ELSE @]
    /\ queued' = NotQueued
    /\ UNCHANGED <<server, checkout, trust, active, restart, chain, sync, revoke, clear, stop>>

(* The retired server goes first, then one that cannot follow. *)
WorkCloses(s) ==
    /\ work.pc = "building"
    /\ s \in work.retired \/ (work.retired = {} /\ s = work.old)
    /\ Exits(s)
    /\ work' = [work EXCEPT !.retired = @ \ {s}, !.old = IF @ = s THEN None ELSE @]
    /\ UNCHANGED <<checkout, trust, active, queued, restart, revoke, clear, stop>>

MakesCheckout ==
    /\ work.pc = "building" /\ work.slot = "checkout" /\ work.retired = {}
    /\ ~checkout /\ ~Maintained
    /\ checkout' = TRUE
    /\ UNCHANGED <<server, trust, slots, active, queued, work, restart, chain, sync, revoke, clear, stop>>

Ready == work.pc = "building" /\ work.retired = {} /\ (work.slot = "checkout" => checkout)

Follows ==
    /\ Ready
    /\ work.old /= None /\ server[work.old].trusted = work.trusted
    /\ work' = [work EXCEPT !.pc = "built", !.new = work.old]
    /\ UNCHANGED <<server, checkout, trust, slots, active, queued, restart, chain, sync, revoke, clear, stop>>

WorkStarts(s) ==
    /\ Ready /\ work.old = None
    /\ s \in Free
    /\ Starts(s, work.slot, work.trusted)
    /\ work' = [work EXCEPT !.pc = "built", !.new = s]
    /\ UNCHANGED <<checkout, trust, slots, active, queued, restart, chain, sync, revoke, clear, stop>>

(* No server for this version *)
WorkFails ==
    /\ work.pc = "building" /\ work.retired = {} /\ work.old = None
    /\ work' = NoWork
    /\ UNCHANGED <<server, checkout, trust, slots, active, queued, restart, chain, sync, revoke, clear, stop>>

(* Of an overtaken prepare the server is parked, unless the slots were emptied. *)
WorkEnds ==
    /\ work.pc = "built"
    /\ IF work.mayPark \/ ~FixSlotEpoch
       THEN /\ slots' = [slots EXCEPT ![work.slot] = work.new]
            /\ active' = IF work.latest THEN work.slot ELSE active
            /\ work' = NoWork
       ELSE work' = [work EXCEPT !.pc = "dropping"] /\ UNCHANGED <<slots, active>>
    /\ UNCHANGED <<server, checkout, trust, queued, restart, chain, sync, revoke, clear, stop>>

WorkDrops(s) ==
    /\ work.pc = "dropping" /\ s = work.new
    /\ Exits(s)
    /\ work' = NoWork
    /\ UNCHANGED <<checkout, trust, active, queued, restart, revoke, clear, stop>>

-----------------------------------------------------------------------------
(* releaseStandby(): a parked server was idle for long, or is too large. *)
Evict(slot) ==
    /\ Room
    /\ slots[slot] /= None /\ active /= slot
    /\ slots' = [slots EXCEPT ![slot] = None]
    /\ IF FixStandbyCloseChain
       THEN chain' = Append(chain, [Item EXCEPT !.close = {slots[slot]}]) /\ UNCHANGED sync
       ELSE sync' = sync \cup {slots[slot]} /\ UNCHANGED chain
    /\ UNCHANGED <<server, checkout, trust, active, queued, work, restart, revoke, clear, stop>>

-----------------------------------------------------------------------------
(* restartSession(): a request finds that the active server has crashed. It counts as running until
   it is closed. *)

RestartBegins(r) ==
    /\ restart[r].pc = "none"
    /\ active /= "none"
    /\ restart' = [restart EXCEPT ![r] =
                    [pc |-> "pausing", prev |-> slots[active], new |-> None, slot |-> active,
                     trusted |-> server[slots[active]].trusted, current |-> TRUE]]
    /\ UNCHANGED <<server, checkout, trust, slots, active, queued, work, chain, sync, revoke, clear, stop>>

(* Nobody waits for a restart that is over. *)
RestartIsOver(r) ==
    /\ restart' = [restart EXCEPT ![r] = NoRestart]
    /\ chain' = [n \in DOMAIN chain |-> [chain[n] EXCEPT !.restarts = @ \ {r}]]
    /\ revoke' = [revoke EXCEPT !.restarts = @ \ {r}]

RestartGoesOn(r) ==
    /\ restart[r].pc = "pausing"
    /\ IF restart[r].current
       THEN restart' = [restart EXCEPT ![r].pc = "starting"] /\ UNCHANGED <<chain, revoke>>
       ELSE RestartIsOver(r)
    /\ UNCHANGED <<server, checkout, trust, slots, active, queued, work, sync, clear, stop>>

RestartStarts(r, s) ==
    /\ restart[r].pc = "starting"
    /\ s \in Free
    /\ Starts(s, restart[r].slot, restart[r].trusted)
    /\ restart' = [restart EXCEPT ![r].pc = "started", ![r].new = s]
    /\ UNCHANGED <<checkout, trust, slots, active, queued, work, chain, sync, revoke, clear, stop>>

RestartFails(r) ==
    /\ restart[r].pc = "starting"
    /\ RestartIsOver(r)
    /\ UNCHANGED <<server, checkout, trust, slots, active, queued, work, sync, clear, stop>>

RestartEnds(r) ==
    /\ restart[r].pc = "started"
    /\ LET prev == restart[r].prev
           replaced == [slots EXCEPT ![restart[r].slot] = restart[r].new]
       IN IF restart[r].current
          THEN /\ slots' = replaced
               \* Another restart of the same server comes too late.
               /\ restart' = [q \in Restarts |->
                               IF q = r THEN NoRestart
                               ELSE IF restart[q].prev = prev THEN Overtaken[q] ELSE restart[q]]
               /\ chain' = Append([n \in DOMAIN chain |-> [chain[n] EXCEPT !.restarts = @ \ {r}]],
                                  [Item EXCEPT !.close = {prev}])
               /\ revoke' = [revoke EXCEPT !.restarts = @ \ {r}]
          ELSE IF FixRestartRecheck
          THEN restart' = [restart EXCEPT ![r].pc = "dropping"] /\ UNCHANGED <<slots, chain, revoke>>
          ELSE RestartIsOver(r) /\ slots' = replaced
    /\ UNCHANGED <<server, checkout, trust, active, queued, work, sync, clear, stop>>

RestartDrops(r, s) ==
    /\ restart[r].pc = "dropping" /\ s = restart[r].new
    /\ server' = [server EXCEPT ![s] = NoServer]
    /\ RestartIsOver(r)
    /\ UNCHANGED <<checkout, trust, slots, active, queued, work, sync, clear, stop>>

-----------------------------------------------------------------------------
(* stopEverything(): the slots are emptied, and the chain closes what was in them or was taken from
   them. *)

Stops(deletes) ==
    LET taken == IF work.mayPark THEN {work.old} \ {None} ELSE {}
    IN /\ active' = "none"
       /\ queued' = NotQueued
       /\ work' = [work EXCEPT !.latest = FALSE, !.mayPark = FALSE, !.took = FALSE]
       /\ restart' = Overtaken
       /\ slots' = [x \in Slots |-> None]
       /\ chain' = chain \o WaitsForWork \o
                    <<[prepare |-> FALSE, close |-> InSlots \cup taken, delete |-> deletes,
                       restarts |-> IF FixRestartTracking THEN RestartsUnderWay ELSE {}]>>

(* The registry is written; then the coordinator stops. *)
RevokeBegins ==
    /\ revoke.pc = "idle"
    /\ trust' = FALSE
    /\ revoke' = [revoke EXCEPT !.pc = "stop"]
    /\ UNCHANGED <<server, checkout, slots, active, queued, work, restart, chain, sync, clear, stop>>

(* stopWorkspaces(). If neither a slot nor the latest prepare has work of the project, the chain or
   a restart may still have some. *)
RevokeStops ==
    /\ revoke.pc = "stop" /\ Room
    /\ IF InSlots /= {} \/ queued.on \/ work.latest \/ (FixRevokeStopWorkspaces /\ work.mayPark /\ work.took)
       THEN /\ Stops(FALSE)
            /\ revoke' = [pc |-> "wait", ahead |-> Len(chain'), restarts |-> {}]
       ELSE /\ IF FixRevokeStopWorkspaces
               THEN /\ revoke' = [pc |-> "early", ahead |-> Len(chain), restarts |-> RestartsUnderWay]
                    /\ work' = [work EXCEPT !.mayPark = FALSE, !.took = FALSE]
               ELSE revoke' = [revoke EXCEPT !.pc = "idle"] /\ UNCHANGED work
            /\ UNCHANGED <<slots, active, queued, restart, chain>>
    /\ UNCHANGED <<server, checkout, trust, sync, clear, stop>>

RevokeLooksAgain ==
    /\ revoke.pc = "early" /\ revoke.ahead = 0 /\ revoke.restarts = {}
    /\ IF InSlots = {}
       THEN /\ revoke' = [revoke EXCEPT !.pc = "idle"]
            /\ UNCHANGED <<slots, active, queued, work, restart, chain>>
       ELSE /\ Stops(FALSE)
            /\ revoke' = [pc |-> "wait", ahead |-> Len(chain'), restarts |-> {}]
    /\ UNCHANGED <<server, checkout, trust, sync, clear, stop>>

RevokeReturns ==
    /\ revoke.pc = "wait" /\ revoke.ahead = 0
    /\ revoke' = [revoke EXCEPT !.pc = "idle"]
    /\ UNCHANGED <<server, checkout, trust, slots, active, queued, work, restart, chain, sync, clear, stop>>

Grant ==
    /\ ~trust /\ revoke.pc = "idle"
    /\ trust' = TRUE
    /\ UNCHANGED <<server, checkout, slots, active, queued, work, restart, chain, sync, revoke, clear, stop>>

(* clearCheckouts(), and stopAllWorkForCacheClear() with the app's maintenance around it *)
ClearBegins ==
    /\ clear.pc /= "wait" /\ Room
    /\ Stops(FixClearCheckoutsChain)
    /\ clear' = [pc |-> "wait", ahead |-> Len(chain'), alone |-> TRUE]
    /\ UNCHANGED <<server, checkout, trust, sync, revoke, stop>>

ClearReturns ==
    /\ clear.pc = "wait" /\ clear.ahead = 0
    /\ clear' = [clear EXCEPT !.pc = IF clear.alone THEN "returned" ELSE "idle", !.alone = FALSE]
    /\ checkout' = IF FixClearCheckoutsChain THEN checkout ELSE FALSE
    /\ UNCHANGED <<server, trust, slots, active, queued, work, restart, chain, sync, revoke, stop>>

(* shutdownAndWait(). The active server is closed before the call goes on. *)
ShutdownBegins ==
    /\ stop.pc /= "wait" /\ Room
    /\ sync' = sync \cup (IF active = "none" THEN {} ELSE {slots[active]})
    /\ Stops(TRUE)
    /\ stop' = [pc |-> "wait", ahead |-> Len(chain'), alone |-> TRUE]
    /\ UNCHANGED <<server, checkout, trust, revoke, clear>>

ShutdownReturns ==
    /\ stop.pc = "wait" /\ stop.ahead = 0
    /\ stop' = [stop EXCEPT !.pc = IF stop.alone THEN "returned" ELSE "idle", !.alone = FALSE]
    /\ UNCHANGED <<server, checkout, trust, slots, active, queued, work, restart, chain, sync, revoke, clear>>

-----------------------------------------------------------------------------
(* The chain *)

ChainCloses(s) ==
    /\ \/ s \in sync
       \/ chain /= <<>> /\ (chain[1].prepare => work.pc = "none") /\ s \in chain[1].close
    /\ Exits(s)
    /\ UNCHANGED <<checkout, trust, active, queued, work, restart, revoke, clear, stop>>

Less(n) == IF n = 0 THEN 0 ELSE n - 1

ItemEnds ==
    /\ chain /= <<>>
    /\ chain[1].prepare => work.pc = "none"
    /\ chain[1].close = {} /\ chain[1].restarts = {}
    /\ checkout' = (checkout /\ ~chain[1].delete)
    /\ chain' = Tail(chain)
    /\ queued' = [queued EXCEPT !.ahead = Less(@)]
    /\ revoke' = [revoke EXCEPT !.ahead = Less(@)]
    /\ clear' = [clear EXCEPT !.ahead = Less(@)]
    /\ stop' = [stop EXCEPT !.ahead = Less(@)]
    /\ UNCHANGED <<server, trust, slots, active, work, restart, sync>>

-----------------------------------------------------------------------------
(* Any free name will do: the model takes the first. *)
First == CHOOSE s \in Free : \A q \in Free : s <= q

Own ==
    \/ AskTrust \/ Take \/ MakesCheckout \/ Follows \/ WorkFails \/ WorkEnds
    \/ Free /= {} /\ WorkStarts(First)
    \/ \E s \in Servers : WorkCloses(s) \/ WorkDrops(s) \/ ChainCloses(s)
    \/ \E r \in Restarts :
        \/ RestartGoesOn(r) \/ RestartFails(r) \/ RestartEnds(r)
        \/ Free /= {} /\ RestartStarts(r, First)
        \/ \E s \in Servers : RestartDrops(r, s)
    \/ RevokeStops \/ RevokeLooksAgain \/ RevokeReturns \/ ClearReturns \/ ShutdownReturns
    \/ ItemEnds

Next ==
    \/ Invalidate
    \/ \E x \in Slots : Prepare(x) \/ Evict(x)
    \/ \E r \in Restarts : RestartBegins(r)
    \/ RevokeBegins \/ Grant \/ ClearBegins \/ ShutdownBegins
    \/ Own

Spec == Init /\ [][Next]_vars /\ WF_vars(Own)

-----------------------------------------------------------------------------
(* INV 1: once a revoke has returned, no trusted server runs until trust is granted again *)
NoTrustedServerAfterRevoke ==
    ~trust /\ revoke.pc = "idle" => \A s \in Servers : ~server[s].trusted

(* INV 2: the checkout directory is never deleted under a server that reads it *)
NoReaderOnDeletedCheckout ==
    \A s \in Servers : server[s].run /\ server[s].slot = "checkout" => checkout

(* INV 3: once a clear or a shutdown has returned, nothing is left, unless the window prepared again *)
NothingLeftAfterClear == clear.pc = "returned" => ~checkout
NothingLeftAfterShutdown ==
    stop.pc = "returned" => ~checkout /\ \A s \in Servers : ~server[s].run

(* INV 4: every server that runs has one place in the books, so somebody will close it *)
Places(s) ==
    {<<"slot", x>> : x \in {x \in Slots : slots[x] = s}}
    \cup {<<"work", s>> : x \in {x \in {1} : s \in {work.old, work.new} \cup work.retired}}
    \cup {<<"restart", r>> : r \in {r \in Restarts : restart[r].new = s}}
    \cup {<<"chain", s>> : n \in {n \in DOMAIN chain : s \in chain[n].close}}
    \cup {<<"chain", s>> : x \in {x \in {1} : s \in sync}}
NoOrphan == \A s \in Servers : server[s].run => Places(s) /= {}

(* INV 5: requests go to a server that runs *)
ActiveServerRuns == active /= "none" => slots[active] /= None /\ server[slots[active]].run

(* INV 6: a prepare starts its server only after the one before it has ended *)
OnePrepareBuilds == queued.on /\ queued.ahead = 0 => work.pc = "none"

(* INV 7: no waits in a circle. Without the user every step brings some work nearer to its end, so
   all of it ends if there is always a next step. *)
Settled ==
    /\ ~queued.on /\ work.pc = "none" /\ chain = <<>> /\ sync = {} /\ RestartsUnderWay = {}
    /\ revoke.pc = "idle" /\ clear.pc /= "wait" /\ stop.pc /= "wait"
NothingHangs == Settled \/ ENABLED Own

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanRevokeWhileAServerStarts == revoke.pc = "wait" /\ work.pc = "building" /\ work.trusted
CanRevokeAnOvertakenPrepare == revoke.pc = "early" /\ work.pc = "built" /\ work.trusted
CanRevokeDuringARestart == revoke.pc = "wait" /\ \E r \in Restarts : restart[r].pc = "started" /\ restart[r].trusted
CanParkAnOvertakenPrepare == work.pc = "built" /\ work.mayPark /\ ~work.latest
CanFollowAnotherVersion == work.pc = "built" /\ work.new = work.old
CanClearDuringAPrepare == clear.pc = "wait" /\ work.pc = "building" /\ work.slot = "checkout"
CanPrepareDuringAShutdown == stop.pc = "wait" /\ queued.on
CanServeBothVersions == \A x \in Slots : slots[x] /= None
CanWorkAfterRevoke == ~trust /\ revoke.pc = "idle" /\ active /= "none"

=============================================================================
