----------------------------- MODULE AIRunTrace -----------------------------
(*
 * Checks recorded runs of the real AIRun.swift and cairn-ai against AIRunProtocol.tla.
 *
 * The Swift tests write down what they can see from outside, in the order it happened:
 *   - each line Cairn sends to the helper, just before it goes out,
 *   - each line that ends a round, when it reaches Cairn, and
 *   - each request that reaches the model provider, with the kinds of its messages.
 * scripts/check-ai-traces.py turns them into AIRunTraceData.tla and runs TLC, which looks for a
 * behaviour of the model with exactly these events. What was not recorded (what the helper did
 * with its history, when Cairn handled an event) TLC may fill in as it likes. If it finds no
 * such behaviour, the code did something the model does not allow: one of the two is wrong.
 *
 * A trace is all that one AIRun did, or, where several share a helper, one conversation. A
 * conversation may not be its run's first, so the round it starts from is open.
 *)
EXTENDS AIRunProtocol, TLC

(* AskMayFail: Seq of BOOLEAN: whether an ask of that recording could not get its settings. Nothing
   else shows such an ask, and allowing it everywhere would excuse any gap in the round numbers.
   Traces: Seq of Seq of
     [ev |-> "send", type, r]    r is the round of the line, 0 for cancel and close
     [ev |-> "recv", type, r]
     [ev |-> "request", kinds]   the history of the request, without the system prompt *)
INSTANCE AIRunTraceData

VARIABLES
    t,          \* which trace
    i,          \* its next event
    emitted,    \* Seq of [type, r]: everything the helper wrote so far
    arrived,    \* how many of those reached Cairn
    requested   \* histories the helper may have sent to the provider

traceVars == <<t, i, emitted, arrived, requested>>

More == i <= Len(Traces[t])
Event == Traces[t][i]

(* The rest of a trace says how far a step can go and still fit it. Looking ahead leaves out
   only behaviours that would get stuck later, and there are very many of those. *)

(* What reached Cairn, in order: the first lines the helper writes have to be these *)
Received == [n \in 1..Len(Traces) |-> SelectSeq(Traces[n], LAMBDA e : e.ev = "recv")]

(* Rounds only go up, so before event m Cairn is not past the next round it sends. Once it has
   sent the last one, 2 more for each line after it are enough: an ask and its cancel. *)
RoundLimit ==
    [n \in 1..Len(Traces) |-> [m \in 1..Len(Traces[n]) + 1 |->
        LET trace == Traces[n]
            numbered == {k \in 1..Len(trace) : trace[k].ev = "send" /\ trace[k].r /= 0}
            ahead == {k \in numbered : k >= m}
            next == CHOOSE k \in ahead : \A other \in ahead : k <= other
            last == CHOOSE k \in numbered : \A other \in numbered : other <= k
        IN IF ahead /= {} THEN trace[next].r
           ELSE IF numbered /= {} THEN trace[last].r + 2 * (m - last)
           ELSE 2 * m]]

Kinds(h) == [n \in 1..Len(h) |-> h[n].kind]

(* The line a Swift step sent has to be the next event *)
IsSent(message) ==
    /\ More
    /\ Event.ev = "send"
    /\ Event.type = message.type
    /\ Event.r = IF message.type = "tool_results" THEN message.nextR ELSE message.r
    /\ i' = i + 1

SwiftStep ==
    /\ \/ SwiftAsk
       \/ SwiftSendAsk
       \/ AskMayFail[t] /\ SwiftAskFails
       \/ SwiftCancel
       \/ SwiftClose
       \/ SwiftSendToolResults
       \/ SwiftAcceptTerminal
       \/ Len(emitted) - Len(toSwift) < arrived /\ SwiftRecvEvent
    /\ IF Len(toRust') > Len(toRust) THEN IsSent(toRust'[Len(toRust')]) ELSE UNCHANGED i
    /\ swiftRound' <= RoundLimit[t][i']
    /\ UNCHANGED <<t, emitted, arrived, requested>>

(* A round that is sent again sends the same history, and an aborted one that is no longer
   tracked does nothing that shows: neither step of the model is needed here. *)
RustStep ==
    /\ \/ RustHandleRequest
       \/ \E r \in activeRounds :
            \/ \E recorded, cutOff \in BOOLEAN : RustRoundText(r, recorded, cutOff)
            \/ \E term \in BOOLEAN : RustRoundToolCalls(r, term)
            \/ RustRoundError(r, FALSE)
    /\ emitted' = IF Len(toSwift') > Len(toSwift)
                  THEN LET line == toSwift'[Len(toSwift')]
                       IN Append(emitted, [type |-> line.type, r |-> line.r])
                  ELSE emitted
    /\ Len(emitted') \in 1..Len(Received[t]) =>
        LET line == emitted'[Len(emitted')] IN
            /\ line.type = Received[t][Len(emitted')].type
            /\ line.r = Received[t][Len(emitted')].r
    /\ requested' = IF trackedRound' \notin {0, trackedRound}
                    THEN requested \cup {Kinds(history')} ELSE requested
    /\ UNCHANGED <<t, i, arrived>>

Arrives ==
    /\ More
    /\ Event.ev = "recv"
    /\ arrived < Len(emitted)
    /\ emitted[arrived + 1] = [type |-> Event.type, r |-> Event.r]
    /\ arrived' = arrived + 1
    /\ i' = i + 1
    /\ UNCHANGED <<vars, t, emitted, requested>>

Requested ==
    /\ More
    /\ Event.ev = "request"
    /\ Event.kinds \in requested
    /\ i' = i + 1
    /\ UNCHANGED <<vars, t, emitted, arrived, requested>>

TraceInit ==
    /\ t \in 1..Len(Traces)
    /\ swiftRound \in 0..RoundLimit[t][1]
    /\ i = 1
    /\ emitted = <<>>
    /\ arrived = 0
    /\ requested = {}
    /\ InitButRound

TraceNext == More /\ (SwiftStep \/ RustStep \/ Arrives \/ Requested)

TraceSpec == TraceInit /\ [][TraceNext]_<<vars, traceVars>>

(* Tells the script how far each trace got; needs a single worker. *)
ASSUME \A n \in 1..Len(Traces) : TLCSet(n, 0)
Progress == i > TLCGet(t) => TLCSet(t, i) /\ PrintT(<<"reached", t, i>>)

=============================================================================
