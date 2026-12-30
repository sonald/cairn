---------------------------- MODULE LSPSessionTrace ----------------------------
(*
 * Checks recorded runs of the real LSPLanguageSession against LSPSessionClient.tla.
 *
 * LSPSessionTraceTests.swift has three threads that ask one session, one that switches it to other
 * versions of its files, one that cancels and one that closes it, at random and often at the same
 * time. The server (fragile_server.py) may crash. Both write what they do into one file, in the
 * order it happens. scripts/check-traces.py turns the runs into LSPSessionTraceData.tla and runs
 * TLC, which looks for a behaviour of the model with the same events. Who held which lock was not
 * recorded; TLC tries every order. If none fits, the code did something the model does not
 * allow: one of the two is wrong.
 *)
EXTENDS LSPSessionClient, Sequences, TLC

(* Settles: for each trace, whether the servers say when they have loaded.
   Traces: Seq of Seq of
     [ev |-> "ask", id, n], [ev |-> "ret", id, n, how]
                                    thread `id` makes its request n; it returned an answer ("ok"),
                                    nothing ("nil") or an error ("failed")
     [ev |-> "drop", id, n]         that request is about to be cancelled alone
     [ev |-> "switch"], [ev |-> "files", version, changed], [ev |-> "switched", how]
                                    a switch begins, has changed the files, and has ended
     [ev |-> "no files"]            it could not change them
     [ev |-> "cancel"], [ev |-> "cancelled"], [ev |-> "close"], [ev |-> "closed"]
     [ev |-> "spawn", how]          the second server is about to start, or will not ("failed")
     [ev |-> "idle", state, running]
                                    nothing is under way: readiness, and how many servers run
   and of what a server did:
     [ev |-> "ready", server, version]      it answers `initialize`; the files have that version
     [ev |-> "quiet", server]               it says that it has loaded
     [ev |-> "open", server, version], [ev |-> "shut", server], [ev |-> "changed", server, version]
                                            it read that a document was opened, or closed, or that
                                            the files have changed
     [ev |-> "read", server, id, n, version], [ev |-> "answer", server, id, n, how]
                                            it read a request, with that version of the document
                                            open; it answers, "again" if the files have changed
     [ev |-> "crash", server]               it exits *)
INSTANCE LSPSessionTraceData

VARIABLES
    t,          \* which trace
    i,          \* its next event
    version,    \* that of the session's snapshot
    files,      \* The files as the last switch left them: [version, changed, done, failed], done if it
                \*   has written them, failed if it could not
    calls,      \* The calls of "switch", "cancel" and "close" that have not returned:
                \*   [name -> "called", "busy", or how it ended]
    nth,        \* [Reqs -> the number of its request]
    results,    \* [Reqs -> how the model ended it, "none" before]
    answers,    \* [Reqs -> what the server answers, "none" before]
    dropping,   \* Requests about to be cancelled
    said,       \* What the servers said: <<"ready" or "quiet", server>>, <<"spawn", how>>
    hit,        \* A cancel or a close came while the second server was starting
    wire        \* [Clients -> what the session has sent it, and it has not read]

traceVars == <<t, i, version, files, calls, nth, results, answers, dropping, said, hit, wire>>

More == i <= Len(Traces[t])
Event == Traces[t][i]
Is(ev) == More /\ Event.ev = ev /\ i' = i + 1
NoFiles == [version |-> 0, changed |-> FALSE, done |-> FALSE, failed |-> FALSE]

-----------------------------------------------------------------------------
(* What was recorded *)

Caller ==
    \/ /\ Is("ask") /\ Begins(Event.id)
       /\ nth' = [nth EXCEPT ![Event.id] = Event.n]
       /\ results' = [results EXCEPT ![Event.id] = "none"]
       /\ answers' = [answers EXCEPT ![Event.id] = "none"]
       /\ UNCHANGED <<calls, dropping, files, said>>
    \/ /\ Is("ret") /\ req[Event.id].pc = "idle" /\ results[Event.id] = Event.how
       /\ results' = [results EXCEPT ![Event.id] = "none"]
       /\ dropping' = dropping \ {<<Event.id, Event.n>>}
       /\ UNCHANGED <<vars, calls, nth, answers, files, said>>
    \/ /\ Is("drop")
       /\ dropping' = dropping \cup {<<Event.id, Event.n>>}
       /\ UNCHANGED <<vars, calls, nth, answers, results, files, said>>
    \/ /\ More /\ Event.ev \in {"switch", "cancel", "close"} /\ i' = i + 1
       /\ calls' = [calls EXCEPT ![Event.ev] = "called"]
       /\ UNCHANGED <<vars, nth, answers, results, dropping, files, said>>
    \/ /\ Is("switched") /\ calls["switch"] = Event.how /\ calls' = [calls EXCEPT !["switch"] = "none"]
       /\ UNCHANGED <<vars, nth, answers, results, dropping, files, said>>
    \/ /\ Is("cancelled") /\ calls["cancel"] = "ok" /\ calls' = [calls EXCEPT !["cancel"] = "none"]
       /\ UNCHANGED <<vars, nth, answers, results, dropping, files, said>>
    \/ /\ Is("closed") /\ calls["close"] = "ok" /\ closing = {} /\ calls' = [calls EXCEPT !["close"] = "none"]
       /\ UNCHANGED <<vars, nth, answers, results, dropping, files, said>>
    \/ /\ Is("files") /\ switch.pc = "changing"
       /\ files' = [version |-> Event.version, changed |-> Event.changed, done |-> TRUE, failed |-> FALSE]
       /\ UNCHANGED <<vars, calls, nth, answers, results, dropping, said>>
    \/ /\ Is("no files") /\ switch.pc = "changing"
       /\ files' = [files EXCEPT !.failed = TRUE]
       /\ UNCHANGED <<vars, calls, nth, answers, results, dropping, said>>
    \/ /\ Is("spawn") /\ \E r \in Reqs : req[r].pc = "starting"
       /\ \A s \in said : s[1] /= "spawn"
       /\ said' = said \cup {<<"spawn", Event.how>>}
       /\ UNCHANGED <<vars, calls, nth, answers, results, dropping, files>>
    \/ /\ Is("idle") /\ Settled /\ \A name \in DOMAIN calls : calls[name] = "none"
       /\ state = Event.state
       /\ LET running == Cardinality({c \in Clients : Runs(c)})
              isHeard == server[client] = "gone" => state \in {"unavailable", "closed"}
          \* A server writes that it crashes just before it exits; until then it is there.
          IN Event.running = IF isHeard THEN running ELSE running + 1
       /\ UNCHANGED <<vars, calls, nth, answers, results, dropping, files, said>>

(* A server reads what it was sent, in that order. *)
Reads(message) ==
    /\ wire[Event.server] /= <<>> /\ Head(wire[Event.server]) = message
    /\ wire' = [wire EXCEPT ![Event.server] = Tail(@)]

Server ==
    \/ /\ Is("ready") /\ Event.version = version
       /\ said' = said \cup {<<"ready", Event.server>>}
       /\ UNCHANGED <<vars, answers, wire>>
    \/ /\ Is("quiet")
       /\ said' = said \cup {<<"quiet", Event.server>>}
       /\ UNCHANGED <<vars, answers, wire>>
    \/ /\ Is("open") /\ Reads(<<"open", Event.version>>)
       /\ UNCHANGED <<vars, answers, said>>
    \/ /\ Is("shut") /\ Reads(<<"shut">>)
       /\ UNCHANGED <<vars, answers, said>>
    \* It looks at the files when it reads that they changed; they may have changed again by then.
    \/ /\ Is("changed") /\ \E v \in 0..Event.version : Reads(<<"changed", v>>)
       /\ UNCHANGED <<vars, answers, said>>
    \/ /\ Is("read") /\ Reads(<<"ask", Event.id, Event.n, Event.version>>)
       /\ UNCHANGED <<vars, answers, said>>
    \/ /\ Is("answer")
       /\ answers' = IF nth[Event.id] = Event.n THEN [answers EXCEPT ![Event.id] = Event.how] ELSE answers
       /\ UNCHANGED <<vars, said, wire>>
    \* A server that is being closed may crash before that ends it.
    \/ /\ Is("crash")
       /\ Crashes(Event.server) \/ (server[Event.server] = "gone" /\ UNCHANGED vars)
       /\ UNCHANGED <<answers, said, wire>>

Recorded ==
    \/ Caller /\ UNCHANGED <<t, version, hit, wire>>
    \/ Server /\ UNCHANGED <<t, version, files, calls, nth, results, dropping, hit>>

-----------------------------------------------------------------------------
(* What happened in between *)

Quiet(c) == ~Settles[t] \/ <<"quiet", c>> \in said
Gets(r, how) == results' = [results EXCEPT ![r] = how]
Writes(c, message) == wire' = [wire EXCEPT ![c] = Append(@, message)]

(* A request that is cancelled before it was written is not read. *)
Unsent(r) ==
    \/ UNCHANGED wire
    \/ LET c == req[r].client
           rest == wire[c]
       IN /\ rest /= <<>>
          /\ rest[Len(rest)] = <<"ask", r, nth[r], version>>
          /\ wire' = [wire EXCEPT ![c] = SubSeq(rest, 1, Len(rest) - 1)]

Requests(r) ==
    \/ (Views(r) \/ TakesReplacement(r) \/ RestartBegins(r) \/ RestartInitializes(r))
       /\ UNCHANGED <<results, answers, wire, hit, dropping>>
    \/ Loaded(r) /\ Quiet(req[r].client) /\ UNCHANGED <<results, answers, wire, hit, dropping>>
    \/ /\ <<r, nth[r]>> \in dropping /\ Drops(r)
       /\ dropping' = dropping \ {<<r, nth[r]>>}
       /\ UNCHANGED <<results, answers, wire, hit>>
    \/ GivesUp(r) /\ Gets(r, "nil") /\ UNCHANGED <<answers, hit, dropping>>
       /\ IF req[r].pc = "asking" THEN Unsent(r) ELSE UNCHANGED wire
    \/ /\ Prepares(r) /\ UNCHANGED <<answers, wire, hit, dropping>>
       /\ IF req'[r].pc = "idle" THEN Gets(r, IF Unwanted(r) THEN "nil" ELSE "failed") ELSE UNCHANGED results
    \/ /\ Opens(r) /\ UNCHANGED <<results, answers, hit, dropping>>
       /\ IF opened THEN UNCHANGED wire ELSE Writes(req[r].client, <<"open", version>>)
    \/ /\ Asks(r) /\ Writes(req[r].client, <<"ask", r, nth[r], version>>)
       /\ answers' = [answers EXCEPT ![r] = "none"]
       /\ UNCHANGED <<results, hit, dropping>>
    \/ /\ Answered(r) /\ answers[r] /= "none"
       /\ Gets(r, IF answers[r] = "ok" THEN "ok" ELSE "failed")
       /\ UNCHANGED <<answers, wire, hit, dropping>>
    \/ /\ AsksAgain(r) /\ Settles[t] /\ answers[r] = "again"
       /\ UNCHANGED <<results, answers, wire, hit, dropping>>
    \/ /\ FindsItGone(r) /\ UNCHANGED <<answers, wire, hit, dropping>>
       /\ IF req'[r].pc = "idle" THEN Gets(r, "failed") ELSE UNCHANGED results
    \/ (Exhausted(r) \/ RestartStops(r)) /\ Gets(r, "failed") /\ UNCHANGED <<answers, wire, hit, dropping>>
    \/ RestartStarts(r) /\ <<"spawn", "ok">> \in said /\ UNCHANGED <<results, answers, wire, hit, dropping>>
    \/ /\ RestartFails(r) /\ UNCHANGED <<answers, wire, hit, dropping>>
       /\ IF req[r].pc = "starting" THEN <<"spawn", "failed">> \in said ELSE server[2] = "gone" \/ hit
       \* A request that restarts before it asked anything takes this for a crash, and gives up if it
       \* is dropped by then.
       /\ \/ Gets(r, "failed")
          \/ (hit \/ (req[r].pc = "initing" /\ req[r].first /\ req[r].dropped)) /\ Gets(r, "nil")
    \/ RestartInitialized(r) /\ <<"ready", 2>> \in said /\ UNCHANGED <<results, answers, wire, hit, dropping>>
    \/ RestartEnds(r) /\ UNCHANGED <<results, answers, wire, hit, dropping>>

Switch ==
    \/ /\ calls["switch"] = "called"
       /\ \/ SwitchBegins /\ calls' = [calls EXCEPT !["switch"] = "busy"]
          \/ state \in {"unavailable", "closed"} /\ calls' = [calls EXCEPT !["switch"] = "failed"] /\ UNCHANGED vars
       /\ files' = NoFiles
       /\ UNCHANGED <<version, wire>>
    \/ /\ SwitchGoes /\ UNCHANGED <<calls, files, version>>
       /\ IF opened THEN Writes(client, <<"shut">>) ELSE UNCHANGED wire
    \/ /\ SwitchChanges /\ files.done
       /\ version' = files.version
       /\ IF files.changed THEN Writes(client, <<"changed", files.version>>) ELSE UNCHANGED wire
       /\ UNCHANGED <<calls, files>>
    \/ SwitchSettles /\ UNCHANGED <<calls, files, version, wire>>
    \/ /\ SwitchFails /\ UNCHANGED <<calls, files, version, wire>>
       /\ files.failed \/ cancelled \/ switch.stopped \/ server[client] = "gone" \/ state = "unavailable"
    \/ /\ SwitchReturns /\ calls' = [calls EXCEPT !["switch"] = IF switch.pc = "done" THEN "ok" ELSE "failed"]
       /\ UNCHANGED <<files, version, wire>>

Stops ==
    /\ \/ calls["cancel"] = "called" /\ Cancels /\ calls' = [calls EXCEPT !["cancel"] = "ok"]
       \/ calls["close"] = "called" /\ Closes /\ calls' = [calls EXCEPT !["close"] = "ok"]
    /\ hit' = (hit \/ initing /= None)

Proceeds ==
    /\ \/ (\E r \in Reqs : Requests(r)) /\ UNCHANGED <<files, version, calls>>
       \/ Switch /\ UNCHANGED <<results, answers, hit, dropping>>
       \/ Stops /\ UNCHANGED <<results, answers, wire, files, version, dropping>>
       \/ /\ (\E c \in Clients : CloseEnds(c)) \/ HearsOfExit \/ (HearsReady /\ Settles[t] /\ Quiet(client))
          /\ UNCHANGED <<results, answers, wire, files, version, dropping, calls, hit>>
    /\ UNCHANGED <<t, i, nth, said>>

-----------------------------------------------------------------------------

TraceInit ==
    /\ t \in 1..Len(Traces)
    /\ i = 1
    /\ version = 0
    /\ files = NoFiles
    /\ calls = [name \in {"switch", "cancel", "close"} |-> "none"]
    /\ nth = [r \in Reqs |-> 0]
    /\ results = [r \in Reqs |-> "none"]
    /\ answers = [r \in Reqs |-> "none"]
    /\ dropping = {}
    /\ said = {}
    /\ hit = FALSE
    /\ wire = [c \in Clients |-> <<>>]
    /\ Init
    /\ state = IF Settles[t] THEN "preparing" ELSE "ready"

TraceNext == More /\ (Recorded \/ Proceeds)

TraceSpec == TraceInit /\ [][TraceNext]_<<vars, traceVars>>

(* Tells the script how far each trace got; needs a single worker. *)
ASSUME \A n \in 1..Len(Traces) : TLCSet(n, 0)
Progress == i > TLCGet(t) => TLCSet(t, i) /\ PrintT(<<"reached", t, i>>)

=============================================================================
