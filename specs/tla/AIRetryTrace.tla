----------------------------- MODULE AIRetryTrace -----------------------------
(*
 * Checks recorded runs of the real AI helper against AIRetry.tla.
 *
 * retry_trace.rs has one conversation whose service answers late, fails in every way or stops
 * halfway, while questions, results, cancels and closes come at random moments. It writes down
 * what it hands to the helper, what the service receives and does, and what the helper says.
 * scripts/check-traces.py turns the runs into AIRetryTraceData.tla and runs TLC, which looks
 * for a behaviour of the model with the same events. When a request was started, a wait ended or
 * an abort landed was not recorded; TLC tries every order. If none fits, the code did something
 * the model does not allow: one of the two is wrong.
 *)
EXTENDS AIRetry, Sequences, TLC

(* Traces: Seq of Seq of
     [ev |-> "ask", r, resends], [ev |-> "results", r], [ev |-> "stop"]
                                    the helper is handed a question, tool results, or a cancel or a
                                    close
     [ev |-> "handled"]             it has handled that
     [ev |-> "request", r]          the service received a request of round r
     [ev |-> "fail", r, how], [ev |-> "show", r], [ev |-> "answer", r, calls]
                                    it is about to refuse or cut off the reply, to send a part of
                                    it, or to end it, with tool calls or without
     [ev |-> "told", r, how]        the helper said "text", "done", "tool_calls" or "error"
     [ev |-> "rest", hangs]         every task has ended, but one if the service never answers it
     [ev |-> "idle"]                every task has ended *)
INSTANCE AIRetryTraceData

VARIABLES
    t,          \* which trace
    i,          \* its next event
    line,       \* "none", or what is being handled: "called" until it had its effect, then "done"
    resending,  \* What the conversation's question said about sending again
    started,    \* [Rounds -> requests started that the service has not received]
    reply,      \* [Rounds -> how the service ended its reply to the last request: "none" before,
                \*   how it failed, "done" or "tool_calls"]
    streams,    \* [Rounds -> whether a text comes before that]
    spoke,      \* [Rounds -> whether the helper sent on some text]
    says        \* [Rounds -> how the round ended, as far as nobody heard it yet; "none" before]

traceVars == <<t, i, line, resending, started, reply, streams, spoke, says>>

More == i <= Len(Traces[t])
Event == Traces[t][i]
Is(ev) == More /\ Event.ev = ev /\ i' = i + 1

-----------------------------------------------------------------------------
(* What was recorded *)

Recorded ==
    /\ UNCHANGED <<vars, t, spoke>>
    /\ \/ /\ More /\ Event.ev \in {"ask", "results", "stop"} /\ i' = i + 1
          /\ line' = "called"
          /\ resending' = IF Event.ev = "ask" THEN Event.resends ELSE resending
          /\ UNCHANGED <<started, reply, streams, says>>
       \/ /\ Is("handled") /\ line = "done" /\ line' = "none"
          /\ UNCHANGED <<resending, started, reply, streams, says>>
       \/ /\ Is("request") /\ started[Event.r] > 0
          /\ started' = [started EXCEPT ![Event.r] = @ - 1]
          /\ UNCHANGED <<line, resending, reply, streams, says>>
       \/ /\ \/ Is("fail") /\ reply' = [reply EXCEPT ![Event.r] = Event.how] /\ UNCHANGED streams
             \/ Is("show") /\ streams' = [streams EXCEPT ![Event.r] = TRUE] /\ UNCHANGED reply
             \* An answer without calls ends with a text.
             \/ /\ Is("answer") /\ reply' = [reply EXCEPT ![Event.r] = IF Event.calls THEN "tool_calls" ELSE "done"]
                /\ streams' = [streams EXCEPT ![Event.r] = @ \/ ~Event.calls]
          /\ UNCHANGED <<line, resending, started, says>>
       \/ /\ Is("told")
          /\ IF Event.how = "text"
             THEN spoke[Event.r] /\ says[Event.r] /= "nothing more" /\ UNCHANGED says
             ELSE says[Event.r] = Event.how /\ says' = [says EXCEPT ![Event.r] = "nothing more"]
          /\ UNCHANGED <<line, resending, started, reply, streams>>
       \/ /\ Is("rest")
          /\ \A r \in Rounds : /\ Live(r) => Event.hangs /\ r = asked
                               /\ says[r] \in {"none", "nothing more"}
          /\ UNCHANGED <<line, resending, started, reply, streams, says>>
       \/ /\ Is("idle") /\ \A r \in Rounds : ~Live(r) /\ says[r] \in {"none", "nothing more"}
          /\ UNCHANGED <<line, resending, started, reply, streams, says>>

-----------------------------------------------------------------------------
(* What happened in between *)

(* The line that is being handled *)
Line == Traces[t][CHOOSE n \in 1..(i - 1) :
                    /\ Traces[t][n].ev \in {"ask", "results", "stop"}
                    /\ \A m \in (n + 1)..(i - 1) : Traces[t][m].ev \notin {"ask", "results", "stop"}]
Resends == IF resending THEN MaxResends ELSE 0

Handles ==
    /\ line = "called" /\ line' = "done"
    /\ CASE Line.ev = "ask" -> Asks(Resends) /\ asked' = Line.r /\ UNCHANGED says
         [] Line.ev = "results" /\ tracked = 0 /\ lookups ->
                Results /\ asked' = Line.r /\ task'[Line.r].left = Resends /\ UNCHANGED says
         \* Results of calls that a stop has made pointless are refused, and there is no such round.
         [] Line.ev = "results" /\ ~(tracked = 0 /\ lookups) ->
                /\ asked' = Line.r /\ says' = [says EXCEPT ![Line.r] = "error"]
                /\ UNCHANGED <<tracked, lookups, aborted, task>>
         [] OTHER -> (Stops \/ (tracked = 0 /\ ~lookups /\ UNCHANGED vars)) /\ UNCHANGED says
    /\ UNCHANGED <<started, reply, streams, spoke>>

Tells(r, how) == says' = IF task'[r].pc = "told" THEN [says EXCEPT ![r] = how] ELSE says

Tasks(r) ==
    /\ UNCHANGED line
    /\ \/ (AbortLands(r) \/ WaitOver(r) \/ Trims(r)) /\ UNCHANGED <<started, reply, streams, spoke, says>>
       \/ /\ Starts(r) /\ UNCHANGED <<spoke, says>>
          /\ IF IsSent(r)
             THEN /\ started' = [started EXCEPT ![r] = @ + 1]
                  /\ reply' = [reply EXCEPT ![r] = "none"] /\ streams' = [streams EXCEPT ![r] = FALSE]
             ELSE UNCHANGED <<started, reply, streams>>
       \/ /\ streams[r] /\ Shows(r) /\ spoke' = [spoke EXCEPT ![r] = TRUE]
          /\ UNCHANGED <<started, reply, streams, says>>
       \/ /\ streams[r] => task[r].shown
          /\ \/ \E how \in {"passing", "long", "other"} : reply[r] = how /\ Fails(r, how) /\ Tells(r, "error")
             \/ reply[r] = "done" /\ Answered(r, FALSE) /\ Tells(r, "done")
             \/ reply[r] = "tool_calls" /\ Answered(r, TRUE) /\ Tells(r, "tool_calls")
          /\ UNCHANGED <<started, reply, streams, spoke>>

Proceeds ==
    /\ Handles \/ \E r \in Rounds : Tasks(r)
    /\ UNCHANGED <<t, i, resending>>

-----------------------------------------------------------------------------

TraceInit ==
    /\ t \in 1..Len(Traces)
    /\ i = 1
    /\ line = "none"
    /\ resending = FALSE
    /\ started = [r \in Rounds |-> 0]
    /\ reply = [r \in Rounds |-> "none"]
    /\ streams = [r \in Rounds |-> FALSE]
    /\ spoke = [r \in Rounds |-> FALSE]
    /\ says = [r \in Rounds |-> "none"]
    /\ Init

(* The last event of each round. An abort may land at any time; for a round that was stopped and is
   not heard of again, one time will do. That leaves far fewer orders to try. *)
LastOf ==
    [n \in 1..Len(Traces) |-> [r \in Rounds |->
        LET all == {m \in 1..Len(Traces[n]) : "r" \in DOMAIN Traces[n][m] /\ Traces[n][m].r = r}
        IN IF all = {} THEN 0 ELSE CHOOSE m \in all : \A other \in all : other <= m]]
Forgotten == {r \in aborted : Live(r) /\ LastOf[t][r] < i}

TraceNext ==
    /\ More
    /\ IF Forgotten = {} THEN Recorded \/ Proceeds
       ELSE /\ AbortLands(CHOOSE r \in Forgotten : TRUE)
            /\ UNCHANGED traceVars

TraceSpec == TraceInit /\ [][TraceNext]_<<vars, traceVars>>

(* Tells the script how far each trace got; needs a single worker. *)
ASSUME \A n \in 1..Len(Traces) : TLCSet(n, 0)
Progress == i > TLCGet(t) => TLCSet(t, i) /\ PrintT(<<"reached", t, i>>)

=============================================================================
