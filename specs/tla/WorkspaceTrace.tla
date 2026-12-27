--------------------------- MODULE WorkspaceTrace ---------------------------
(*
 * Checks recorded runs of the real AppModel (AppModel.swift) against WorkspacePublication.tla.
 *
 * WorkspaceTraceTests.swift does what a user can do, at random, and decides when each capture
 * and each stage of an index returns, and whether it fails. It writes down both, and after every
 * step what the window shows: nearly every variable of the model. scripts/check-traces.py turns
 * the runs into WorkspaceTraceData.tla and runs TLC, which looks for a behaviour of the model
 * that shows the same. What a task does with a result was not recorded; TLC fills it in. If
 * there is no such behaviour, the code did something the model does not allow: one of the two is
 * wrong.
 *)
EXTENDS WorkspacePublication, Sequences, TLC

(* Remote: Seq of BOOLEAN, whether the project of a trace is remote
   Traces: Seq of Seq of
     [ev |-> "op", op, kind, rev]       the user does something; op numbers these
     [ev |-> "return", op, stage, ok, languages]
                                        a result for the task of that operation: "capture",
                                        "prepare" or "complete"; a capture says if it has languages
     [ev |-> "show", ...]               the variables gen, state, phase, rev, languages,
                                        refreshing and notice; tree, sessions and remote are the
                                        operation that captured the snapshot, 0 for none
     [ev |-> "idle"]                    every task has used the results it got
     [ev |-> "end"]                     no task is left *)
INSTANCE WorkspaceTraceData

VARIABLES
    t,      \* which trace
    i,      \* its next event
    got     \* [operation -> the last result its task got]

traceVars == <<t, i, got>>

More == i <= Len(Traces[t])
Event == Traces[t][i]
Is(ev) == More /\ Event.ev = ev /\ i' = i + 1

Got(task, stage) == got[task.op].stage = stage /\ got[task.op].ok
Failed(task) == ~got[task.op].ok

UserActs ==
    /\ Is("op")
    /\ \/ Event.kind = "open" /\ Open
       \/ Event.kind = "switch" /\ Switch(Event.rev)
       \/ Event.kind = "refresh" /\ Refresh
       \/ Event.kind \in {"replay", "bookmark"} /\ JumpBegin(Event.kind, Event.rev)
       \/ Event.kind = "features" /\ SwitchFeatures
       \/ Event.kind = "close" /\ Close
    /\ ops' = Event.op
    /\ UNCHANGED <<t, got>>

Returns ==
    /\ Is("return")
    /\ Event.op <= ops
    /\ got' = [got EXCEPT ![Event.op] =
                [stage |-> Event.stage, ok |-> Event.ok,
                 languages |-> IF Event.stage = "capture" THEN Event.languages ELSE @.languages]]
    /\ UNCHANGED <<vars, t>>

(* A task goes on once it has the result that the step needs. *)
UsesResult ==
    /\ \E task \in tasks :
        \/ /\ LoadCaptured(task)
           /\ Got(task, "capture")
           /\ task.rev = "worktree" => languages' = got[task.op].languages
        \/ LoadPrepared(task) /\ Got(task, "prepare")
        \/ Completed(task) /\ Got(task, "complete")
        \/ (LoadFails(task) \/ RefreshFails(task) \/ RestFails(task)) /\ Failed(task)
        \* Without languages there is nothing to complete.
        \/ ReplayInstalls(task) /\ Got(task, IF task.languages THEN "complete" ELSE "prepare")
        \/ BookmarkInstalls(task) /\ Got(task, "prepare")
        \/ /\ JumpFails(task)
           /\ \/ Failed(task)
              \* The bookmarked file is the only source file.
              \/ task.kind = "bookmark" /\ Got(task, "capture") /\ ~got[task.op].languages
              \* What was indexed no longer fits the languages of the project.
              \/ task.kind = "bookmark" /\ Got(task, "prepare") /\ ~languages
              \/ task.kind = "replay" /\ Got(task, "complete") /\ ~languages
    /\ UNCHANGED traceVars

Drops == (\E task \in tasks : DropStale(task)) /\ UNCHANGED traceVars

Shows ==
    /\ Is("show")
    /\ gen = Event.gen
    /\ state = Event.state
    /\ phase = Event.phase
    /\ rev = Event.rev
    /\ languages = Event.languages
    /\ refreshing = Event.refreshing
    /\ notice = Event.notice
    /\ shown.op = Event.tree
    /\ sessions.op = Event.sessions
    /\ remote.op = Event.remote
    /\ UNCHANGED <<vars, t, got>>

Idles ==
    /\ Is("idle")
    /\ ~ENABLED UsesResult
    /\ UNCHANGED <<vars, t, got>>

Ends ==
    /\ Is("end")
    /\ tasks = {}
    /\ UNCHANGED <<vars, t, got>>

TraceInit ==
    /\ t \in 1..Len(Traces)
    /\ i = 1
    /\ got = [op \in 1..MaxOps |-> [stage |-> "none", ok |-> TRUE, languages |-> TRUE]]
    /\ Init
    /\ remoteProject = Remote[t]

TraceNext == More /\ (UserActs \/ Returns \/ UsesResult \/ Drops \/ Shows \/ Idles \/ Ends)

TraceSpec == TraceInit /\ [][TraceNext]_<<vars, traceVars>>

(* Tells the script how far each trace got; needs a single worker. *)
ASSUME \A n \in 1..Len(Traces) : TLCSet(n, 0)
Progress == i > TLCGet(t) => TLCSet(t, i) /\ PrintT(<<"reached", t, i>>)

=============================================================================
