------------------------------ MODULE TrustTrace ------------------------------
(*
 * Checks recorded runs of the real TrustRegistry, SharedTrust and ExactCoordinator against
 * TrustRevocation.tla.
 *
 * TrustTraceTests.swift has two processes over one trust file, each with a window that opens and
 * closes repository A, switches its version and changes trust, at random and often at the same
 * time. It writes down when a change was asked for and returned, and when each trusted server
 * started and exited. Whenever nothing is under way it also writes down the file and what each
 * window shows. scripts/check-traces.py turns the runs into TrustTraceData.tla and runs TLC,
 * which looks for a behaviour of the model with the same events. What the registry and the
 * windows did in between was not recorded; TLC tries every order. If none fits, the code did
 * something the model does not allow: one of the two is wrong.
 *)
EXTENDS TrustRevocation, Sequences, Naturals, TLC

(* Traces: Seq of Seq of
     [ev |-> "call", id, p, op, repo]       the user asks for a "grant" or a "revoke"
     [ev |-> "ret", id]                     that has returned
     [ev |-> "open", p], [ev |-> "close", p], [ev |-> "closed", p]
                                            the window opens, starts to close, and is gone
     [ev |-> "start", id, p], [ev |-> "exit", id, p]
                                            a trusted server starts, and has exited
     [ev |-> "show", file, life, mode]      what is there; nothing is under way. `mode` is what
                                            the window's server runs as, "none" without one
     [ev |-> "from", file, life, mode, live]
                                            comes first, if at all: the trace starts here, and not
                                            where the model does. `live` is the servers that run *)
INSTANCE TrustTraceData

VARIABLES
    t,      \* which trace
    i,      \* its next event
    calls,  \* [position of a "call" that has not returned -> "called", "busy" or "done"]
    live,   \* [Procs -> the trusted servers that run]
    mode    \* [Procs -> what the window's server runs as, "none" until the prepare has ended]

traceVars == <<t, i, calls, live, mode>>

More == i <= Len(Traces[t])
Event == Traces[t][i]
Is(ev) == More /\ Event.ev = ev /\ i' = i + 1
Set(seq) == {seq[n] : n \in DOMAIN seq}
Show(p, value) == mode' = [mode EXCEPT ![p] = value]

-----------------------------------------------------------------------------
(* What was recorded *)

Calls ==
    /\ Is("call")
    /\ calls' = [c \in DOMAIN calls \cup {i} |-> IF c = i THEN "called" ELSE calls[c]]
    /\ UNCHANGED <<vars, t, live, mode>>

Returns ==
    /\ Is("ret")
    /\ \E c \in DOMAIN calls :
        /\ Traces[t][c].id = Event.id
        /\ calls[c] = "done"
        /\ calls' = [d \in DOMAIN calls \ {c} |-> calls[d]]
    /\ UNCHANGED <<vars, t, live, mode>>

Windows ==
    /\ \/ Is("open") /\ OpenWindow(Event.p)
       \/ Is("close") /\ CloseWindow(Event.p)
       \/ Is("closed") /\ WindowCloses(Event.p)
    /\ Show(Event.p, "none")
    /\ UNCHANGED <<t, calls, live>>

(* Only a prepare that was trusted starts one, perhaps after its window was stopped. *)
Starts ==
    /\ Is("start")
    /\ Trusts(Event.p) \/ win[Event.p].dying
    /\ live' = [live EXCEPT ![Event.p] = @ \cup {Event.id}]
    /\ UNCHANGED <<vars, t, calls, mode>>

Exits ==
    /\ Is("exit")
    /\ live' = [live EXCEPT ![Event.p] = @ \ {Event.id}]
    /\ UNCHANGED <<vars, t, calls, mode>>

Shows ==
    /\ Is("show")
    /\ DOMAIN calls = {}
    /\ Set(Event.file) = disk
    /\ \A p \in Procs :
        /\ rev[p] = "idle" /\ ~notice[p]
        /\ win[p].prep = "none" /\ ~win[p].dying
        /\ win[p].life = Event.life[p]
        /\ mode[p] = Event.mode[p]
        /\ (mode[p] = "none") = (win[p].life = "closed")
        /\ win[p].held = (mode[p] = "trusted")
        /\ win[p].held = (live[p] /= {})
    /\ UNCHANGED <<vars, t, calls, live, mode>>

-----------------------------------------------------------------------------
(* What happened in between *)

Goes(c, from, to) == calls[c] = from /\ calls' = [calls EXCEPT ![c] = to]
Quiet == UNCHANGED <<t, i, live>>

Changes(c, e) ==
    /\ \/ Goes(c, "called", "busy") /\ UserChange(e.p, e.op, e.repo)
       \/ Goes(c, "busy", "done") /\ <<op[e.p].kind, op[e.p].repo>> = <<e.op, e.repo>> /\ WriteChange(e.p)
    /\ UNCHANGED mode /\ Quiet

Revokes(c, e) ==
    /\ \/ Goes(c, "called", "busy") /\ RevokeStart(e.p) /\ UNCHANGED mode
       \/ /\ calls[c] = "busy" /\ UNCHANGED <<calls, mode>>
          /\ RevokeWrite(e.p) \/ (<<op[e.p].kind, op[e.p].repo>> = <<"revoke", "A">> /\ WriteChange(e.p))
       \/ /\ RevokeStops(e.p) /\ Show(e.p, "none")
          /\ Goes(c, "busy", IF rev'[e.p] = "idle" THEN "done" ELSE "busy")
       \/ Goes(c, "busy", "done") /\ Finish(e.p) /\ UNCHANGED mode
    /\ Quiet

(* The model does not count servers: one that exits leaves others only if the window has them. *)
Servers(p) ==
    /\ \/ ReplacePrepare(p) /\ Show(p, "none")
       \/ QueryTrust(p) /\ Show(p, "none")
       \/ StartServer(p) /\ UNCHANGED mode
       \/ ServerReady(p) /\ Show(p, IF win[p].ans THEN "trusted" ELSE "safe")
       \/ RetireServer(p) /\ UNCHANGED mode
       \/ ServerExits(p) /\ (live[p] = {} \/ Trusts(p)) /\ UNCHANGED mode
    /\ UNCHANGED calls /\ Quiet

IsRevoke(e) == e.op = "revoke" /\ e.repo = "A"

FollowsFile(p) ==
    /\ \/ ApplyTrustFile(p) /\ Show(p, IF rev'[p] = "idle" THEN mode[p] ELSE "none")
       \/ /\ ~\E c \in DOMAIN calls : calls[c] = "busy" /\ Traces[t][c].p = p /\ IsRevoke(Traces[t][c])
          /\ Finish(p) /\ UNCHANGED mode
    /\ UNCHANGED calls /\ Quiet

Proceeds ==
    \/ \E c \in DOMAIN calls :
        LET e == Traces[t][c] IN IF IsRevoke(e) THEN Revokes(c, e) ELSE Changes(c, e)
    \/ \E p \in Procs : Servers(p) \/ FollowsFile(p)

-----------------------------------------------------------------------------

StartsFrom(e) ==
    /\ i = 2
    /\ live = [p \in Procs |-> Set(e.live[p])]
    /\ mode = [p \in Procs |-> e.mode[p]]
    /\ disk = Set(e.file)
    /\ intent = disk
    /\ mem = [p \in Procs |-> disk]
    /\ seen = [p \in Procs |-> disk]
    /\ op = [p \in Procs |-> NoOp]
    /\ win = [p \in Procs |-> [NoWindow EXCEPT !.life = e.life[p], !.held = (e.mode[p] = "trusted")]]
    /\ rev = [p \in Procs |-> "idle"]
    /\ notice = [p \in Procs |-> FALSE]
    /\ settled = [p \in Procs |-> FALSE]
    /\ staleTrust = FALSE

TraceInit ==
    /\ t \in 1..Len(Traces)
    /\ calls = <<>>
    /\ IF Traces[t][1].ev = "from" THEN StartsFrom(Traces[t][1])
       ELSE /\ i = 1
            /\ live = [p \in Procs |-> {}]
            /\ mode = [p \in Procs |-> "none"]
            /\ Init

TraceNext == More /\ (Calls \/ Returns \/ Windows \/ Starts \/ Exits \/ Shows \/ Proceeds)

TraceSpec == TraceInit /\ [][TraceNext]_<<vars, traceVars>>

(* Tells the script how far each trace got; needs a single worker. *)
ASSUME \A n \in 1..Len(Traces) : TLCSet(n, 0)
Progress == i > TLCGet(t) => TLCSet(t, i) /\ PrintT(<<"reached", t, i>>)

=============================================================================
