---------------------------- MODULE CheckoutTrace ----------------------------
(*
 * Checks recorded runs of the real CheckoutRoot and CheckoutStore (CheckoutRoot.swift) against
 * CheckoutStore.tla.
 *
 * CheckoutTraceTests.swift calls two stores over one parent at random, up to three calls at a
 * time, and writes down each call and what it returned. Whenever no call is under way it also
 * writes down what is on disk and in the stores: nearly every variable of the model.
 * scripts/check-traces.py turns the runs into CheckoutTraceData.tla and runs TLC, which looks for
 * a behaviour of the model with the same calls and results. When a call took effect between its
 * start and its return was not recorded; TLC tries every order. If none fits, the code did
 * something the model does not allow: one of the two is wrong.
 *)
EXTENDS CheckoutStore, Sequences, TLC

(* Traces: Seq of Seq of
     [ev |-> "call", id, p, op, ..., how]  a call starts; `how` is what it will return, with
                                           `root` the call that made the root used or returned,
                                           and `dirs` the directories it will name
     [ev |-> "ret", id]                    it returns
     [ev |-> "crash", p]                   the process loses everything it has in memory
     [ev |-> "drop", p, d, root]           the last reference to a root goes away
     [ev |-> "freeze", d], [ev |-> "thaw", d]
                                           from now on part of d cannot be changed, or can again
     [ev |-> "show", ...]                  what is there; no call is under way *)
INSTANCE CheckoutTraceData

VARIABLES
    t,       \* which trace
    i,       \* its next event
    open,    \* [id of a call that has not returned -> "called", "busy" or "done"]
    live,    \* [Dirs -> the call that made the live root, 0 for none]
    source,  \* [Dirs -> the repository of that root]
    frozen,  \* directories that cannot be deleted
    hampered \* directories that were frozen since they were claimed: leftovers may be in the way

traceVars == <<t, i, open, live, source, frozen, hampered>>

More == i <= Len(Traces[t])
Event == Traces[t][i]
Is(ev) == More /\ Event.ev = ev /\ i' = i + 1

Quiet == UNCHANGED <<t, i, live, source, frozen, hampered>>

Calls ==
    /\ Is("call")
    /\ open' = [id \in DOMAIN open \cup {i} |-> IF id = i THEN "called" ELSE open[id]]
    /\ UNCHANGED <<vars, t, live, source, frozen, hampered>>

(* Calls are known by the position of their "call" event. *)
Returns ==
    /\ Is("ret")
    /\ \E c \in DOMAIN open :
        /\ Traces[t][c].id = Event.id
        /\ open[c] = "done"
        /\ open' = [id \in DOMAIN open \ {c} |-> open[id]]
    /\ UNCHANGED <<vars, t, live, source, frozen, hampered>>

-----------------------------------------------------------------------------
(* Steps of a call. A call that takes the management lock is "busy" until it gives it back. *)

Goes(c, from, to) == open[c] = from /\ open' = [open EXCEPT ![c] = to]
AtOnce(c) == Goes(c, "called", "done")
Enters(c) == Goes(c, "called", "busy")
Leaves(c) == Goes(c, "busy", "done")

StoreIsFree(p) == busy[p].op \notin StoreOps
NobodyDeletes == \A p \in Procs : busy[p] = Idle
HasLease(e) == owner[e.d] = e.p /\ live[e.d] = e.root
Held == {d \in Dirs : exists[d] /\ owner[d] /= "none"}
(* A failed deletion stops where it fails, before or after the other directories. *)
Leaving(e, left) == IF e.how = "failed" THEN left \cap frozen /= {} ELSE left = {}

Claims(c, e) ==
    \/ /\ e.how = "maintenance" /\ AtOnce(c)
       /\ StoreIsFree(e.p) /\ depth[e.p] > 0
       /\ UNCHANGED vars /\ Quiet
    \/ /\ e.how = "same" /\ AtOnce(c)
       /\ StoreIsFree(e.p) /\ depth[e.p] = 0
       /\ StoreRootOf(e.p, e.d) /\ HasLease(e) /\ source[e.d] = e.src
       /\ UNCHANGED vars /\ Quiet
    \/ /\ e.how = "inUse" /\ AtOnce(c)
       /\ StoreIsFree(e.p) /\ e.dirs = <<e.d>>
       /\ ClaimRefused(e.p, e.d) /\ Quiet
    \/ /\ e.how \in {"new", "failed"} /\ Enters(c)
       /\ StoreRootOf(e.p, e.d) => source[e.d] /= e.src
       /\ ClaimBegins(e.p, e.d) /\ Quiet
    \* The root for another repository could not be deleted.
    \/ /\ e.how = "failed" /\ Leaves(c)
       /\ e.d \in frozen
       /\ ClaimFails(e.p, e.d) /\ exists'[e.d] /\ Quiet

ClaimsDirectly(c, e) ==
    \/ /\ e.how = "inUse" /\ AtOnce(c)
       /\ NobodyDeletes /\ owner[e.d] /= "none" /\ e.dirs = <<e.d>>
       /\ UNCHANGED vars /\ Quiet
    \/ /\ e.how \in {"new", "failed"} /\ Enters(c)
       /\ DirectClaimBegins(e.p, e.d) /\ Quiet
    \/ /\ e.how = "failed" /\ Leaves(c)
       /\ e.d \in frozen
       /\ ClaimFails(e.p, e.d) /\ exists'[e.d] /\ Quiet

GetsRoot(c, e) ==
    /\ e.how = "new" /\ Leaves(c)
    /\ ClaimEnds(e.p, e.d)
    /\ live' = [live EXCEPT ![e.d] = e.root]
    /\ source' = [source EXCEPT ![e.d] = IF e.op = "claim" THEN e.src ELSE "A"]
    /\ frozen' = frozen \ {e.d}
    /\ hampered' = hampered \ {e.d}
    /\ UNCHANGED <<t, i>>

ChecksOut(c, e) ==
    /\ AtOnce(c) /\ Quiet
    /\ \/ /\ e.how = "ok" /\ HasLease(e)
          /\ \E blocked \in {FALSE, e.d \in hampered} : Checkout(e.p, e.d, e.tracks, e.links, blocked)
       \/ e.how = "failed" /\ HasLease(e) /\ e.d \in frozen /\ CheckoutFails(e.p, e.d)
       \/ e.how = "stale" /\ ~HasLease(e) /\ UNCHANGED vars

Removes(c, e) ==
    \/ /\ e.how = "ok" /\ ~HasLease(e) /\ AtOnce(c)
       /\ UNCHANGED vars /\ Quiet
    \/ HasLease(e) /\ Enters(c) /\ RemoveBegins(e.p, e.d) /\ Quiet
    \/ Leaves(c) /\ (\E left \in SUBSET Dirs : Leaving(e, left) /\ RemoveEnds(e.p, left)) /\ Quiet

Releases(c, e) ==
    \/ /\ e.how = "ok" /\ AtOnce(c) /\ StoreIsFree(e.p)
       /\ ReleaseForgets(e.p, e.d) \/ (e.d \notin entries[e.p] /\ UNCHANGED vars)
       /\ Quiet
    \/ Enters(c) /\ ReleaseBegins(e.p, e.d) /\ Quiet
    \/ Leaves(c) /\ (\E left \in SUBSET Dirs : Leaving(e, left) /\ RemoveEnds(e.p, left)) /\ Quiet

Sweeps(c, e) ==
    \* It does not wait for a lock that another call has.
    \/ DOMAIN open /= {c} /\ AtOnce(c) /\ UNCHANGED vars /\ Quiet
    \/ Enters(c) /\ SweepBegins(e.p) /\ Quiet
    \/ Leaves(c) /\ (\E left \in SUBSET frozen : CleanupEnds(e.p, left)) /\ Quiet

Clears(c, e) ==
    \/ /\ e.how = "inUse" /\ AtOnce(c)
       /\ StoreIsFree(e.p) /\ NobodyDeletes
       /\ Held /= {} /\ {e.dirs[n] : n \in DOMAIN e.dirs} = Held
       /\ UNCHANGED vars /\ Quiet
    \/ e.how /= "inUse" /\ Enters(c) /\ ClearBegins(e.p) /\ Quiet
    \/ Leaves(c) /\ (\E left \in SUBSET Dirs : Leaving(e, left) /\ CleanupEnds(e.p, left)) /\ Quiet

Maintains(c, e) ==
    /\ AtOnce(c) /\ Quiet
    /\ \/ e.op = "begin" /\ BeginMaintenance(e.p)
       \/ e.op = "end" /\ EndMaintenance(e.p)
       \/ e.op = "end" /\ depth[e.p] = 0 /\ StoreIsFree(e.p) /\ UNCHANGED vars

ListsLive(c, e) ==
    /\ AtOnce(c) /\ Quiet
    /\ StoreIsFree(e.p)
    /\ {e.dirs[n] : n \in DOMAIN e.dirs} = Live(e.p)
    /\ UNCHANGED vars

Proceeds ==
    \E c \in DOMAIN open :
        LET e == Traces[t][c]
        IN  \/ e.op = "claim" /\ Claims(c, e)
            \/ e.op = "claimDirect" /\ ClaimsDirectly(c, e)
            \/ e.op \in {"claim", "claimDirect"} /\ GetsRoot(c, e)
            \/ e.op = "checkout" /\ ChecksOut(c, e)
            \/ e.op = "remove" /\ Removes(c, e)
            \/ e.op = "release" /\ Releases(c, e)
            \/ e.op = "sweep" /\ Sweeps(c, e)
            \/ e.op = "clear" /\ Clears(c, e)
            \/ e.op \in {"begin", "end"} /\ Maintains(c, e)
            \/ e.op = "live" /\ ListsLive(c, e)

-----------------------------------------------------------------------------

Crashes == Is("crash") /\ Crash(Event.p) /\ UNCHANGED <<t, open, live, source, frozen, hampered>>

Drops ==
    /\ Is("drop")
    /\ IF HasLease(Event) THEN Drop(Event.p, Event.d) ELSE UNCHANGED vars
    /\ UNCHANGED <<t, open, live, source, frozen, hampered>>

Freezes ==
    /\ \/ Is("freeze") /\ frozen' = frozen \cup {Event.d} /\ hampered' = hampered \cup {Event.d}
       \/ Is("thaw") /\ frozen' = frozen \ {Event.d} /\ UNCHANGED hampered
    /\ UNCHANGED <<vars, t, open, live, source>>

SetOf(seq) == {seq[n] : n \in DOMAIN seq}

Shows ==
    /\ Is("show")
    /\ DOMAIN open = {}
    /\ SetOf(Event.exists) = {d \in Dirs : exists[d]}
    /\ SetOf(Event.held) = {d \in Dirs : owner[d] /= "none"}
    /\ SetOf(Event.linked) = {d \in Dirs : link[d]}
    /\ \A d \in Dirs : owner[d] /= "none" => known[d] = (live[d] \in SetOf(Event.known))
    /\ SetOf(Event.maintained) = {p \in Procs : depth[p] > 0}
    /\ Event.intact = ~corrupted
    /\ UNCHANGED <<vars, t, open, live, source, frozen, hampered>>

TraceInit ==
    /\ t \in 1..Len(Traces)
    /\ i = 1
    /\ open = <<>>
    /\ live = [d \in Dirs |-> 0]
    /\ source = [d \in Dirs |-> "A"]
    /\ frozen = {}
    /\ hampered = {}
    /\ Init

TraceNext == (More /\ (Calls \/ Returns \/ Crashes \/ Drops \/ Freezes \/ Shows)) \/ Proceeds

TraceSpec == TraceInit /\ [][TraceNext]_<<vars, traceVars>>

(* Tells the script how far each trace got; needs a single worker. *)
ASSUME \A n \in 1..Len(Traces) : TLCSet(n, 0)
Progress == i > TLCGet(t) => TLCSet(t, i) /\ PrintT(<<"reached", t, i>>)

=============================================================================
