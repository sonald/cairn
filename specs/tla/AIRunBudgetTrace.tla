--------------------------- MODULE AIRunBudgetTrace ---------------------------
(*
 * Checks recorded runs of the real AIRun and helper against AIRunBudget.tla.
 *
 * AIRunBudgetTests.swift has a model that looks things up, hands in drafts and ends with text
 * at random, past every limit, and writes down how each round ended, what its results said and
 * how the run ended. The test asks once more after a text, as the features do.
 * scripts/check-traces.py turns the runs into AIRunBudgetTraceData.tla and runs TLC, which looks
 * for a behaviour of the model with the same events. If there is none, the code did something the
 * model does not allow: one of the two is wrong.
 *)
EXTENDS AIRunBudget, Sequences, TLC

(* Terminal: Seq of BOOLEAN, whether the run of each trace hands in a draft.
   Traces: Seq of Seq of
     [ev |-> "ask", continuing]     a question, or the request to finish it
     [ev |-> "tool_calls", over, calls], [ev |-> "done", over], [ev |-> "error", over]
                                    how a round ended; calls: Seq of "look", "good" and "bad"
     [ev |-> "results", round, left, refused, rejected, ran]
                                    the results of that round: what the usage line says (left is
                                    99 when it does not say it), and how
                                    many calls were refused, were bad drafts and ran
     [ev |-> "end", how]            the run says that it is over: "text", "submitted", "failed",
                                    "roundLimit" or "contextLimit"
     [ev |-> "stop"]                the reader stopped it *)
INSTANCE AIRunBudgetTraceData

VARIABLES
    t,      \* which trace
    i,      \* its next event
    due     \* what has to come next: "ask" (nothing runs), "round", "results", "reminder" or "end"

traceVars == <<t, i, due>>

Event == Traces[t][i]

(* The calls up to the first good draft: nothing runs those after it. *)
Tried(calls) ==
    LET good == {n \in 1..Len(calls) : calls[n] = "good"}
    IN IF good = {} THEN calls ELSE SubSeq(calls, 1, CHOOSE n \in good : \A m \in good : n <= m)
Has(calls, call) == \E n \in 1..Len(calls) : calls[n] = call
Count(calls, call) == Len(SelectSeq(calls, LAMBDA c : c = call))

Then(next) == due' = IF state' = "Running" THEN next ELSE "end"

RoundEnds ==
    /\ due = "round"
    /\ \/ /\ Event.ev = "tool_calls"
          /\ LET calls == Tried(Event.calls)
             IN ToolRound(Event.over, Has(calls, "look"),
                          IF Has(calls, "good") THEN "good" ELSE IF Has(calls, "bad") THEN "bad" ELSE "none")
          /\ Then("results")
       \/ Event.ev = "done" /\ (\E wrong \in BOOLEAN : TextRound(Event.over, wrong)) /\ Then("reminder")
       \/ Event.ev = "error" /\ RoundFails(Event.over) /\ Then("end")

ResultsGo ==
    /\ Event.ev = "results" /\ due = "results"
    /\ LET calls == Traces[t][i - 1].calls
           looks == Count(calls, "look")
       IN /\ Event.round = rounds
          /\ Event.left = IF left = Unknown THEN 99 ELSE left
          /\ Event.rejected = Count(calls, "bad")
          /\ Event.ran = IF closing.why = "none" THEN looks ELSE 0
          /\ Event.refused = looks - Event.ran
    /\ due' = "round" /\ UNCHANGED vars

HowItEnded ==
    LET last == Traces[t][i - 1]
    IN CASE last.ev = "done" -> "text"
         [] last.ev = "error" -> "failed"
         [] last.ev = "tool_calls" -> IF Has(last.calls, "good") THEN "submitted" ELSE closing.why

TraceNext ==
    /\ i <= Len(Traces[t]) /\ i' = i + 1 /\ UNCHANGED t
    /\ \/ RoundEnds
       \/ ResultsGo
       \/ /\ Event.ev = "ask" /\ ~Event.continuing /\ due = "ask" /\ due' = "round"
          /\ IF i = 1 THEN UNCHANGED vars ELSE Asks
       \/ Event.ev = "ask" /\ Event.continuing /\ due = "reminder" /\ due' = "round" /\ UNCHANGED vars
       \/ Event.ev = "end" /\ due = "end" /\ Event.how = HowItEnded /\ due' = "ask" /\ UNCHANGED vars
       \* It may be stopped before it has heard how the round ended.
       \/ /\ Event.ev = "stop" /\ due /= "ask" /\ due' = "ask"
          /\ Stops \/ (state /= "Running" /\ UNCHANGED vars)

TraceInit == t \in 1..Len(Traces) /\ i = 1 /\ due = "ask" /\ Init /\ terminal = Terminal[t]

TraceSpec == TraceInit /\ [][TraceNext]_<<vars, traceVars>>

(* Tells the script how far each trace got; needs a single worker. *)
ASSUME \A n \in 1..Len(Traces) : TLCSet(n, 0)
Progress == i > TLCGet(t) => TLCSet(t, i) /\ PrintT(<<"reached", t, i>>)

=============================================================================
