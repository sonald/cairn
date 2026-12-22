----------------------------- MODULE AIRunBudget -----------------------------
(*
 * Formal TLA+ model of how one AI request spends its budget and ends:
 *   Sources/CodeInsightAI/AIRun.swift          (runTools, ask(continuing:))
 *   Sources/CodeInsightAI/AIGuideModel.swift   (one reminder when the model ends without a draft)
 *   Sources/CodeInsightAI/AIJourneyModel.swift (the same)
 *
 * The two-process protocol under it is AIRunProtocol.tla. Here one step is one model round.
 * The model may do anything in a round: look things up, hand in a good or a bad draft, or end
 * with text. The context may pass its limit in any round, or never (some providers do not
 * report usage).
 *
 *   Normal  : lookups run.
 *   Closing : past the round or context limit. Lookups are refused, drafts are still checked,
 *             for at most MaxClosing rounds, the one that crossed the limit included.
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
    HasTerminal,        \* TRUE: guides and journeys, which hand in a draft; FALSE: asking
    FixClosingPhase,    \* several closing rounds, so a rejected draft can be fixed
    FixReminderBudget   \* the reminder continues the request's budget

ASSUME MaxRounds \in Nat /\ MaxRounds >= 1
ASSUME MaxClosing \in Nat /\ MaxClosing >= 2

VARIABLES
    state,              \* "Running", "Ended" (answered or accepted), "Failed" (budget),
                        \* "NoDraft" (ended with text twice)
    rounds,             \* roundsThisRequest
    closing,            \* closingRounds: 0 = Normal
    reminded,           \* AIGuideModel.nudged
    total,              \* witness: tool rounds over the whole task, never reset
    everClosing,        \* witness: the task has been told to finish
    lookedUpInClosing   \* witness: a lookup ran after that

vars == <<state, rounds, closing, reminded, total, everClosing, lookedUpInClosing>>

\* Rounds in closing before the run gives up. Before the fix: the round that is told to
\* finish, and one more.
ClosingLimit == IF FixClosingPhase THEN MaxClosing ELSE 2

Init ==
    /\ state = "Running"
    /\ rounds = 0
    /\ closing = 0
    /\ reminded = FALSE
    /\ total = 0
    /\ everClosing = FALSE
    /\ lookedUpInClosing = FALSE

(* AIRun.runTools(): a round that called tools. `over`: its input passed answerAbove. *)
ToolRound(over, submits, good) ==
    /\ state = "Running"
    /\ submits => HasTerminal
    /\ good => submits
    /\ LET r == rounds + 1
           c == IF closing > 0 \/ r > MaxRounds \/ over THEN closing + 1 ELSE 0
       IN /\ rounds' = r
          /\ closing' = c
          /\ lookedUpInClosing' = (lookedUpInClosing \/ (~submits /\ c = 0 /\ everClosing))
          /\ everClosing' = (everClosing \/ c > 0)
          /\ state' = IF good THEN "Ended"
                      ELSE IF c >= ClosingLimit THEN "Failed"
                      ELSE "Running"
    /\ total' = total + 1
    /\ UNCHANGED reminded

(* The model ends with text: the answer when asking; otherwise it is reminded once. *)
TextRound ==
    /\ state = "Running"
    /\ IF ~HasTerminal
       THEN state' = "Ended" /\ UNCHANGED <<rounds, closing, reminded>>
       ELSE IF reminded
       THEN state' = "NoDraft" /\ UNCHANGED <<rounds, closing, reminded>>
       ELSE /\ reminded' = TRUE
            /\ rounds' = IF FixReminderBudget THEN rounds ELSE 0
            /\ closing' = IF FixReminderBudget THEN closing ELSE 0
            /\ UNCHANGED state
    /\ UNCHANGED <<total, everClosing, lookedUpInClosing>>

Round ==
    \/ TextRound
    \/ \E over, submits, good \in BOOLEAN : ToolRound(over, submits, good)

Spec == Init /\ [][Round]_vars /\ WF_vars(Round)

-----------------------------------------------------------------------------
(* INV 1: once closing, always closing: no lookup runs again *)
NoLookupInClosing == ~lookedUpInClosing

ClosingIsFinal == [][closing > 0 => closing' > 0]_vars

(* INV 2: a task never uses more tool rounds than its budget and the closing rounds *)
RoundsAreBounded == total <= MaxRounds + MaxClosing

(* INV 3: a run fails for its budget only after every closing round was given *)
FailsOnlyAfterAllClosingRounds == state = "Failed" => closing = MaxClosing

(* LIVE: every run ends, whatever the model does (given that each round ends) *)
EveryRunEnds == <>(state /= "Running")

=============================================================================
