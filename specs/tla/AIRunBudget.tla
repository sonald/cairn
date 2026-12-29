----------------------------- MODULE AIRunBudget -----------------------------
(*
 * How one AI request spends its budget and ends:
 *   Sources/CodeInsightAI/AIRun.swift               (runTools, count, ask(continuing:))
 *   Sources/CodeInsightAI/AIGuideModel.swift        (one reminder when the model ends without a draft)
 *   Sources/CodeInsightAI/AIJourneyModel.swift      (the same)
 *   Sources/CodeInsightAI/AIConversationModel.swift (one request to correct the answer's citations)
 *
 * The two-process protocol under it is AIRunProtocol.tla. Here one step is one model round.
 * The model may do anything in a round: look things up, hand in a good or a bad draft, both, or
 * end with text. The context may pass its limit in any round, or never (some providers do not
 * report usage). The provider may fail and the user may stop at any time.
 *
 *   Normal  : lookups run.
 *   Closing : past the round or context limit. Lookups are refused, drafts are still checked,
 *             for MaxClosing rounds after the one that crossed the limit: only that round's
 *             results tell the model.
 *
 * tests: AIRunBudgetTests.swift records real runs, which AIRunBudgetTrace.tla compares with this.
 *
 * Toggle the Fix* constants in the .cfg file:
 *   - All FALSE : before the closing phase (one round after the limit, and a reminder that
 *                 started the count again)
 *   - All TRUE  : the current Swift implementation
 *)
EXTENDS Naturals

CONSTANTS
    MaxRounds,          \* lookup rounds before closing (small bound)
    MaxClosing,         \* rounds in closing
    MaxAsks,            \* questions in one conversation (small bound)
    FixClosingPhase,    \* several closing rounds, so a rejected draft can be fixed
    FixReminderBudget   \* the reminder continues the request's budget

ASSUME MaxRounds \in Nat /\ MaxRounds >= 1
ASSUME MaxClosing \in Nat /\ MaxClosing >= 2
ASSUME MaxAsks \in Nat /\ MaxAsks >= 1

VARIABLES
    terminal,   \* TRUE: guides and journeys, which hand in a draft; FALSE: asking
    state,      \* "Running", "Ended" (answered or accepted), "Failed" (budget), "NoDraft" (ended
                \* with text twice), "Broken" (the provider failed) or "Stopped"
    rounds,     \* roundsThisRequest
    closing,    \* [why, rounds]: what the request ran out of ("none" before that) and the closing
                \* rounds since
    reminded,   \* AIGuideModel.nudged, AIConversationModel.unchecked
    left,       \* the rounds left, as the last results told the model; Unknown when they did not
    seen        \* what an onlooker counted since the question, whatever the variables above say:
                \* [asks, total, looked, crossed, after]: questions so far, tool rounds, those that
                \* looked something up, whether a limit was passed, and tool rounds after that

vars == <<terminal, state, rounds, closing, reminded, left, seen>>

Unknown == MaxClosing + 1
NotClosing == [why |-> "none", rounds |-> 0]

\* Closing rounds before the run gives up.
ClosingLimit == IF FixClosingPhase THEN MaxClosing ELSE 1

Starts(asks) == [asks |-> asks, total |-> 0, looked |-> 0, crossed |-> FALSE, after |-> 0]

(* How a request ends that got nowhere: an answer that was only to be corrected stays. *)
Lost(how) == IF ~terminal /\ reminded THEN "Ended" ELSE how

Init ==
    /\ terminal \in BOOLEAN
    /\ state = "Running"
    /\ rounds = 0
    /\ closing = NotClosing
    /\ reminded = FALSE
    /\ left = Unknown
    /\ seen = Starts(1)

(* AIRun.count(): r tool rounds so far, `over`: the input of the last round passed answerAbove. *)
Counts(c, r, over) ==
    IF c.why /= "none" THEN c
    ELSE IF over THEN [why |-> "contextLimit", rounds |-> 0]
    ELSE IF r > MaxRounds THEN [why |-> "roundLimit", rounds |-> 0]
    ELSE c

(* AIRun.runTools(): a round that called tools: `looks` for lookups, `hands` for a draft, which
   may be good, bad or none. Calls after a good draft do not count, since nothing runs them. *)
ToolRound(over, looks, hands) ==
    /\ state = "Running"
    /\ hands /= "none" => terminal
    /\ looks \/ hands /= "none"
    /\ LET r == rounds + 1
           c == Counts(IF closing.why = "none" THEN closing
                       ELSE [closing EXCEPT !.rounds = @ + 1], r, over)
           crossed == seen.crossed \/ over \/ seen.total >= MaxRounds
           fails == c.why /= "none" /\ c.rounds >= ClosingLimit
       IN /\ rounds' = r
          /\ closing' = c
          /\ state' = IF hands = "good" THEN "Ended" ELSE IF fails THEN Lost("Failed") ELSE "Running"
          /\ left' = IF hands = "good" \/ fails THEN left
                     ELSE IF c.why = "none" THEN Unknown
                     ELSE ClosingLimit - c.rounds
          /\ seen' = [seen EXCEPT !.total = @ + 1,
                                  !.looked = IF looks /\ c.why = "none" THEN @ + 1 ELSE @,
                                  !.crossed = crossed,
                                  !.after = IF seen.crossed THEN @ + 1 ELSE @]
    /\ UNCHANGED <<terminal, reminded>>

(* The model ends with text. A draft is asked for once more, and so is an answer that cites
   places that do not exist (`wrong`). The input of this round counts too. *)
TextRound(over, wrong) ==
    /\ state = "Running"
    /\ terminal => wrong
    /\ LET c == Counts(closing, rounds, over)
           again == wrong /\ ~reminded
       IN /\ state' = IF again THEN "Running" ELSE IF terminal THEN "NoDraft" ELSE "Ended"
          /\ reminded' = (reminded \/ again)
          /\ closing' = IF again /\ ~FixReminderBudget THEN NotClosing ELSE c
          /\ rounds' = IF again /\ ~FixReminderBudget THEN 0 ELSE rounds
          /\ seen' = [seen EXCEPT !.crossed = @ \/ over]
    /\ UNCHANGED <<terminal, left>>

RoundFails(over) ==
    /\ state = "Running"
    /\ state' = Lost("Broken")
    /\ closing' = Counts(closing, rounds, over)
    /\ seen' = [seen EXCEPT !.crossed = @ \/ over]
    /\ UNCHANGED <<terminal, rounds, reminded, left>>

Stops ==
    /\ state = "Running"
    /\ state' = Lost("Stopped")
    /\ UNCHANGED <<terminal, rounds, closing, reminded, left, seen>>

(* A new question on the same conversation, or another draft: a new budget. *)
Asks ==
    /\ state /= "Running"
    /\ seen.asks < MaxAsks
    /\ state' = "Running"
    /\ rounds' = 0
    /\ closing' = NotClosing
    /\ reminded' = FALSE
    /\ left' = Unknown
    /\ seen' = Starts(seen.asks + 1)
    /\ UNCHANGED terminal

Round ==
    \/ \E over, wrong \in BOOLEAN : TextRound(over, wrong)
    \/ \E over, looks \in BOOLEAN, hands \in {"none", "bad", "good"} : ToolRound(over, looks, hands)
    \/ \E over \in BOOLEAN : RoundFails(over)

Next == Round \/ Stops \/ Asks

Spec == Init /\ [][Next]_vars /\ WF_vars(Round)

-----------------------------------------------------------------------------
(* Past a limit no lookup runs again. *)
NoLookupInClosing == [][seen'.asks = seen.asks /\ seen.crossed => seen'.looked = seen.looked]_vars

(* A question gets no more rounds of lookups than its budget, and no more tool rounds than that,
   the round that crosses the limit and the closing rounds. *)
LookupsAreBounded == seen.looked <= MaxRounds
RoundsAreBounded == seen.total <= MaxRounds + 1 + MaxClosing

(* A run fails for its budget only past a limit and after every closing round was given. *)
FailsOnlyAfterAllClosingRounds == state = "Failed" => seen.crossed /\ seen.after = MaxClosing

(* The model is told what is left once a limit is passed, and it is true. *)
LeftIsTrue ==
    state = "Running" /\ left /= Unknown => seen.crossed /\ left = MaxClosing - seen.after /\ left > 0
ToldOnceClosing ==
    [][state' = "Running" /\ seen'.total = seen.total + 1 /\ seen'.crossed => left' /= Unknown]_vars

(* An answer that was given is not lost to what came of correcting it. *)
AnswerIsKept == ~terminal /\ reminded => state \in {"Running", "Ended"}

(* LIVE: every run ends, whatever the model does (given that each round ends) *)
EveryRunEnds == state = "Running" ~> state /= "Running"

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanFail == state = "Failed" /\ terminal
CanFailForItsContext == state = "Failed" /\ closing.why = "contextLimit" /\ seen.total < MaxRounds
CanFinishWhileClosing == state = "Ended" /\ terminal /\ closing.rounds > 0
CanFinishInTheLastRound == state = "Ended" /\ terminal /\ closing.rounds = MaxClosing
CanCloseAfterReminder == state = "Running" /\ reminded /\ closing.rounds > 0
CanCloseByText == state = "Running" /\ reminded /\ seen.crossed /\ left = Unknown
CanKeepAnAnswerPastTheBudget == state = "Ended" /\ ~terminal /\ closing.rounds = MaxClosing
CanAskAgainPastALimit == state = "Running" /\ seen.asks > 1 /\ closing.rounds > 0

=============================================================================
