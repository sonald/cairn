---------------------------- MODULE LSPPipeTrace ----------------------------
(*
 * Checks recorded runs of the real LSPClient (LSP.swift) against LSPPipe.tla.
 *
 * The client talks to a language server that misbehaves at random. Both write what they do into
 * one file, in the order it happens:
 *   - the test, before it calls request(), notify(), cancelOutstandingRequests() or close(), and
 *     when that returns, with how it ended, and
 *   - the server, each whole message it read, and each one before it writes it.
 * scripts/check-traces.py turns them into LSPPipeTraceData.tla and runs TLC, which looks for a
 * behaviour of the model with exactly these events. Who held the write lock, what was written
 * half, and when a deadline passed was not recorded; TLC fills it in. If it finds no such
 * behaviour, the code did something the model does not allow: one of the two is wrong.
 *)
EXTENDS LSPPipe, TLC

(* Traces: Seq of Seq of
     [ev |-> "call", id]         request() or notify() is called; the ID is in Reqs or Tells
     [ev |-> "ret", id, how]     it returned: "ok", "cancelled", "timeout" or "gone"
     [ev |-> "cancel"], [ev |-> "cancelled"]    cancelOutstandingRequests() is called, returned
     [ev |-> "close"], [ev |-> "closed"]        the same for close()
     [ev |-> "read", id]         the server read a request, a notification or, in Asks, a reply
     [ev |-> "write", id]        the server starts to write: its own request or notification, or
                                 the response to request ID; "close" is the shutdown request *)
INSTANCE LSPPipeTraceData

VARIABLES
    t,          \* which trace
    i,          \* its next event
    called,     \* SUBSET (Reqs \cup Tells): calls that were made
    cancelling, \* "no" | "open" | "done": cancelOutstandingRequests()
    frames      \* 0..: frames the client began to write

traceVars == <<t, i, called, cancelling, frames>>

More == i <= Len(Traces[t])
Event == Traces[t][i]
Is(ev) == More /\ Event.ev = ev /\ i' = i + 1

(* The rest of a trace says which hidden steps can still fit it. Looking ahead leaves out only
   behaviours that would get stuck later, and ones that differ in what nobody could see. There
   are very many of both. *)

(* What the server read, in order: the client wrote its first frames in this order. *)
Reads == [n \in 1..Len(Traces) |-> SelectSeq(Traces[n], LAMBDA e : e.ev = "read")]

LastOfServer ==
    [n \in 1..Len(Traces) |->
        LET all == {m \in 1..Len(Traces[n]) : Traces[n][m].ev \in {"read", "write"}}
        IN IF all = {} THEN 0 ELSE CHOOSE m \in all : \A other \in all : other <= m]

(* Where a call returns, and how *)
ReturnAt ==
    [n \in 1..Len(Traces) |-> [s \in Reqs \cup Tells |->
        LET all == {m \in 1..Len(Traces[n]) : Traces[n][m].ev = "ret" /\ Traces[n][m].id = s}
        IN IF all = {} THEN 0 ELSE CHOOSE m \in all : TRUE]]

Returns ==
    [n \in 1..Len(Traces) |-> [s \in Reqs \cup Tells |->
        IF ReturnAt[n][s] = 0 THEN "none" ELSE Traces[n][ReturnAt[n][s]].how]]

(* Nothing is cancelled any more before call s returns. *)
Undisturbed(s) ==
    \A m \in i..ReturnAt[t][s] : Traces[t][m].ev \notin {"cancelled", "close"}

(* A notification that was written whole has succeeded. Frames after those that the server read matter only for a notification that succeeded. The
   others may as well still wait for the lock. That includes a frame that failed half-way: from
   outside it is a server that ended, and one it left behind would be read as garbage. *)
MayWrite(s) ==
    IF frames < Len(Reads[t])
    THEN Reads[t][frames + 1].id = IF s = "reply" THEN Head(replyQueue) ELSE s
    ELSE s \in Tells /\ Returns[t][s] = "ok"

(* Hidden steps that keep every other one possible, so they need not wait *)
Urgent ==
    \/ \E s \in called : Undisturbed(s) /\ RequestBegin(s) /\ UNCHANGED frames
    \/ \E s \in Senders : pc[s] = "lock" /\ MayWrite(s) /\ AcquireWriter(s) /\ UNCHANGED frames
    \/ \E s \in Senders :
        WriteChunk(s) /\ (s \in Tells => Returns[t][s] = "ok") /\ frames' = frames + 1
    \/ ReplyBegin /\ UNCHANGED frames
    \/ /\ stdout /= <<>>
       /\ Head(stdout).id \in Reqs => Returns[t][Head(stdout).id] = "ok"
       /\ ReaderTake
       /\ UNCHANGED frames
    \/ ServerWrite /\ UNCHANGED frames

Gone == broken \/ released \/ ~alive \/ closing /= "no"

(* The step of the model that ends call s, with what the caller gets *)
EndsAs(s) ==
    \/ /\ StopSending(s)
       /\ \/ Returns[t][s] = "cancelled" /\ s \in cancelled
          \/ Returns[t][s] = "gone" /\ Gone
    \/ StopWaiting(s) /\ Returns[t][s] = IF s \in cancelled THEN "cancelled"
                                         ELSE IF s \in responses THEN "ok" ELSE "gone"
    \/ DeadlinePasses(s) /\ Returns[t][s] = IF s \in cancelled THEN "cancelled" ELSE "timeout"

(* A call can end as late as it returns, or as somebody cancels it. *)
CallEnds(s) ==
    /\ cancelling = "open" \/ Event.ev = "close" \/ (Event.ev = "ret" /\ Event.id = s)
    /\ EndsAs(s)

ShutdownEnds == StopSending("close") \/ StopWaiting("close") \/ DeadlinePasses("close")

(* cancelOutstandingRequests() marks every pending request in one step. *)
CancelAll ==
    /\ cancelling = "open"
    /\ cancelling' = "done"
    /\ cancelled' = cancelled \cup {s \in Reqs : pc[s] \in {"lock", "write", "wait"}}
    /\ UNCHANGED <<stdin, stdout, pc, sent, responses, replyQueue, broken, closing,
                   released, handlesClosed, alive, hung, server>>

(* A server that hangs only stays silent. *)
Hidden ==
    \/ \E s \in called : RequestBegin(s) \/ CallEnds(s)
    \/ ReaderTake
    \/ ShutdownEnds
    \/ CloseStep
    \/ i > LastOfServer[t] /\ ServerExits

Calls ==
    /\ Is("call")
    /\ called' = called \cup {Event.id}
    /\ UNCHANGED <<vars, t, cancelling, frames>>

(* A call after close() released the handles never becomes a request *)
CallReturns ==
    /\ Is("ret")
    /\ \/ pc[Event.id] = "done"
       \/ pc[Event.id] = "idle" /\ released /\ Event.how = "gone"
    /\ UNCHANGED <<vars, t, called, cancelling, frames>>

Cancels ==
    \/ /\ Is("cancel")
       /\ cancelling' = "open"
       /\ UNCHANGED <<vars, t, called, frames>>
    \/ /\ CancelAll
       /\ UNCHANGED <<t, i, called, frames>>
    \/ /\ Is("cancelled")
       /\ cancelling = "done"
       /\ cancelling' = "no"
       /\ UNCHANGED <<vars, t, called, frames>>

Closes ==
    \/ Is("close") /\ CloseBegin /\ UNCHANGED <<t, called, cancelling, frames>>
    \/ Is("closed") /\ closing = "done" /\ UNCHANGED <<vars, t, called, cancelling, frames>>

ServerReads ==
    /\ Is("read")
    /\ stdin /= <<>>
    /\ stdin[1].id = Event.id
    /\ ServerRead
    /\ UNCHANGED <<t, called, cancelling, frames>>

ServerWrites ==
    /\ Is("write")
    /\ ServerEmit \/ ServerAnswer
    /\ out'.id = Event.id
    /\ UNCHANGED <<t, called, cancelling, frames>>

TraceInit ==
    /\ t \in 1..Len(Traces)
    /\ i = 1
    /\ called = {}
    /\ cancelling = "no"
    /\ frames = 0
    /\ Init

TraceNext ==
    /\ More
    /\ IF ENABLED Urgent
       THEN Urgent /\ UNCHANGED <<t, i, called, cancelling>>
       ELSE \/ Hidden /\ UNCHANGED traceVars
            \/ Calls \/ CallReturns \/ Cancels \/ Closes \/ ServerReads \/ ServerWrites

TraceSpec == TraceInit /\ [][TraceNext]_<<vars, traceVars>>

(* Tells the script how far each trace got; needs a single worker. *)
ASSUME \A n \in 1..Len(Traces) : TLCSet(n, 0)
Progress == i > TLCGet(t) => TLCSet(t, i) /\ PrintT(<<"reached", t, i>>)

=============================================================================
