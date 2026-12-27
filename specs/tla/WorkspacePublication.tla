------------------------- MODULE WorkspacePublication -------------------------
(*
 * Formal TLA+ model of how a window publishes the version it shows:
 *   Sources/CodeInsightAppModel/AppModel.swift (openProject, switchSnapshot,
 *   refreshIndex, snapshotLoadTask, refreshIndexDidFail, replayAcrossVersions,
 *   openStrictBookmarkAcrossSnapshots, switchFeatureSelection, closeProject)
 *
 * Opening, switching, refreshing and jumping to another version each capture a
 * snapshot in a task and publish it in stages between suspension points: the
 * file tree and text (first paint), the cached index, then the full index. Any
 * stage may fail, and the user may start something else before it is over. One
 * step here is one stretch that the main actor runs without suspending.
 *
 * Left out: a second project root, the comparison pane, session restore (it
 * drives openProject and switchSnapshot), opening a file inside one version (it
 * drops a replay in flight, as a newer jump does) and the Exact sessions
 * themselves, which ExactCoordinator.tla models.
 *
 * WorkspaceTrace.tla checks recorded runs of the real AppModel against this model.
 *
 * Toggle the five Fix* constants in the .cfg file:
 *   - All FALSE : the implementation without these protections
 *   - All TRUE  : the current implementation
 *)
EXTENDS Naturals

CONSTANTS
    MaxOps,                 \* User operations in one behaviour
    FixRejectStale,         \* A result is dropped once the generation moved on
    FixJumpEndsRefresh,     \* A jump that replaces the workspace ends a refresh in flight
    FixRestoreRemote,       \* A failed refresh also restores the capture remote analysis reads
    FixReportPartial,       \* A bookmark jump whose full index fails says so
    FixPaintEndsReplay      \* First paint is a navigation: it drops a replay in flight

Revisions == {"worktree", "commit"}
None == [op |-> 0, rev |-> "none"]

VARIABLES
    remoteProject,  \* BOOLEAN: the project is a remote directory, which has no commits
    ops,            \* 0..MaxOps: operations so far; also names the snapshot an operation captures
    gen,            \* 0..MaxOps*2: AppModel.generation
    state,          \* "empty" | "indexing" | "ready" | "browsing" | "failed": projectState
    phase,          \* "none" | "firstPaint" | "cached" | "full": snapshotPhase
    rev,            \* Revisions: the revision the picker shows
    languages,      \* BOOLEAN: projectLanguages is not empty
    shown,          \* Snapshot of the file tree, the text search and the document source
    sessions,       \* Snapshot of the index sessions, or None
    remote,         \* Snapshot that remote analysis reads (remoteWorktree), or None
    refreshing,     \* BOOLEAN: isRefreshingIndex
    restore,        \* What a failed refresh goes back to (refreshRestoreState)
    notice,         \* BOOLEAN: the status bar says that indexing failed and offers a refresh
    tasks           \* Set of [op, gen, kind, rev, step, languages]: tasks in flight

workspace == <<state, phase, rev, languages, shown, sessions, remote, refreshing, restore, notice>>
vars == <<remoteProject, ops, gen, workspace, tasks>>

NoRestore == [valid |-> FALSE]

Init ==
    /\ remoteProject \in BOOLEAN
    /\ ops = 0
    /\ gen = 0
    /\ state = "empty"
    /\ phase = "none"
    /\ rev = "worktree"
    /\ languages = FALSE
    /\ shown = None
    /\ sessions = None
    /\ remote = None
    /\ refreshing = FALSE
    /\ restore = NoRestore
    /\ notice = FALSE
    /\ tasks = {}

-----------------------------------------------------------------------------
(* User operations. Each takes a new number; all but the start of a jump advance
   the generation, which also makes every task in flight stale. *)

Task(kind, r, g) ==
    [op |-> ops + 1, gen |-> g, kind |-> kind, rev |-> r, step |-> "capture",
     languages |-> languages]

NextOp == ops < MaxOps /\ ops' = ops + 1

EndRefresh ==
    /\ refreshing' = FALSE
    /\ restore' = NoRestore
    /\ notice' = FALSE

Open ==
    /\ NextOp
    /\ gen' = gen + 1
    /\ state' = "indexing"
    /\ phase' = "none"
    /\ rev' = "worktree"
    /\ languages' = FALSE
    /\ shown' = None
    /\ sessions' = None
    /\ EndRefresh
    /\ tasks' = tasks \cup {Task("load", "worktree", gen + 1)}
    /\ UNCHANGED <<remoteProject, remote>>

(* The tree of the previous version stays until first paint. *)
Switch(r) ==
    /\ NextOp
    /\ state /= "empty"
    /\ remoteProject => r = "worktree"
    /\ gen' = gen + 1
    /\ state' = "indexing"
    /\ phase' = "none"
    /\ rev' = r
    /\ sessions' = None
    /\ EndRefresh
    /\ tasks' = tasks \cup {Task("load", r, gen + 1)}
    /\ UNCHANGED <<remoteProject, languages, shown, remote>>

(* A refresh of a refresh keeps the state from before the first one. *)
Refresh ==
    /\ NextOp
    /\ state \in {"ready", "browsing"}
    /\ gen' = gen + 1
    /\ refreshing' = TRUE
    /\ notice' = FALSE
    /\ restore' = IF restore.valid THEN restore
                  ELSE [valid |-> TRUE, ready |-> state = "ready", phase |-> phase,
                        languages |-> languages, shown |-> shown, sessions |-> sessions,
                        remote |-> remote]
    /\ sessions' = None
    /\ phase' = "none"
    /\ state' = "indexing"
    /\ tasks' = tasks \cup {Task("refresh", rev, gen + 1)}
    /\ UNCHANGED <<remoteProject, rev, languages, shown, remote>>

(* Back or forward to another version (replay), or a bookmark in one. The
   workspace stays as it is until the target is ready; a newer jump of the same
   kind replaces an older one. *)
JumpBegin(kind, r) ==
    /\ NextOp
    /\ shown /= None
    /\ remoteProject => kind = "replay" /\ r = "worktree"
    /\ kind = "bookmark" => languages
    /\ tasks' = {t \in tasks : t.kind /= kind} \cup {Task(kind, r, gen)}
    /\ UNCHANGED <<remoteProject, gen, workspace>>

SwitchFeatures ==
    /\ NextOp
    /\ state = "ready"
    /\ phase = "full"
    /\ gen' = gen + 1
    /\ UNCHANGED <<remoteProject, workspace, tasks>>

Close ==
    /\ NextOp
    /\ state /= "empty"
    /\ gen' = gen + 1
    /\ state' = "empty"
    /\ phase' = "none"
    /\ rev' = "worktree"
    /\ languages' = FALSE
    /\ shown' = None
    /\ sessions' = None
    /\ remote' = None
    /\ EndRefresh
    /\ UNCHANGED <<remoteProject, tasks>>

-----------------------------------------------------------------------------
(* Tasks *)

Current(t) == ~FixRejectStale \/ t.gen = gen      \* canPublishWorkspaceResult
Snapshot(t) == [op |-> t.op, rev |-> t.rev]
Remove(t) == tasks' = tasks \ {t}
Advance(t, step) == tasks' = (tasks \ {t}) \cup {[t EXCEPT !.step = step]}

DropStale(t) ==
    /\ ~Current(t)
    /\ Remove(t)
    /\ UNCHANGED <<remoteProject, ops, gen, workspace>>

(* publishFirstPaint: a commit leaves the remote capture alone. *)
Paint(t) ==
    /\ shown' = Snapshot(t)
    /\ remote' = IF remoteProject /\ t.rev = "worktree" THEN Snapshot(t) ELSE remote

(* First paint moves the navigation token, or replays the pending position, and
   either way a replay that started before it no longer installs. *)
AfterPaint == {u \in tasks : ~(FixPaintEndsReplay /\ u.kind = "replay")}

(* A worktree capture decides the language set; a commit keeps it. Without
   languages the project is browse-only and the load is over. *)
LoadCaptured(t) ==
    /\ t.kind \in {"load", "refresh"}
    /\ t.step = "capture"
    /\ Current(t)
    /\ Paint(t)
    /\ IF t.rev = "worktree" THEN languages' \in BOOLEAN ELSE UNCHANGED languages
    /\ IF languages'
       THEN /\ phase' = "firstPaint"
            /\ tasks' = (AfterPaint \ {t}) \cup {[t EXCEPT !.step = "prepare"]}
            /\ UNCHANGED <<state, sessions, refreshing, restore, notice>>
       ELSE /\ phase' = "full"
            /\ state' = "browsing"
            /\ sessions' = None
            /\ tasks' = AfterPaint \ {t}
            /\ IF t.kind = "refresh" THEN EndRefresh
               ELSE UNCHANGED <<refreshing, restore, notice>>
    /\ UNCHANGED <<remoteProject, ops, gen, rev>>

LoadPrepared(t) ==
    /\ t.kind \in {"load", "refresh"}
    /\ t.step = "prepare"
    /\ Current(t)
    /\ sessions' = Snapshot(t)
    /\ phase' = "cached"
    /\ state' = "ready"
    /\ Advance(t, "complete")
    /\ UNCHANGED <<remoteProject, ops, gen, rev, languages, shown, remote, refreshing,
                   restore, notice>>

(* The last stage of a load, and of a bookmark jump that already installed. *)
Completed(t) ==
    /\ t.kind \in {"load", "refresh", "rest"}
    /\ t.step = "complete"
    /\ Current(t)
    /\ sessions' = Snapshot(t)
    /\ phase' = "full"
    /\ state' = "ready"
    /\ Remove(t)
    /\ IF t.kind = "refresh" THEN EndRefresh ELSE UNCHANGED <<refreshing, restore, notice>>
    /\ UNCHANGED <<remoteProject, ops, gen, rev, languages, shown, remote>>

LoadFails(t) ==
    /\ t.kind = "load"
    /\ Current(t)
    /\ state' = "failed"
    /\ sessions' = None
    /\ Remove(t)
    /\ UNCHANGED <<remoteProject, ops, gen, phase, rev, languages, shown, remote, refreshing,
                   restore, notice>>

(* refreshIndexDidFail *)
RefreshFails(t) ==
    /\ t.kind = "refresh"
    /\ Current(t)
    /\ refreshing' = FALSE
    /\ notice' = TRUE
    /\ restore' = NoRestore
    /\ Remove(t)
    /\ IF restore.valid
       THEN /\ languages' = restore.languages
            /\ sessions' = restore.sessions
            /\ phase' = restore.phase
            /\ shown' = restore.shown
            /\ remote' = IF FixRestoreRemote THEN restore.remote ELSE remote
            /\ state' = IF restore.ready THEN "ready"
                        ELSE IF ~restore.languages THEN "browsing" ELSE state
       ELSE UNCHANGED <<languages, sessions, phase, shown, remote, state>>
    /\ UNCHANGED <<remoteProject, ops, gen, rev>>

JumpEndsRefresh ==
    IF FixJumpEndsRefresh THEN EndRefresh ELSE UNCHANGED <<refreshing, restore, notice>>

(* replayAcrossVersions prepared everything; it installs in one step. Sessions
   have to match the languages of now, but a browse-only replay has none. *)
ReplayInstalls(t) ==
    /\ t.kind = "replay"
    /\ Current(t)
    /\ t.languages => languages
    /\ gen' = gen + 1
    /\ rev' = t.rev
    /\ Paint(t)
    /\ phase' = "full"
    /\ state' = IF t.languages THEN "ready" ELSE "browsing"
    /\ sessions' = IF t.languages THEN Snapshot(t) ELSE None
    /\ JumpEndsRefresh
    /\ Remove(t)
    /\ UNCHANGED <<remoteProject, ops, languages>>

(* openStrictBookmarkAcrossSnapshots shows the cached index and leaves the full
   one to a second task. *)
BookmarkInstalls(t) ==
    /\ t.kind = "bookmark"
    /\ Current(t)
    /\ languages
    /\ gen' = gen + 1
    /\ rev' = t.rev
    /\ shown' = Snapshot(t)
    /\ sessions' = Snapshot(t)
    /\ phase' = "cached"
    /\ state' = "ready"
    /\ JumpEndsRefresh
    /\ tasks' = (tasks \ {t}) \cup
                {[t EXCEPT !.kind = "rest", !.gen = gen + 1, !.step = "complete"]}
    /\ UNCHANGED <<remoteProject, ops, languages, remote>>

(* A jump that fails leaves the workspace alone and says why. *)
JumpFails(t) ==
    /\ t.kind \in {"replay", "bookmark"}
    /\ Current(t)
    /\ Remove(t)
    /\ UNCHANGED <<remoteProject, ops, gen, workspace>>

(* The cached index stays readable. *)
RestFails(t) ==
    /\ t.kind = "rest"
    /\ Current(t)
    /\ Remove(t)
    /\ notice' = (notice \/ FixReportPartial)
    /\ UNCHANGED <<remoteProject, ops, gen, state, phase, rev, languages, shown, sessions,
                   remote, refreshing, restore>>

TaskStep ==
    \E t \in tasks :
        \/ DropStale(t)
        \/ LoadCaptured(t)
        \/ LoadPrepared(t)
        \/ Completed(t)
        \/ LoadFails(t)
        \/ RefreshFails(t)
        \/ ReplayInstalls(t)
        \/ BookmarkInstalls(t)
        \/ JumpFails(t)
        \/ RestFails(t)

-----------------------------------------------------------------------------
Next ==
    \/ Open
    \/ \E r \in Revisions : Switch(r)
    \/ Refresh
    \/ \E kind \in {"replay", "bookmark"}, r \in Revisions : JumpBegin(kind, r)
    \/ SwitchFeatures
    \/ Close
    \/ TaskStep

(* Captures and indexing end, one way or the other. Every task step uses up a
   stage, so weak fairness of all of them together brings each task to its end. *)
Spec == Init /\ [][Next]_vars /\ WF_vars(TaskStep)

-----------------------------------------------------------------------------
(* Safety *)

(* Whatever the user can query belongs to one snapshot, of the revision shown. *)
OneSnapshot ==
    /\ state \in {"ready", "browsing"} =>
        /\ shown.rev = rev
        /\ remoteProject => remote = shown
    /\ state = "ready" => sessions = shown
    /\ state = "browsing" => sessions = None

(* A project is browse-only exactly when it has no languages. *)
BrowsingMatchesLanguages ==
    /\ state = "ready" => languages
    /\ state = "browsing" => ~languages

(* A closed window stays closed. *)
ClosedStaysEmpty == state = "empty" => shown = None /\ sessions = None /\ remote = None

(* Liveness *)

(* Indexing ends in something the user can read, or in a failure they see. *)
LoadingEnds == state = "indexing" ~> state /= "indexing"

(* A partial index becomes full, or the user learns that it will not. *)
PartialIndexIsTemporary ==
    phase \in {"firstPaint", "cached"} ~> (phase \in {"none", "full"} \/ state = "failed" \/ notice)

(* A refresh ends; session checkpoints are suspended while it lasts. *)
RefreshEnds == refreshing ~> ~refreshing

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanOvertakeATask == \E task \in tasks : task.gen < gen
CanFailARefresh == state = "ready" /\ notice
CanBrowse == state = "browsing"
CanReadARemoteProject == remoteProject /\ state = "ready" /\ phase = "full"
CanJumpDuringARefresh == refreshing /\ \E task \in tasks : task.kind \in {"replay", "bookmark"} /\ task.gen = gen

=============================================================================
