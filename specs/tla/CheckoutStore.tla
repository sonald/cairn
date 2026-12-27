---------------------------- MODULE CheckoutStore ----------------------------
(*
 * Formal TLA+ model of Cairn's cross-process CheckoutStore & CheckoutRoot:
 *   Sources/CodeInsightGit/CheckoutRoot.swift
 *
 * Models:
 *   - Two OS processes (P1, P2) sharing one checkout parent directory on disk,
 *     synchronized by `siblingFileLock` (flock on parent) and per-root
 *     `cairn.lock` (flock held by live CheckoutRoot, auto-released by OS on crash).
 *   - Borrowed dependency symlinks (`node_modules -> UserWorkspace`), in-memory
 *     `installedLinks`, `git_checkout_tree(FORCE)`, crash recovery, `remove()`,
 *     `removeAll()`, `removeUnowned()`, and `beginMaintenance()`/`endMaintenance()`.
 *
 * Toggle the four Fix* constants in the .cfg file:
 *   - All FALSE : faithful to the current Swift implementation
 *   - All TRUE  : verifies the proposed fixes eliminate all counterexamples
 *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Procs,                      \* {"P1", "P2"}
    FixRootChecksMaintenance,   \* CheckoutStore.root() refuses when maintenanceDepth > 0
    FixInitCleansOrScansLinks,  \* CheckoutRoot(directory:source:) cleans dir / removes surviving symlinks
    FixUnlinkOrder,             \* unlinkBorrowed clears installedLinks ONLY AFTER unlink() succeeds
    FixStoreTracksDirectRemove  \* liveDirectories() filters holdsDirectory (or remove() only via store)

ASSUME Procs = {"P1", "P2"}

VARIABLES
    \* --- Filesystem state on disk (shared across all processes) ---
    dirExists,          \* BOOLEAN: checkout directory D exists on disk
    dirLockHolder,      \* "none" \cup Procs: kernel flock owner of D/.git/cairn.lock
    symlinkOnDisk,      \* BOOLEAN: borrowed symlink D/dep -> UserWorkspace exists on disk
    workspaceCorrupted, \* BOOLEAN: git_checkout_tree wrote through symlink into UserWorkspace!
    deletedWhileHeld,   \* BOOLEAN: D was deleted while a live process held D/.git/cairn.lock!

    \* --- Per-process CheckoutRoot / CheckoutStore state ---
    procAlive,          \* [Procs -> BOOLEAN]
    hasRootObj,         \* [Procs -> BOOLEAN]: process holds a CheckoutRoot instance for D
    holdsDirFlag,       \* [Procs -> BOOLEAN]: CheckoutRoot.lockDescriptor >= 0
    inStoreMap,         \* [Procs -> BOOLEAN]: CheckoutStore.roots[owner] contains the root
    installedLinkMem,   \* [Procs -> BOOLEAN]: CheckoutRoot.installedLinks["dep"] in RAM

    \* --- Maintenance mode on P1's CheckoutStore ---
    maintenance,        \* BOOLEAN: maintenanceDepth > 0
    claimedInMaint      \* BOOLEAN: witness that root() claimed D while maintenance = TRUE

vars == <<
    dirExists, dirLockHolder, symlinkOnDisk, workspaceCorrupted, deletedWhileHeld,
    procAlive, hasRootObj, holdsDirFlag, inStoreMap, installedLinkMem,
    maintenance, claimedInMaint
>>

-----------------------------------------------------------------------------
Init ==
    /\ dirExists = FALSE
    /\ dirLockHolder = "none"
    /\ symlinkOnDisk = FALSE
    /\ workspaceCorrupted = FALSE
    /\ deletedWhileHeld = FALSE
    /\ procAlive = [p \in Procs |-> TRUE]
    /\ hasRootObj = [p \in Procs |-> FALSE]
    /\ holdsDirFlag = [p \in Procs |-> FALSE]
    /\ inStoreMap = [p \in Procs |-> FALSE]
    /\ installedLinkMem = [p \in Procs |-> FALSE]
    /\ maintenance = FALSE
    /\ claimedInMaint = FALSE

-----------------------------------------------------------------------------
(* 1. CheckoutStore.root(owner:, source:) — L440-458 *)
(* Acquires management lock; if not held by any process, cleans D and creates
   a fresh CheckoutRoot locked via flock.
   BUG (L440-458): CURRENT CODE does NOT check `maintenanceDepth > 0`! *)
StoreAcquireRoot(p) ==
    /\ procAlive[p]
    /\ ~hasRootObj[p]
    /\ dirLockHolder = "none"
    /\ (~FixRootChecksMaintenance \/ ~maintenance)
    /\ dirExists' = TRUE
    /\ dirLockHolder' = p
    /\ symlinkOnDisk' = FALSE   \* L454 removeCheckoutIfPresent(directory) wipes old dir
    /\ hasRootObj' = [hasRootObj EXCEPT ![p] = TRUE]
    /\ holdsDirFlag' = [holdsDirFlag EXCEPT ![p] = TRUE]
    /\ inStoreMap' = [inStoreMap EXCEPT ![p] = TRUE]
    /\ installedLinkMem' = [installedLinkMem EXCEPT ![p] = FALSE]
    /\ claimedInMaint' = (claimedInMaint \/ maintenance)
    /\ UNCHANGED <<workspaceCorrupted, deletedWhileHeld, procAlive, maintenance>>

(* 2. Public CheckoutRoot(directory:source:) — L89-95 *)
(* Acquires management lock, checks !isHeld(D), then calls init(lockedDirectory:)
   WITHOUT calling removeCheckoutIfPresent(D)!
   BUG: After another process crashed leaving a borrowed symlink on disk,
   installedLinks starts EMPTY in RAM while symlinkOnDisk is still TRUE! *)
DirectInitRoot(p) ==
    /\ procAlive[p]
    /\ ~hasRootObj[p]
    /\ dirLockHolder = "none"
    /\ dirExists' = TRUE
    /\ dirLockHolder' = p
    /\ symlinkOnDisk' = IF FixInitCleansOrScansLinks THEN FALSE ELSE symlinkOnDisk
    /\ hasRootObj' = [hasRootObj EXCEPT ![p] = TRUE]
    /\ holdsDirFlag' = [holdsDirFlag EXCEPT ![p] = TRUE]
    /\ installedLinkMem' = [installedLinkMem EXCEPT ![p] = FALSE]
    /\ UNCHANGED <<workspaceCorrupted, deletedWhileHeld, procAlive, inStoreMap, maintenance, claimedInMaint>>

(* 3. CheckoutRoot.checkout(commit1, links: ["dep": ws]) — L223-328 *)
(* Commit 1 does NOT track "dep": installs borrowed symlink D/dep -> UserWorkspace *)
CheckoutInstallLink(p) ==
    /\ procAlive[p]
    /\ hasRootObj[p]
    /\ holdsDirFlag[p]
    /\ ~symlinkOnDisk
    /\ symlinkOnDisk' = TRUE
    /\ installedLinkMem' = [installedLinkMem EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<
        dirExists, dirLockHolder, workspaceCorrupted, deletedWhileHeld,
        procAlive, hasRootObj, holdsDirFlag, inStoreMap, maintenance, claimedInMaint
       >>

(* 4. CheckoutRoot.checkout(commit2, links: [:]) where commit2 TRACKS "dep/file" — L287-301 *)
(* Unlinks borrowed symlink ONLY if present in RAM `installedLinks`, then runs
   `git_checkout_tree(GIT_CHECKOUT_FORCE)`.
   If symlinkOnDisk is STILL TRUE when git_checkout_tree runs -> writes through
   symlink directly into UserWorkspace! *)
CheckoutTrackedOverDep(p, unlinkFails) ==
    /\ procAlive[p]
    /\ hasRootObj[p]
    /\ holdsDirFlag[p]
    /\ IF installedLinkMem[p]
       THEN IF unlinkFails
            THEN \* L338-349: unlink() throws!
                 \* CURRENT CODE cleared installedLinks[path] = nil BEFORE unlink()!
                 /\ installedLinkMem' =
                      IF FixUnlinkOrder THEN installedLinkMem
                      ELSE [installedLinkMem EXCEPT ![p] = FALSE]
                 /\ UNCHANGED <<symlinkOnDisk, workspaceCorrupted>>
            ELSE \* Normal unlink succeeds before git_checkout_tree
                 /\ installedLinkMem' = [installedLinkMem EXCEPT ![p] = FALSE]
                 /\ symlinkOnDisk' = FALSE
                 /\ UNCHANGED workspaceCorrupted
       ELSE \* installedLinks does not know about any symlink -> runs git_checkout_tree directly!
            /\ workspaceCorrupted' = (workspaceCorrupted \/ symlinkOnDisk)
            /\ UNCHANGED <<installedLinkMem, symlinkOnDisk>>
    /\ UNCHANGED <<
        dirExists, dirLockHolder, deletedWhileHeld,
        procAlive, hasRootObj, holdsDirFlag, inStoreMap, maintenance, claimedInMaint
       >>

(* 5. Public CheckoutRoot.remove() — L382-403 *)
(* Deletes D and closes lockDescriptor, WITHOUT removing entry from CheckoutStore.roots! *)
DirectRemoveRoot(p) ==
    /\ procAlive[p]
    /\ hasRootObj[p]
    /\ holdsDirFlag[p]
    /\ dirExists' = FALSE
    /\ dirLockHolder' = IF dirLockHolder = p THEN "none" ELSE dirLockHolder
    /\ symlinkOnDisk' = FALSE
    /\ holdsDirFlag' = [holdsDirFlag EXCEPT ![p] = FALSE]
    /\ installedLinkMem' = [installedLinkMem EXCEPT ![p] = FALSE]
    /\ inStoreMap' = IF FixStoreTracksDirectRemove
                     THEN [inStoreMap EXCEPT ![p] = FALSE]
                     ELSE inStoreMap
    /\ UNCHANGED <<workspaceCorrupted, deletedWhileHeld, procAlive, hasRootObj, maintenance, claimedInMaint>>

(* 6. CheckoutStore.release(owner:) — L461-470 *)
StoreReleaseRoot(p) ==
    /\ procAlive[p]
    /\ inStoreMap[p]
    /\ IF holdsDirFlag[p]
       THEN /\ dirExists' = FALSE
            /\ dirLockHolder' = IF dirLockHolder = p THEN "none" ELSE dirLockHolder
            /\ symlinkOnDisk' = FALSE
            /\ holdsDirFlag' = [holdsDirFlag EXCEPT ![p] = FALSE]
       ELSE UNCHANGED <<dirExists, dirLockHolder, symlinkOnDisk, holdsDirFlag>>
    /\ inStoreMap' = [inStoreMap EXCEPT ![p] = FALSE]
    /\ hasRootObj' = [hasRootObj EXCEPT ![p] = FALSE]
    /\ installedLinkMem' = [installedLinkMem EXCEPT ![p] = FALSE]
    /\ UNCHANGED <<workspaceCorrupted, deletedWhileHeld, procAlive, maintenance, claimedInMaint>>

(* 7. CheckoutStore.removeAll() / removeUnowned() — L487-507 *)
(* Under management lock: checks isHeld(D); deletes D ONLY if flock is free. *)
StoreRemoveAllOrUnowned(p) ==
    /\ procAlive[p]
    /\ dirExists
    /\ dirLockHolder = "none"
    /\ dirExists' = FALSE
    /\ symlinkOnDisk' = FALSE
    /\ deletedWhileHeld' = (deletedWhileHeld \/ (dirLockHolder /= "none"))
    /\ UNCHANGED <<
        dirLockHolder, workspaceCorrupted,
        procAlive, hasRootObj, holdsDirFlag, inStoreMap, installedLinkMem,
        maintenance, claimedInMaint
       >>

(* 8. beginMaintenance() / endMaintenance() — L548-558 *)
ToggleMaintenance ==
    /\ maintenance' = ~maintenance
    /\ UNCHANGED <<
        dirExists, dirLockHolder, symlinkOnDisk, workspaceCorrupted, deletedWhileHeld,
        procAlive, hasRootObj, holdsDirFlag, inStoreMap, installedLinkMem, claimedInMaint
       >>

(* 9. Process Crash (SIGKILL / power loss) *)
(* Kernel automatically closes all fds -> releases flock on D/.git/cairn.lock,
   leaving directory D and any borrowed symlinks intact on disk! *)
ProcessCrash(p) ==
    /\ procAlive[p]
    /\ procAlive' = [procAlive EXCEPT ![p] = FALSE]
    /\ dirLockHolder' = IF dirLockHolder = p THEN "none" ELSE dirLockHolder
    /\ hasRootObj' = [hasRootObj EXCEPT ![p] = FALSE]
    /\ holdsDirFlag' = [holdsDirFlag EXCEPT ![p] = FALSE]
    /\ inStoreMap' = [inStoreMap EXCEPT ![p] = FALSE]
    /\ installedLinkMem' = [installedLinkMem EXCEPT ![p] = FALSE]
    /\ UNCHANGED <<dirExists, symlinkOnDisk, workspaceCorrupted, deletedWhileHeld, maintenance, claimedInMaint>>

-----------------------------------------------------------------------------
Next ==
    \/ \E p \in Procs : StoreAcquireRoot(p)
    \/ \E p \in Procs : DirectInitRoot(p)
    \/ \E p \in Procs : CheckoutInstallLink(p)
    \/ \E p \in Procs, fail \in BOOLEAN : CheckoutTrackedOverDep(p, fail)
    \/ \E p \in Procs : DirectRemoveRoot(p)
    \/ \E p \in Procs : StoreReleaseRoot(p)
    \/ \E p \in Procs : StoreRemoveAllOrUnowned(p)
    \/ ToggleMaintenance
    \/ \E p \in Procs : ProcessCrash(p)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety Invariants *)

(* INV 1 (CheckoutRoot.swift:219): Checkout must NEVER write through a borrowed
   symlink into the user's workspace! *)
NoWorkspaceWriteThrough == ~workspaceCorrupted

(* INV 2 (CheckoutRoot.swift:484): Directory must NEVER be deleted while a live
   process holds its flock. *)
NoDeleteWhileHeld == ~deletedWhileHeld

(* INV 3 (CheckoutRoot.swift:539-541): No fresh root may be claimed while
   maintenance mode is active. *)
NoClaimDuringMaintenance == ~claimedInMaint

(* INV 4 (CheckoutRoot.swift:472-482): Every entry reported by
   CheckoutStore.liveDirectories() must actually hold an existing directory. *)
StoreLiveMapAccurate ==
    \A p \in Procs : inStoreMap[p] => (holdsDirFlag[p] /\ dirExists)

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanInheritALink == symlinkOnDisk /\ dirLockHolder = "none"
CanMaintainWhileHeld == maintenance /\ dirLockHolder /= "none"
CanOutliveTheOther == \E p, q \in Procs : ~procAlive[p] /\ dirLockHolder = q /\ symlinkOnDisk

=============================================================================
