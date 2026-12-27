--------------------------- MODULE ExactCoordinator ---------------------------
(*
 * Formal TLA+ model of Cairn's ExactCoordinator session lifecycle:
 *   Sources/CodeInsightAppModel/ExactCoordinator.swift
 *   Sources/CodeInsightExact/TrustRegistry.swift
 *
 * Models the two-slot (@MainActor) coordinator ("worktree" and "checkout"),
 * detached prepare work, invalidate, standby eviction, crash restartSession,
 * trust revocation (revokeTrust / stopWorkspaces), clearCheckouts, and
 * shutdown / shutdownAndWait.
 *
 * Toggle the four Fix* constants in the .cfg file:
 *   - All FALSE : faithful to the current Swift implementation
 *   - All TRUE  : verifies the proposed fixes eliminate all counterexamples
 *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Slots,                      \* {"worktree", "checkout"}
    MaxSessions,                \* Small bound on total created sessions (e.g. 3)
    MaxEpoch,                   \* Small bound on epoch / slotEpoch bumps (e.g. 4)
    FixRevokeStopWorkspaces,    \* Check taken/in-flight prepare in stopWorkspaces
    FixStandbyCloseChain,       \* Chain releaseStandby close into closeTask
    FixRestartTracking,         \* Track restartSession spawn & close in closeTask
    FixClearCheckoutsChain      \* Guard clearCheckouts with maintenance + closeTask

ASSUME Slots = {"worktree", "checkout"}
ASSUME MaxSessions \in Nat /\ MaxSessions >= 1
ASSUME MaxEpoch \in Nat /\ MaxEpoch >= 2

SessionIDs == 1..MaxSessions
OptSession == 0..MaxSessions
TrustModes == {"safe", "trusted"}
SessStates == {"none", "live", "closing", "closed"}

VARIABLES
    \* Session pool & checkout directory on disk
    nextSid,            \* 1..(MaxSessions + 1)
    sessions,           \* [SessionIDs -> [state, slot, trust]]
    checkoutDir,        \* "absent" | "present"

    \* ExactCoordinator @MainActor state
    slots,              \* [Slots -> OptSession]
    active,             \* OptSession
    taken,              \* OptSession (mirrors takenSessions)
    epoch,              \* 0..MaxEpoch
    slotEpoch,          \* 0..MaxEpoch
    prepareRootSet,     \* BOOLEAN (mirrors prepareRoot != nil)
    trustReg,           \* "safe" | "trusted" (starts "trusted" to exercise revoke)
    suspended,          \* BOOLEAN (mirrors suspendedPrepares)
    maintenance,        \* BOOLEAN (mirrors checkoutStore.isUnderMaintenance)
    shutdownDone,       \* BOOLEAN (true once shutdownAndWait() has returned)

    \* Tracked closeTask chain
    closeQueue,         \* SUBSET SessionIDs whose close() is awaited by closeTask
    closeWaitsPrepare,  \* BOOLEAN: closeTask awaits the detached prepare task
    closeWaitsRestart,  \* BOOLEAN: (FixRestartTracking) closeTask awaits restartSession
    closeWaitsClear,    \* BOOLEAN: (FixClearCheckoutsChain) closeTask awaits clearCheckouts

    \* In-flight prepare task
    prepPC,             \* "idle" | "awaitTrust" | "detached" | "commit"
    prepSlot,           \* Slots
    prepEpoch,          \* 0..MaxEpoch
    prepSlotEpoch,      \* 0..MaxEpoch
    prepTrust,          \* TrustModes
    prepCancelled,      \* BOOLEAN
    prepSid,            \* OptSession (created or warm-switched session)

    \* In-flight revokeTrust task
    revokePC,           \* "idle" | "stopping" | "awaitClose"

    \* In-flight restartSession task
    restartPC,          \* "idle" | "detached" | "commit"
    restartPrevSid,     \* OptSession
    restartNewSid,      \* OptSession
    restartSlot,        \* Slots
    restartTrust,       \* TrustModes

    \* In-flight clearCheckouts task
    clearPC,            \* "idle" | "awaitPrior" | "executing"
    clearSessions,      \* SUBSET SessionIDs

    \* In-flight shutdown / shutdownAndWait task
    shutdownPC          \* "idle" | "closing" | "done"

vars == <<
    nextSid, sessions, checkoutDir,
    slots, active, taken, epoch, slotEpoch, prepareRootSet,
    trustReg, suspended, maintenance, shutdownDone,
    closeQueue, closeWaitsPrepare, closeWaitsRestart, closeWaitsClear,
    prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled, prepSid,
    revokePC,
    restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
    clearPC, clearSessions,
    shutdownPC
>>

-----------------------------------------------------------------------------
(* Helpers *)

SlotSessionSet == {slots[s] : s \in Slots} \ {0}
TakenSet       == IF taken = 0 THEN {} ELSE {taken}
AllTrackedNow  == SlotSessionSet \cup TakenSet

CloseQueueDrained == \A id \in closeQueue : sessions[id].state = "closed"

MarkClosing(S) ==
    [id \in SessionIDs |->
        IF id \in S /\ sessions[id].state = "live"
        THEN [sessions[id] EXCEPT !.state = "closing"]
        ELSE sessions[id]]

EmptySession == [state |-> "none", slot |-> "worktree", trust |-> "safe"]

-----------------------------------------------------------------------------
(* Initial State *)

Init ==
    /\ nextSid = 1
    /\ sessions = [id \in SessionIDs |-> EmptySession]
    /\ checkoutDir = "absent"
    /\ slots = [s \in Slots |-> 0]
    /\ active = 0
    /\ taken = 0
    /\ epoch = 0
    /\ slotEpoch = 0
    /\ prepareRootSet = FALSE
    /\ trustReg = "trusted"
    /\ suspended = FALSE
    /\ maintenance = FALSE
    /\ shutdownDone = FALSE
    /\ closeQueue = {}
    /\ closeWaitsPrepare = FALSE
    /\ closeWaitsRestart = FALSE
    /\ closeWaitsClear = FALSE
    /\ prepPC = "idle"
    /\ prepSlot = "worktree"
    /\ prepEpoch = 0
    /\ prepSlotEpoch = 0
    /\ prepTrust = "safe"
    /\ prepCancelled = FALSE
    /\ prepSid = 0
    /\ revokePC = "idle"
    /\ restartPC = "idle"
    /\ restartPrevSid = 0
    /\ restartNewSid = 0
    /\ restartSlot = "worktree"
    /\ restartTrust = "safe"
    /\ clearPC = "idle"
    /\ clearSessions = {}
    /\ shutdownPC = "idle"

-----------------------------------------------------------------------------
(* 1. invalidate(generation:) — ExactCoordinator.swift *)
(* Parks active in its slot, cancels prepareTask, clears prepareRoot,
   chains previous prepare into closeTask. Does NOT bump slotEpoch. *)

Invalidate ==
    /\ shutdownPC = "idle"
    /\ epoch < MaxEpoch
    /\ (active /= 0 \/ prepPC /= "idle")
    /\ epoch' = epoch + 1
    /\ active' = 0
    /\ prepareRootSet' = FALSE
    /\ IF prepPC /= "idle"
       THEN /\ prepCancelled' = TRUE
            /\ closeWaitsPrepare' = (prepPC \in {"detached", "commit"})
       ELSE UNCHANGED <<prepCancelled, closeWaitsPrepare>>
    /\ UNCHANGED <<
        nextSid, sessions, checkoutDir,
        slots, taken, slotEpoch, trustReg, suspended, maintenance, shutdownDone,
        closeQueue, closeWaitsRestart, closeWaitsClear,
        prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepSid,
        revokePC,
        restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
        clearPC, clearSessions, shutdownPC
       >>

-----------------------------------------------------------------------------
(* 2. prepare — ExactCoordinator.swift *)

(* Refused when suspended or under maintenance; invalidates prior
   generation and awaits priorClose before querying trustRegistry. *)
PrepareStart(s) ==
    /\ shutdownPC = "idle"
    /\ ~suspended
    /\ ~maintenance
    /\ prepPC = "idle"
    /\ ~closeWaitsPrepare
    /\ CloseQueueDrained
    /\ (~FixClearCheckoutsChain \/ ~closeWaitsClear)
    /\ (~FixRestartTracking \/ ~closeWaitsRestart)
    /\ epoch < MaxEpoch
    /\ epoch' = epoch + 1
    /\ active' = 0
    /\ prepareRootSet' = TRUE
    /\ prepPC' = "awaitTrust"
    /\ prepSlot' = s
    /\ prepEpoch' = epoch + 1
    /\ prepCancelled' = FALSE
    /\ prepSid' = 0
    /\ UNCHANGED <<
        nextSid, sessions, checkoutDir,
        slots, taken, slotEpoch, trustReg, suspended, maintenance, shutdownDone,
        closeQueue, closeWaitsPrepare, closeWaitsRestart, closeWaitsClear,
        prepSlotEpoch, prepTrust,
        revokePC,
        restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
        clearPC, clearSessions, shutdownPC
       >>

(* Reads trustRegistry, checks epoch/cancel, takes slot candidate
   into takenSessions, records takenEpoch = slotEpoch, enters Task.detached. *)
PrepareQueryTrustAndTake ==
    /\ prepPC = "awaitTrust"
    /\ IF epoch /= prepEpoch \/ prepCancelled
       THEN \* Cancelled/superseded before taking slot
            /\ prepPC' = "idle"
            /\ UNCHANGED <<
                nextSid, sessions, checkoutDir,
                slots, active, taken, epoch, slotEpoch, prepareRootSet,
                trustReg, suspended, maintenance, shutdownDone,
                closeQueue, closeWaitsPrepare, closeWaitsRestart, closeWaitsClear,
                prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled, prepSid,
                revokePC,
                restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
                clearPC, clearSessions, shutdownPC
               >>
       ELSE LET cand == slots[prepSlot]
                other == IF prepSlot = "worktree" THEN "checkout" ELSE "worktree"
                otherSid == slots[other]
                retireOther == otherSid /= 0 /\ sessions[otherSid].trust /= trustReg
                retiredSet == IF retireOther THEN {otherSid} ELSE {}
            IN /\ prepTrust' = trustReg
               /\ prepSlotEpoch' = slotEpoch
               /\ taken' = cand
               /\ slots' = [x \in Slots |->
                             IF x = prepSlot THEN 0
                             ELSE IF retireOther /\ x = other THEN 0
                             ELSE slots[x]]
               /\ sessions' = MarkClosing(retiredSet)
               /\ closeQueue' = closeQueue \cup retiredSet
               /\ prepPC' = "detached"
               /\ UNCHANGED <<
                    nextSid, checkoutDir,
                    active, epoch, slotEpoch, prepareRootSet,
                    trustReg, suspended, maintenance, shutdownDone,
                    closeWaitsPrepare, closeWaitsRestart, closeWaitsClear,
                    prepSlot, prepEpoch, prepCancelled, prepSid,
                    revokePC,
                    restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
                    clearPC, clearSessions, shutdownPC
                   >>

(* Detached utility work — warm-switches candidate if trust matches,
   otherwise closes candidate and cold-starts a new session (creating checkout
   dir if prepSlot = "checkout"). Note: detached work is non-cancellable. *)
PrepareDetachedWork ==
    /\ prepPC = "detached"
    /\ LET canWarm == taken /= 0
                      /\ sessions[taken].state = "live"
                      /\ sessions[taken].trust = prepTrust
                      /\ sessions[taken].slot = prepSlot
       IN IF canWarm
          THEN /\ prepSid' = taken
               /\ prepPC' = "commit"
               /\ checkoutDir' = IF prepSlot = "checkout" THEN "present" ELSE checkoutDir
               /\ UNCHANGED <<
                    nextSid, sessions,
                    slots, active, taken, epoch, slotEpoch, prepareRootSet,
                    trustReg, suspended, maintenance, shutdownDone,
                    closeQueue, closeWaitsPrepare, closeWaitsRestart, closeWaitsClear,
                    prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled,
                    revokePC,
                    restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
                    clearPC, clearSessions, shutdownPC
                   >>
          ELSE /\ nextSid <= MaxSessions
               /\ LET nid == nextSid
                      dropCand == IF taken /= 0 /\ sessions[taken].state = "live"
                                  THEN {taken} ELSE {}
                      s1 == MarkClosing(dropCand)
                  IN /\ nextSid' = nextSid + 1
                     /\ sessions' = [s1 EXCEPT ![nid] =
                                      [state |-> "live", slot |-> prepSlot, trust |-> prepTrust]]
                     /\ closeQueue' = closeQueue \cup dropCand
                     /\ checkoutDir' = IF prepSlot = "checkout" THEN "present" ELSE checkoutDir
                     /\ prepSid' = nid
                     /\ prepPC' = "commit"
                     /\ UNCHANGED <<
                          slots, active, taken, epoch, slotEpoch, prepareRootSet,
                          trustReg, suspended, maintenance, shutdownDone,
                          closeWaitsPrepare, closeWaitsRestart, closeWaitsClear,
                          prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled,
                          revokePC,
                          restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
                          clearPC, clearSessions, shutdownPC
                         >>

(* Back on @MainActor.
   Checks slotEpoch == prepSlotEpoch; if equal, stores session into slots[prepSlot]
   even when superseded (parks it!). If slotEpoch changed, closes session. *)
PrepareCommit ==
    /\ prepPC = "commit"
    /\ taken' = 0
    /\ closeWaitsPrepare' = FALSE
    /\ prepPC' = "idle"
    /\ IF slotEpoch /= prepSlotEpoch
       THEN \* Every slot closed meanwhile: close prepared session
            /\ sessions' = MarkClosing({prepSid})
            /\ closeQueue' = closeQueue \cup {prepSid}
            /\ UNCHANGED <<slots, active, prepareRootSet>>
       ELSE /\ slots' = [slots EXCEPT ![prepSlot] = prepSid]
            /\ IF epoch = prepEpoch /\ ~prepCancelled
               THEN /\ active' = prepSid
                    /\ prepareRootSet' = FALSE
               ELSE \* Superseded: session waits in its slot
                    UNCHANGED <<active, prepareRootSet>>
            /\ UNCHANGED <<sessions, closeQueue>>
    /\ UNCHANGED <<
        nextSid, checkoutDir, epoch, slotEpoch,
        trustReg, suspended, maintenance, shutdownDone,
        closeWaitsRestart, closeWaitsClear,
        prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled, prepSid,
        revokePC,
        restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
        clearPC, clearSessions, shutdownPC
       >>

-----------------------------------------------------------------------------
(* 3. releaseStandby — ExactCoordinator.swift *)
(* Evicts a parked (non-active) slot and closes it in an UNTRACKED detached task
   unless FixStandbyCloseChain is enabled. *)

ReleaseStandby(s) ==
    /\ slots[s] /= 0
    /\ active /= slots[s]
    /\ LET sid == slots[s]
       IN /\ slots' = [slots EXCEPT ![s] = 0]
          /\ sessions' = MarkClosing({sid})
          /\ closeQueue' = IF FixStandbyCloseChain THEN closeQueue \cup {sid} ELSE closeQueue
          /\ UNCHANGED <<
               nextSid, checkoutDir,
               active, taken, epoch, slotEpoch, prepareRootSet,
               trustReg, suspended, maintenance, shutdownDone,
               closeWaitsPrepare, closeWaitsRestart, closeWaitsClear,
               prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled, prepSid,
               revokePC,
               restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
               clearPC, clearSessions, shutdownPC
              >>

-----------------------------------------------------------------------------
(* 4. revokeTrust / stopWorkspaces — ExactCoordinator.swift *)

(* Suspend new prepares and write the registry before stopping anything.
   TrustRevocation.tla covers why the write goes first. *)
RevokeBegin ==
    /\ shutdownPC = "idle"
    /\ trustReg = "trusted"
    /\ revokePC = "idle"
    /\ suspended' = TRUE
    /\ trustReg' = "safe"
    /\ revokePC' = "stopping"
    /\ UNCHANGED <<
        nextSid, sessions, checkoutDir,
        slots, active, taken, epoch, slotEpoch, prepareRootSet,
        maintenance, shutdownDone,
        closeQueue, closeWaitsPrepare, closeWaitsRestart, closeWaitsClear,
        prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled, prepSid,
        restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
        clearPC, clearSessions, shutdownPC
       >>

(* stopWorkspaces.
   In CURRENT code: only checks `slots.values` and `prepareRoot`!
   If `invalidate()` cleared `prepareRoot` while a detached prepare held a
   session outside `slots`, `stopWorkspaces` returns early without bumping
   `slotEpoch` or awaiting `closeTask`! *)
RevokeStopWorkspaces ==
    /\ revokePC = "stopping"
    /\ LET affectsCurrent == (SlotSessionSet /= {}) \/ prepareRootSet
           affectsFixed   == affectsCurrent \/ (taken /= 0) \/ closeWaitsPrepare
                             \/ (closeQueue /= {}) \/ (restartPC /= "idle")
                             \/ closeWaitsClear
           affects        == IF FixRevokeStopWorkspaces THEN affectsFixed ELSE affectsCurrent
       IN IF ~affects
          THEN \* Returns early from stopWorkspaces -> the revoke is over
               /\ suspended' = FALSE
               /\ revokePC' = "idle"
               /\ UNCHANGED <<
                    nextSid, sessions, checkoutDir,
                    slots, active, taken, epoch, slotEpoch, prepareRootSet,
                    trustReg, maintenance, shutdownDone,
                    closeQueue, closeWaitsPrepare, closeWaitsRestart, closeWaitsClear,
                    prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled, prepSid,
                    restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
                    clearPC, clearSessions, shutdownPC
                   >>
          ELSE /\ epoch < MaxEpoch
               /\ slotEpoch < MaxEpoch
               /\ epoch' = epoch + 1
               /\ slotEpoch' = slotEpoch + 1
               /\ active' = 0
               /\ slots' = [s \in Slots |-> 0]
               /\ taken' = 0
               /\ prepareRootSet' = FALSE
               /\ sessions' = MarkClosing(AllTrackedNow)
               /\ closeQueue' = closeQueue \cup AllTrackedNow
               /\ IF prepPC /= "idle"
                  THEN /\ prepCancelled' = TRUE
                       /\ closeWaitsPrepare' = (prepPC \in {"detached", "commit"})
                  ELSE UNCHANGED <<prepCancelled, closeWaitsPrepare>>
               /\ revokePC' = "awaitClose"
               /\ UNCHANGED <<
                    nextSid, checkoutDir, trustReg, suspended, maintenance, shutdownDone,
                    closeWaitsRestart, closeWaitsClear,
                    prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepSid,
                    restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
                    clearPC, clearSessions, shutdownPC
                   >>

(* Once closeTask finishes, unsuspend *)
RevokeFinish ==
    /\ revokePC = "awaitClose"
    /\ CloseQueueDrained
    /\ ~closeWaitsPrepare
    /\ (~FixRestartTracking \/ ~closeWaitsRestart)
    /\ (~FixClearCheckoutsChain \/ ~closeWaitsClear)
    /\ suspended' = FALSE
    /\ revokePC' = "idle"
    /\ UNCHANGED <<
        nextSid, sessions, checkoutDir,
        slots, active, taken, epoch, slotEpoch, prepareRootSet,
        trustReg, maintenance, shutdownDone,
        closeQueue, closeWaitsPrepare, closeWaitsRestart, closeWaitsClear,
        prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled, prepSid,
        restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
        clearPC, clearSessions, shutdownPC
       >>

-----------------------------------------------------------------------------
(* 5. restartSession — ExactCoordinator.swift *)
(* Triggered when an in-flight definition/relations query hits a helper crash.
   In CURRENT code: NOT tracked in prepareTask or closeTask! *)

RestartStart ==
    /\ shutdownPC = "idle"
    /\ restartPC = "idle"
    /\ active /= 0
    /\ sessions[active].state = "live"
    /\ (~FixRestartTracking \/ (~suspended /\ ~maintenance))
    /\ restartPC' = "detached"
    /\ restartPrevSid' = active
    /\ restartSlot' = sessions[active].slot
    /\ restartTrust' = sessions[active].trust
    /\ restartNewSid' = 0
    /\ closeWaitsRestart' = IF FixRestartTracking THEN TRUE ELSE closeWaitsRestart
    /\ UNCHANGED <<
        nextSid, sessions, checkoutDir,
        slots, active, taken, epoch, slotEpoch, prepareRootSet,
        trustReg, suspended, maintenance, shutdownDone,
        closeQueue, closeWaitsPrepare, closeWaitsClear,
        prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled, prepSid,
        revokePC, clearPC, clearSessions, shutdownPC
       >>

RestartDetachedSpawn ==
    /\ restartPC = "detached"
    /\ nextSid <= MaxSessions
    /\ LET nid == nextSid
       IN /\ nextSid' = nextSid + 1
          /\ sessions' = [sessions EXCEPT ![nid] =
                           [state |-> "live", slot |-> restartSlot, trust |-> restartTrust]]
          /\ checkoutDir' = IF restartSlot = "checkout" THEN "present" ELSE checkoutDir
          /\ restartNewSid' = nid
          /\ restartPC' = "commit"
          /\ UNCHANGED <<
               slots, active, taken, epoch, slotEpoch, prepareRootSet,
               trustReg, suspended, maintenance, shutdownDone,
               closeQueue, closeWaitsPrepare, closeWaitsRestart, closeWaitsClear,
               prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled, prepSid,
               revokePC,
               restartPrevSid, restartSlot, restartTrust,
               clearPC, clearSessions, shutdownPC
              >>

RestartCommit ==
    /\ restartPC = "commit"
    /\ restartPC' = "idle"
    /\ closeWaitsRestart' = FALSE
    /\ IF active = restartPrevSid
       THEN \* Still current: swap in restarted session, close old one in detached task
            /\ active' = restartNewSid
            /\ slots' = [slots EXCEPT ![restartSlot] = restartNewSid]
            /\ sessions' = MarkClosing({restartPrevSid})
            /\ closeQueue' = IF FixRestartTracking THEN closeQueue \cup {restartPrevSid} ELSE closeQueue
       ELSE \* Superseded: close the newly created session
            /\ sessions' = MarkClosing({restartNewSid})
            /\ closeQueue' = IF FixRestartTracking THEN closeQueue \cup {restartNewSid} ELSE closeQueue
            /\ UNCHANGED <<active, slots>>
    /\ UNCHANGED <<
        nextSid, checkoutDir, taken, epoch, slotEpoch, prepareRootSet,
        trustReg, suspended, maintenance, shutdownDone,
        closeWaitsPrepare, closeWaitsClear,
        prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled, prepSid,
        revokePC,
        restartPrevSid, restartNewSid, restartSlot, restartTrust,
        clearPC, clearSessions, shutdownPC
       >>

-----------------------------------------------------------------------------
(* 6. clearCheckouts — ExactCoordinator.swift *)
(* In CURRENT code: awaits prior close/prepare, then runs detached close +
   checkoutStore.release/removeAll WITHOUT updating closeTask or maintenance! *)

ClearBegin ==
    /\ shutdownPC = "idle"
    /\ clearPC = "idle"
    /\ epoch < MaxEpoch
    /\ slotEpoch < MaxEpoch
    /\ epoch' = epoch + 1
    /\ slotEpoch' = slotEpoch + 1
    /\ active' = 0
    /\ slots' = [s \in Slots |-> 0]
    /\ taken' = 0
    /\ prepareRootSet' = FALSE
    /\ clearSessions' = AllTrackedNow
    /\ sessions' = MarkClosing(AllTrackedNow)
    /\ closeQueue' = IF FixClearCheckoutsChain THEN closeQueue \cup AllTrackedNow ELSE closeQueue
    /\ IF prepPC /= "idle"
       THEN /\ prepCancelled' = TRUE
            /\ closeWaitsPrepare' = (prepPC \in {"detached", "commit"})
       ELSE UNCHANGED <<prepCancelled, closeWaitsPrepare>>
    /\ clearPC' = "awaitPrior"
    /\ maintenance' = IF FixClearCheckoutsChain THEN TRUE ELSE maintenance
    /\ closeWaitsClear' = IF FixClearCheckoutsChain THEN TRUE ELSE closeWaitsClear
    /\ UNCHANGED <<
        nextSid, checkoutDir, trustReg, suspended, shutdownDone,
        closeWaitsRestart,
        prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepSid,
        revokePC,
        restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
        shutdownPC
       >>

ClearAwaitPrior ==
    /\ clearPC = "awaitPrior"
    /\ CloseQueueDrained
    /\ ~closeWaitsPrepare
    /\ (~FixRestartTracking \/ ~closeWaitsRestart)
    /\ clearPC' = "executing"
    /\ UNCHANGED <<
        nextSid, sessions, checkoutDir,
        slots, active, taken, epoch, slotEpoch, prepareRootSet,
        trustReg, suspended, maintenance, shutdownDone,
        closeQueue, closeWaitsPrepare, closeWaitsRestart, closeWaitsClear,
        prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled, prepSid,
        revokePC,
        restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
        clearSessions, shutdownPC
       >>

ClearExecute ==
    /\ clearPC = "executing"
    /\ \A id \in clearSessions : sessions[id].state = "closed"
    /\ checkoutDir' = "absent"
    /\ clearSessions' = {}
    /\ clearPC' = "idle"
    /\ maintenance' = IF FixClearCheckoutsChain THEN FALSE ELSE maintenance
    /\ closeWaitsClear' = FALSE
    /\ UNCHANGED <<
        nextSid, sessions,
        slots, active, taken, epoch, slotEpoch, prepareRootSet,
        trustReg, suspended, shutdownDone,
        closeQueue, closeWaitsPrepare, closeWaitsRestart,
        prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled, prepSid,
        revokePC,
        restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
        shutdownPC
       >>

-----------------------------------------------------------------------------
(* 7. shutdown / shutdownAndWait — ExactCoordinator.swift *)

ShutdownBegin ==
    /\ shutdownPC = "idle"
    /\ epoch < MaxEpoch
    /\ slotEpoch < MaxEpoch
    /\ epoch' = epoch + 1
    /\ slotEpoch' = slotEpoch + 1
    /\ LET syncClose == IF active /= 0 THEN {active} ELSE {}
           parkedSet == AllTrackedNow \ syncClose
           s1 == [id \in SessionIDs |->
                   IF id \in syncClose THEN [sessions[id] EXCEPT !.state = "closed"]
                   ELSE IF id \in parkedSet /\ sessions[id].state = "live"
                   THEN [sessions[id] EXCEPT !.state = "closing"]
                   ELSE sessions[id]]
       IN /\ sessions' = s1
          /\ closeQueue' = closeQueue \cup parkedSet
    /\ active' = 0
    /\ slots' = [s \in Slots |-> 0]
    /\ taken' = 0
    /\ prepareRootSet' = FALSE
    /\ IF prepPC /= "idle"
       THEN /\ prepCancelled' = TRUE
            /\ closeWaitsPrepare' = (prepPC \in {"detached", "commit"})
       ELSE UNCHANGED <<prepCancelled, closeWaitsPrepare>>
    /\ shutdownPC' = "closing"
    /\ UNCHANGED <<
        nextSid, checkoutDir, trustReg, suspended, maintenance, shutdownDone,
        closeWaitsRestart, closeWaitsClear,
        prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepSid,
        revokePC,
        restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
        clearPC, clearSessions
       >>

ShutdownComplete ==
    /\ shutdownPC = "closing"
    /\ CloseQueueDrained
    /\ ~closeWaitsPrepare
    /\ (~FixRestartTracking \/ ~closeWaitsRestart)
    /\ (~FixClearCheckoutsChain \/ ~closeWaitsClear)
    /\ checkoutDir' = "absent"
    /\ shutdownPC' = "done"
    /\ shutdownDone' = TRUE
    /\ UNCHANGED <<
        nextSid, sessions,
        slots, active, taken, epoch, slotEpoch, prepareRootSet,
        trustReg, suspended, maintenance,
        closeQueue, closeWaitsPrepare, closeWaitsRestart, closeWaitsClear,
        prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled, prepSid,
        revokePC,
        restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
        clearPC, clearSessions
       >>

-----------------------------------------------------------------------------
(* 8. Background detached session.close() finishes *)

FinishClosingSession(id) ==
    /\ sessions[id].state = "closing"
    /\ sessions' = [sessions EXCEPT ![id].state = "closed"]
    /\ closeQueue' = closeQueue \ {id}
    /\ clearSessions' = clearSessions \ {id}
    /\ UNCHANGED <<
        nextSid, checkoutDir,
        slots, active, taken, epoch, slotEpoch, prepareRootSet,
        trustReg, suspended, maintenance, shutdownDone,
        closeWaitsPrepare, closeWaitsRestart, closeWaitsClear,
        prepPC, prepSlot, prepEpoch, prepSlotEpoch, prepTrust, prepCancelled, prepSid,
        revokePC,
        restartPC, restartPrevSid, restartNewSid, restartSlot, restartTrust,
        clearPC, shutdownPC
       >>

-----------------------------------------------------------------------------
(* Next-state relation *)

Next ==
    \/ Invalidate
    \/ \E s \in Slots : PrepareStart(s)
    \/ PrepareQueryTrustAndTake
    \/ PrepareDetachedWork
    \/ PrepareCommit
    \/ \E s \in Slots : ReleaseStandby(s)
    \/ RevokeBegin
    \/ RevokeStopWorkspaces
    \/ RevokeFinish
    \/ RestartStart
    \/ RestartDetachedSpawn
    \/ RestartCommit
    \/ ClearBegin
    \/ ClearAwaitPrior
    \/ ClearExecute
    \/ ShutdownBegin
    \/ ShutdownComplete
    \/ \E id \in SessionIDs : FinishClosingSession(id)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety Invariants *)

TypeOK ==
    /\ nextSid \in 1..(MaxSessions + 1)
    /\ checkoutDir \in {"absent", "present"}
    /\ active \in OptSession
    /\ taken \in OptSession
    /\ epoch \in 0..MaxEpoch
    /\ slotEpoch \in 0..MaxEpoch
    /\ trustReg \in TrustModes
    /\ suspended \in BOOLEAN
    /\ maintenance \in BOOLEAN
    /\ shutdownDone \in BOOLEAN

(* INV 1 (§8.2): After trust revocation finishes, no trusted LSP server may
   still be live or shutting down. *)
NoTrustedSessionAfterRevoke ==
    (trustReg = "safe" /\ ~suspended) =>
        \A id \in SessionIDs :
            sessions[id].state \in {"live", "closing"} => sessions[id].trust = "safe"

(* INV 2 (§7.1 / §8.4): Whenever the checkout directory is deleted, no
   checkout-slot LSP server may still be live or shutting down. *)
NoReaderOnDeletedCheckout ==
    checkoutDir = "absent" =>
        \A id \in SessionIDs :
            sessions[id].slot = "checkout" => sessions[id].state \notin {"live", "closing"}

(* INV 3 (§7.1): Once shutdownAndWait() returns, no LSP server process may
   remain live or shutting down. *)
NoLiveSessionAfterShutdown ==
    shutdownDone =>
        \A id \in SessionIDs :
            sessions[id].state \notin {"live", "closing"}

(* INV 4 (Decision 7): Every live session has a unique tracked owner — no
   leaked orphan servers. *)
NoOrphanLiveSession ==
    \A id \in SessionIDs :
        sessions[id].state = "live" =>
            \/ id = active
            \/ \E s \in Slots : slots[s] = id
            \/ id = taken
            \/ (prepPC = "commit" /\ prepSid = id)
            \/ (restartPC = "commit" /\ restartNewSid = id)

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanRevokeDuringPrepare == revokePC = "awaitClose" /\ prepPC = "detached" /\ prepTrust = "trusted"
CanWorkAfterRevoke == trustReg = "safe" /\ ~suspended /\ \E id \in SessionIDs : sessions[id].state = "live"
CanClearDuringRestart == clearPC = "awaitPrior" /\ restartPC = "commit"
CanShutDownDuringPrepare == shutdownPC = "closing" /\ prepPC = "commit"
CanReadACheckout == checkoutDir = "present" /\ active /= 0 /\ sessions[active].slot = "checkout"

=============================================================================
