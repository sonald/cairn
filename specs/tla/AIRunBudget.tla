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
 *             for at most MaxClosing rounds after the one that crossed the limit: only that
 *             round's results tell the model.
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
    isClosing,          \* a limit was crossed
    closing,            \* closing rounds since
    reminded,           \* AIGuideModel.nudged
    total,              \* witness: tool rounds over the whole task, never reset
    everClosing,        \* witness: the task has been told to finish
    lookedUpInClosing   \* witness: a lookup ran after that

vars == <<state, rounds, isClosing, closing, reminded, total, everClosing, lookedUpInClosing>>

\* Closing rounds before the run gives up.
ClosingLimit == IF FixClosingPhase THEN MaxClosing ELSE 1

Init ==
    /\ state = "Running"
    /\ rounds = 0
    /\ isClosing = FALSE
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
           is == isClosing \/ r > MaxRounds \/ over
           c == IF isClosing THEN closing + 1 ELSE 0
       IN /\ rounds' = r
          /\ isClosing' = is
          /\ closing' = c
          /\ lookedUpInClosing' = (lookedUpInClosing \/ (~submits /\ ~is /\ everClosing))
          /\ everClosing' = (everClosing \/ is)
          /\ state' = IF good THEN "Ended"
                      ELSE IF c >= ClosingLimit THEN "Failed"
                      ELSE "Running"
    /\ total' = total + 1
    /\ UNCHANGED reminded

(* The model ends with text: the answer when asking; otherwise it is reminded once. The input
   of this round counts too. *)
TextRound(over) ==
    /\ state = "Running"
    /\ IF ~HasTerminal
       THEN state' = "Ended" /\ UNCHANGED <<rounds, isClosing, closing, reminded, everClosing>>
       ELSE IF reminded
       THEN state' = "NoDraft" /\ UNCHANGED <<rounds, isClosing, closing, reminded, everClosing>>
       ELSE /\ reminded' = TRUE
            /\ rounds' = IF FixReminderBudget THEN rounds ELSE 0
            /\ isClosing' = (FixReminderBudget /\ (isClosing \/ over))
            /\ everClosing' = (everClosing \/ over)
            /\ closing' = IF FixReminderBudget THEN closing ELSE 0
            /\ UNCHANGED state
    /\ UNCHANGED <<total, lookedUpInClosing>>

Round ==
    \/ \E over \in BOOLEAN : TextRound(over)
    \/ \E over, submits, good \in BOOLEAN : ToolRound(over, submits, good)

Spec == Init /\ [][Round]_vars /\ WF_vars(Round)

-----------------------------------------------------------------------------
(* INV 1: once closing, always closing: no lookup runs again *)
NoLookupInClosing == ~lookedUpInClosing

ClosingIsFinal == [][isClosing => isClosing']_vars

(* INV 2: a task never uses more tool rounds than its budget, the round that crosses it and
   the closing rounds *)
RoundsAreBounded == total <= MaxRounds + 1 + MaxClosing

(* INV 3: a run fails for its budget only after every closing round was given *)
FailsOnlyAfterAllClosingRounds == state = "Failed" => closing = MaxClosing

(* LIVE: every run ends, whatever the model does (given that each round ends) *)
EveryRunEnds == <>(state /= "Running")

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanFail == state = "Failed"
CanFinishWhileClosing == state = "Ended" /\ closing > 0
CanCloseAfterReminder == state = "Running" /\ reminded /\ closing > 0

=============================================================================
