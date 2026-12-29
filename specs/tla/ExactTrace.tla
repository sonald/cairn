------------------------------ MODULE ExactTrace ------------------------------
(*
 * Checks recorded runs of the real ExactCoordinator against ExactCoordinator.tla.
 *
 * ExactTraceTests.swift has one coordinator over a real checkout store and trust file. A user
 * prepares, revokes trust, clears, shuts down and asks crashed servers, at random and often at
 * the same time. The test writes down each of these, when a server starts and exits, and what the
 * coordinator has. scripts/check-traces.py turns the runs into ExactTraceData.tla and runs TLC,
 * which looks for a behaviour of the model with the same events. How far a prepare, a restart or
 * the chain got in between was not recorded; TLC tries every order. If none fits, the code did
 * something the model does not allow: one of the two is wrong.
 *)
EXTENDS ExactCoordinator, TLC

(* Traces: Seq of Seq of
     [ev |-> "prepare", slot], [ev |-> "invalidate"]
     [ev |-> "evict"], [ev |-> "evicted"]   all parked servers are evicted; done
     [ev |-> "call", id, op, r]             "revoke", "grant", "clear", "shutdown" or "ask" is
                                            called. An "ask" may start one restart, named r
     [ev |-> "ret", id, op, r]              that has returned
     [ev |-> "start", id, slot, trusted], [ev |-> "exit", id]
                                            a server starts, and has exited. The script names the
                                            servers as the model does
     [ev |-> "show", active, slots, checkout, suspended]
                                            what the coordinator has, and whether the checkout
                                            directory exists
     [ev |-> "idle", ...]                   the same, and nothing is under way
     [ev |-> "from", active, slots, checkout, suspended, servers, trust]
                                            comes first, if at all: the trace starts here, where
                                            nothing is under way. `servers` is [id, slot, trusted]
                                            of those that run *)
INSTANCE ExactTraceData

VARIABLES
    t,      \* which trace
    i,      \* its next event
    calls   \* [id of a call that has not returned -> "called" or "done": it had its effect]

traceVars == <<t, i, calls>>

More == i <= Len(Traces[t])
Event == Traces[t][i]
Is(ev) == More /\ Event.ev = ev /\ i' = i + 1
Set(seq) == {seq[n] : n \in DOMAIN seq}
Later(how) == calls' = [c \in DOMAIN calls \cup {Event.id} |-> IF c = Event.id THEN how ELSE calls[c]]

-----------------------------------------------------------------------------
(* What was recorded *)

Changes ==
    /\ \/ Is("prepare") /\ Prepare(Event.slot)
       \/ Is("invalidate") /\ Invalidate
    /\ UNCHANGED <<t, calls>>

(* A clear and a shutdown do their first part at once. *)
Calls ==
    /\ Is("call")
    /\ CASE Event.op = "clear" -> ClearBegins /\ Later("done")
         [] Event.op = "shutdown" -> ShutdownBegins /\ Later("done")
         [] OTHER -> UNCHANGED vars /\ Later("called")
    /\ UNCHANGED t

Returns ==
    /\ Is("ret")
    /\ CASE Event.op = "clear" -> ClearReturns
         [] Event.op = "shutdown" -> ShutdownReturns
         [] Event.op = "revoke" -> /\ calls[Event.id] = "done"
                                   /\ RevokeReturns \/ (InSlots = {} /\ RevokeLooksAgain)
         [] Event.op = "grant" -> calls[Event.id] = "done" /\ UNCHANGED vars
         [] OTHER -> restart[Event.r].pc = "none" /\ UNCHANGED vars
    /\ calls' = [c \in DOMAIN calls \ {Event.id} |-> calls[c]]
    /\ UNCHANGED t

ServerStarts ==
    /\ Is("start")
    /\ Event.id \in Free
    /\ \/ WorkStarts(Event.id)
       \/ \E r \in Restarts : RestartStarts(r, Event.id)
    /\ server'[Event.id] = [run |-> TRUE, slot |-> Event.slot, trusted |-> Event.trusted]
    /\ UNCHANGED <<t, calls>>

ServerExits ==
    /\ Is("exit")
    /\ Event.id \in Servers /\ server[Event.id].run
    /\ \/ WorkCloses(Event.id) \/ WorkDrops(Event.id) \/ ChainCloses(Event.id)
       \/ \E r \in Restarts : RestartDrops(r, Event.id)
    /\ UNCHANGED <<t, calls>>

Shows ==
    /\ \/ Is("show")
       \/ Is("idle") /\ Settled /\ DOMAIN calls = {}
    /\ Event.active = IF active = "none" THEN None ELSE slots[active]
    /\ Set(Event.slots) = {x \in Slots : slots[x] /= None}
    /\ Event.checkout = checkout
    /\ Event.suspended = Suspended
    /\ UNCHANGED <<vars, t, calls>>

(* The chain may close an evicted server before the eviction is written down as done. *)
Evicting ==
    \E n \in 1..(i - 1) :
        Traces[t][n].ev = "evict" /\ \A m \in (n + 1)..(i - 1) : Traces[t][m].ev /= "evicted"
Evicted ==
    \/ Is("evict") /\ UNCHANGED <<vars, t, calls>>
    \/ /\ Is("evicted") /\ \A x \in Slots : slots[x] /= None => active = x
       /\ UNCHANGED <<vars, t, calls>>

-----------------------------------------------------------------------------
(* What happened in between *)

(* The calls that have not had their effect *)
Waiting == {n \in 1..(i - 1) : Traces[t][n].ev = "call" /\ Traces[t][n].id \in DOMAIN calls
                               /\ calls[Traces[t][n].id] = "called"}

Effects ==
    \E n \in Waiting :
        LET call == Traces[t][n] IN
        /\ CASE call.op = "revoke" -> RevokeBegins
             [] call.op = "grant" -> Grant \/ (trust /\ UNCHANGED vars)
             [] call.op = "ask" -> RestartBegins(call.r)
        /\ calls' = [calls EXCEPT ![call.id] = "done"]

Goes ==
    \/ AskTrust \/ Take \/ MakesCheckout \/ Follows \/ WorkFails \/ WorkEnds
    \/ \E r \in Restarts : RestartGoesOn(r) \/ RestartFails(r) \/ RestartEnds(r)
    \/ RevokeStops \/ (InSlots /= {} /\ RevokeLooksAgain)
    \/ ItemEnds
    \/ (\E x \in Slots : Evict(x)) /\ Evicting

Proceeds ==
    /\ \/ Effects
       \/ Goes /\ UNCHANGED calls
    /\ UNCHANGED <<t, i>>

-----------------------------------------------------------------------------

StartsFrom(e) ==
    LET runs == Set(e.servers)
        Has(s) == \E x \in runs : x.id = s
        Of(s) == CHOOSE x \in runs : x.id = s
    IN /\ i = 2
       /\ server = [s \in Servers |-> IF Has(s) THEN [run |-> TRUE, slot |-> Of(s).slot, trusted |-> Of(s).trusted]
                                      ELSE NoServer]
       /\ slots = [x \in Slots |-> IF \E s \in runs : s.slot = x THEN (CHOOSE s \in runs : s.slot = x).id ELSE None]
       /\ active = IF e.active = None THEN "none" ELSE Of(e.active).slot
       /\ checkout = e.checkout
       /\ trust = e.trust
       /\ queued = NotQueued /\ work = NoWork
       /\ restart = [r \in Restarts |-> NoRestart]
       /\ chain = <<>> /\ sync = {}
       /\ revoke = [pc |-> "idle", ahead |-> 0, restarts |-> {}]
       /\ clear = [pc |-> "idle", ahead |-> 0, alone |-> FALSE]
       /\ stop = [pc |-> "idle", ahead |-> 0, alone |-> FALSE]

TraceInit ==
    /\ t \in 1..Len(Traces)
    /\ calls = <<>>
    /\ IF Traces[t][1].ev = "from" THEN StartsFrom(Traces[t][1]) ELSE i = 1 /\ Init

TraceNext ==
    More /\ (Changes \/ Calls \/ Returns \/ ServerStarts \/ ServerExits \/ Shows \/ Evicted \/ Proceeds)

TraceSpec == TraceInit /\ [][TraceNext]_<<vars, traceVars>>

(* Tells the script how far each trace got; needs a single worker. *)
ASSUME \A n \in 1..Len(Traces) : TLCSet(n, 0)
Progress == i > TLCGet(t) => TLCSet(t, i) /\ PrintT(<<"reached", t, i>>)

=============================================================================
