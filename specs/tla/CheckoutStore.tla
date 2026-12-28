---------------------------- MODULE CheckoutStore ----------------------------
(*
 * Cairn's own checkout directories: CheckoutRoot and CheckoutStore in
 * Sources/CodeInsightGit/CheckoutRoot.swift.
 *
 * Models:
 *   - Cairn processes that share one checkout parent. Each has a CheckoutStore with one
 *     directory per window owner; nothing keeps two of them from naming the same directory.
 *   - The management lock (`siblingFileLock`, a flock beside the parent) under which every
 *     directory is claimed and deleted. Looking who holds a directory and acting on it are two
 *     steps here, so only the lock keeps others out in between.
 *   - The lease (flock on .git/cairn.lock) that a live CheckoutRoot has on its directory. The
 *     system drops it when the process dies.
 *   - Roots that outlive their lease: a window may still use a root that was removed or replaced
 *     when somebody else has the directory.
 *   - Links into the user's workspace (`node_modules`), what the root remembers of them, and
 *     checkouts of commits that track files at the same path.
 *   - Maintenance, which each store counts in memory: it holds off its own process only.
 *
 * Left out: more than one link, a link whose target changes, and what is in the files.
 *
 * Each Fix* constant is a protection in the code. All are TRUE in CheckoutStore_Fixed.cfg, which
 * is the code as it is; without any one of them a property below breaks.
 * CheckoutTrace.tla checks recorded runs of the real classes against this module.
 *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Procs,                      \* the processes
    Dirs,                       \* the directories under the parent
    MaxDepth,                   \* how many maintenances of one store may overlap
    FixManagementLock,          \* claiming and deleting wait for the management lock
    FixCleanupSparesHeld,       \* removeAll() and removeUnowned() look who holds a directory
    FixRootChecksMaintenance,   \* CheckoutStore.root() refuses during maintenance
    FixInitCleansOrScansLinks,  \* claiming a directory deletes what was left in it
    FixUnlinkOrder,             \* unlinkBorrowed() forgets a link only after unlink() succeeds
    FixStoreTracksDirectRemove, \* liveDirectories() leaves out roots that let go
    FixRetiredRootsLetGo        \* a root without its lease neither checks out nor deletes

VARIABLES
    \* --- On disk ---
    exists,     \* [Dirs -> BOOLEAN]
    link,       \* [Dirs -> BOOLEAN]: the directory has a link into the user's workspace
    owner,      \* [Dirs -> Procs \cup {"none"}]: whose live root has the lease
    corrupted,  \* BOOLEAN: a checkout wrote through a link into the user's workspace
    lost,       \* BOOLEAN: a directory was deleted while a live root had its lease

    \* --- In the processes ---
    direct,     \* [Dirs -> BOOLEAN]: the live root was made without a store
    known,      \* [Dirs -> BOOLEAN]: installedLinks of the live root has the link
    entries,    \* [Procs -> SUBSET Dirs]: CheckoutStore.roots
    retired,    \* [Procs -> SUBSET Dirs]: the process has a root that let go of this directory
    depth,      \* [Procs -> Nat]: maintenanceDepth
    busy        \* [Procs -> what the process does under the management lock]

disk == <<exists, link, owner, corrupted, lost>>
memory == <<direct, known, entries, retired, depth, busy>>
vars == <<disk, memory>>

Idle == [op |-> "none", dirs |-> {}]
StoreOps == {"claim", "release", "sweep", "clear"}

Init ==
    /\ exists = [d \in Dirs |-> FALSE]
    /\ link = [d \in Dirs |-> FALSE]
    /\ owner = [d \in Dirs |-> "none"]
    /\ corrupted = FALSE
    /\ lost = FALSE
    /\ direct = [d \in Dirs |-> FALSE]
    /\ known = [d \in Dirs |-> FALSE]
    /\ entries = [p \in Procs |-> {}]
    /\ retired = [p \in Procs |-> {}]
    /\ depth = [p \in Procs |-> 0]
    /\ busy = [p \in Procs |-> Idle]

-----------------------------------------------------------------------------

(* p gets the management lock. *)
Starts(p, op, dirs) ==
    /\ busy[p] = Idle
    /\ FixManagementLock => \A q \in Procs : busy[q] = Idle
    /\ busy' = [busy EXCEPT ![p] = [op |-> op, dirs |-> dirs]]

Does(p, op) == busy[p].op = op /\ busy' = [busy EXCEPT ![p] = Idle]

StoreRootOf(p, d) == owner[d] = p /\ ~direct[d]

(* The root that has the lease of d gives it up. *)
LetsGo(p, d) ==
    /\ owner' = [owner EXCEPT ![d] = "none"]
    /\ direct' = [direct EXCEPT ![d] = FALSE]
    /\ known' = [known EXCEPT ![d] = FALSE]
    /\ retired' = [retired EXCEPT ![p] = @ \cup {d}]

(* Deletes directories; the deletion of those in `left` failed, perhaps halfway. *)
Deletes(dirs, left) ==
    /\ exists' = [d \in Dirs |-> exists[d] /\ (d \in dirs => d \in left)]
    /\ \E unlinked \in SUBSET left :
        link' = [d \in Dirs |-> link[d] /\ (d \in dirs => d \in left \ unlinked)]
    /\ lost' = (lost \/ \E d \in dirs : owner[d] /= "none")

-----------------------------------------------------------------------------

(* CheckoutStore.root(owner:source:): nobody has the directory, or the store's own root there is
   for another repository, and is given up first. *)
ClaimBegins(p, d) ==
    /\ FixRootChecksMaintenance => depth[p] = 0
    /\ Starts(p, "claim", {d})
    /\ \/ owner[d] = "none" /\ UNCHANGED <<owner, direct, known, retired>>
       \/ StoreRootOf(p, d) /\ LetsGo(p, d)
    /\ entries' = [entries EXCEPT ![p] = @ \ {d}]
    /\ UNCHANGED <<exists, link, corrupted, lost, depth>>

(* root(owner:source:) when somebody else has the directory: only an old entry goes. *)
ClaimRefused(p, d) ==
    /\ FixRootChecksMaintenance => depth[p] = 0
    /\ owner[d] /= "none" /\ ~StoreRootOf(p, d)
    /\ FixManagementLock => \A q \in Procs : busy[q] = Idle
    /\ entries' = [entries EXCEPT ![p] = @ \ {d}]
    /\ UNCHANGED <<disk, direct, known, retired, depth, busy>>

(* CheckoutRoot(directory:source:) *)
DirectClaimBegins(p, d) ==
    /\ Starts(p, "claimDirect", {d})
    /\ owner[d] = "none"
    /\ UNCHANGED <<disk, direct, known, entries, retired, depth>>

(* What was there is deleted, a new repository is made, and its lease taken. *)
ClaimEnds(p, d) ==
    /\ busy[p].dirs = {d}
    /\ Does(p, "claim") \/ Does(p, "claimDirect")
    /\ owner[d] = "none"
    /\ owner' = [owner EXCEPT ![d] = p]
    /\ exists' = [exists EXCEPT ![d] = TRUE]
    /\ link' = [link EXCEPT ![d] = @ /\ ~FixInitCleansOrScansLinks]
    /\ direct' = [direct EXCEPT ![d] = busy[p].op = "claimDirect"]
    /\ known' = [known EXCEPT ![d] = FALSE]
    /\ entries' = [entries EXCEPT ![p] = IF busy[p].op = "claim" THEN @ \cup {d} ELSE @]
    /\ UNCHANGED <<corrupted, lost, retired, depth>>

(* The old contents could not be deleted, or the repository not be made. *)
ClaimFails(p, d) ==
    /\ busy[p].dirs = {d}
    /\ Does(p, "claim") \/ Does(p, "claimDirect")
    /\ \E there, linked \in BOOLEAN :
        /\ linked => there /\ link[d]
        /\ exists' = [exists EXCEPT ![d] = there]
        /\ link' = [link EXCEPT ![d] = linked]
    /\ UNCHANGED <<owner, corrupted, lost, direct, known, entries, retired, depth>>

-----------------------------------------------------------------------------

(* CheckoutRoot.checkout(commit:links:). `tracks`: the commit has files where the link would be;
   `links`: the link is wanted; `blocked`: something else is in its place. *)
Checkout(p, d, tracks, links, blocked) ==
    LET wanted == links /\ ~tracks
        stays == link[d] /\ ~(known[d] /\ ~wanted)
        installs == wanted /\ ~stays /\ ~blocked
    IN  /\ owner[d] = p
        /\ corrupted' = (corrupted \/ (tracks /\ stays))
        /\ link' = [link EXCEPT ![d] = stays \/ installs]
        /\ known' = [known EXCEPT ![d] = (known[d] /\ wanted) \/ installs]
        /\ UNCHANGED <<exists, owner, lost, direct, entries, retired, depth, busy>>

(* unlink() or a later step fails: what is on disk stays. *)
CheckoutFails(p, d) ==
    /\ owner[d] = p
    /\ known' = [known EXCEPT ![d] = @ /\ FixUnlinkOrder]
    /\ UNCHANGED <<disk, direct, entries, retired, depth, busy>>

(* A root that let go still checks out a commit that tracks files where the link is. *)
RetiredCheckout(p, d) ==
    /\ ~FixRetiredRootsLetGo
    /\ d \in retired[p]
    /\ corrupted' = (corrupted \/ link[d])
    /\ UNCHANGED <<exists, link, owner, lost, memory>>

-----------------------------------------------------------------------------

(* CheckoutRoot.remove() and CheckoutStore.release(owner:). The deletion may take .git/cairn.lock
   first; from then on nobody sees the lease. *)
RemoveBegins(p, d) ==
    /\ owner[d] = p
    /\ Starts(p, "remove", {d})
    /\ LetsGo(p, d)
    /\ UNCHANGED <<exists, link, corrupted, lost, entries, depth>>

ReleaseBegins(p, d) ==
    /\ StoreRootOf(p, d)
    /\ Starts(p, "release", {d})
    /\ LetsGo(p, d)
    /\ entries' = [entries EXCEPT ![p] = @ \ {d}]
    /\ UNCHANGED <<exists, link, corrupted, lost, depth>>

(* release(owner:) of a root that let go before *)
ReleaseForgets(p, d) ==
    /\ d \in entries[p] /\ ~StoreRootOf(p, d)
    /\ entries' = [entries EXCEPT ![p] = @ \ {d}]
    /\ UNCHANGED <<disk, direct, known, retired, depth, busy>>

RemoveEnds(p, left) ==
    /\ Does(p, "remove") \/ Does(p, "release")
    /\ left \subseteq busy[p].dirs
    /\ Deletes(busy[p].dirs, left)
    /\ UNCHANGED <<owner, corrupted, direct, known, entries, retired, depth>>

(* A root that let go deletes the directory anyway, whoever has it now. *)
RetiredRemove(p, d) ==
    /\ ~FixRetiredRootsLetGo
    /\ d \in retired[p]
    /\ Deletes({d}, {})
    /\ UNCHANGED <<owner, corrupted, memory>>

(* The last reference to a root that no store has goes away: the lease ends, the files stay. *)
Drop(p, d) ==
    /\ owner[d] = p /\ direct[d]
    /\ owner' = [owner EXCEPT ![d] = "none"]
    /\ direct' = [direct EXCEPT ![d] = FALSE]
    /\ known' = [known EXCEPT ![d] = FALSE]
    /\ UNCHANGED <<exists, link, corrupted, lost, entries, retired, depth, busy>>

-----------------------------------------------------------------------------

Unheld == {d \in Dirs : exists[d] /\ (FixCleanupSparesHeld => owner[d] = "none")}

(* CheckoutStore.removeUnowned() *)
SweepBegins(p) ==
    /\ Starts(p, "sweep", Unheld)
    /\ UNCHANGED <<disk, direct, known, entries, retired, depth>>

(* CheckoutStore.removeAll(): refused when anybody has a directory. *)
ClearBegins(p) ==
    /\ \A d \in Dirs : exists[d] => d \in Unheld
    /\ Starts(p, "clear", Unheld)
    /\ UNCHANGED <<disk, direct, known, entries, retired, depth>>

CleanupEnds(p, left) ==
    /\ Does(p, "sweep") \/ Does(p, "clear")
    /\ left \subseteq busy[p].dirs
    /\ Deletes(busy[p].dirs, left)
    /\ UNCHANGED <<owner, corrupted, direct, known, entries, retired, depth>>

-----------------------------------------------------------------------------

(* Both wait for the store's lock, which the store's other operations hold to their end. *)
BeginMaintenance(p) ==
    /\ busy[p].op \notin StoreOps
    /\ depth[p] < MaxDepth
    /\ depth' = [depth EXCEPT ![p] = @ + 1]
    /\ UNCHANGED <<disk, direct, known, entries, retired, busy>>

EndMaintenance(p) ==
    /\ busy[p].op \notin StoreOps
    /\ depth[p] > 0
    /\ depth' = [depth EXCEPT ![p] = @ - 1]
    /\ UNCHANGED <<disk, direct, known, entries, retired, busy>>

(* The process dies at any moment, and starts again: its locks are gone, its files are not. *)
Crash(p) ==
    /\ owner' = [d \in Dirs |-> IF owner[d] = p THEN "none" ELSE owner[d]]
    /\ direct' = [d \in Dirs |-> direct[d] /\ owner[d] /= p]
    /\ known' = [d \in Dirs |-> known[d] /\ owner[d] /= p]
    /\ entries' = [entries EXCEPT ![p] = {}]
    /\ retired' = [retired EXCEPT ![p] = {}]
    /\ depth' = [depth EXCEPT ![p] = 0]
    /\ busy' = [busy EXCEPT ![p] = Idle]
    /\ UNCHANGED <<exists, link, corrupted, lost>>

-----------------------------------------------------------------------------
Next ==
    \E p \in Procs :
        \/ \E d \in Dirs :
            \/ ClaimBegins(p, d)
            \/ ClaimRefused(p, d)
            \/ DirectClaimBegins(p, d)
            \/ ClaimEnds(p, d)
            \/ ClaimFails(p, d)
            \/ \E tracks, links, blocked \in BOOLEAN : Checkout(p, d, tracks, links, blocked)
            \/ CheckoutFails(p, d)
            \/ RetiredCheckout(p, d)
            \/ RemoveBegins(p, d)
            \/ ReleaseBegins(p, d)
            \/ ReleaseForgets(p, d)
            \/ RetiredRemove(p, d)
            \/ Drop(p, d)
        \/ \E left \in SUBSET Dirs : RemoveEnds(p, left)
        \/ SweepBegins(p)
        \/ ClearBegins(p)
        \/ \E left \in SUBSET Dirs : CleanupEnds(p, left)
        \/ BeginMaintenance(p)
        \/ EndMaintenance(p)
        \/ Crash(p)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* A checkout never writes through a link into the user's workspace. *)
NoWorkspaceWriteThrough == ~corrupted

(* No directory is deleted while a live root has it. *)
NoDeleteWhileHeld == ~lost

(* No directory is claimed through a store that is under maintenance. *)
NoClaimDuringMaintenance == \A p \in Procs : busy[p].op = "claim" => depth[p] = 0

(* What CheckoutStore.liveDirectories() reports is there, and is the store's. *)
Live(p) == {d \in entries[p] : FixStoreTracksDirectRemove => StoreRootOf(p, d)}
StoreLiveMapAccurate == \A p \in Procs : \A d \in Live(p) : exists[d] /\ StoreRootOf(p, d)

(* A live root remembers every link in its directory. *)
LinksAreKnown == \A d \in Dirs : owner[d] /= "none" => known[d] = link[d]

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanInheritALink == \E d \in Dirs : link[d] /\ owner[d] = "none"
CanMaintainWhileHeld == \E p \in Procs, d \in Dirs : depth[p] > 0 /\ owner[d] /= "none"
CanClaimDuringAnothersMaintenance ==
    \E p, q \in Procs : busy[p].op = "claim" /\ depth[q] > 0
CanOutliveTheLease ==
    \E p, q \in Procs, d \in Dirs : p /= q /\ d \in retired[p] /\ owner[d] = q /\ link[d]
CanClaimAgain == \E p \in Procs, d \in Dirs : d \in retired[p] /\ StoreRootOf(p, d)
CanCleanBesideALiveRoot ==
    \E p \in Procs, d \in Dirs : busy[p].op = "sweep" /\ busy[p].dirs /= {} /\ owner[d] /= "none"

=============================================================================
