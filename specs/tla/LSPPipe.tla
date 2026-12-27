------------------------------- MODULE LSPPipe -------------------------------
(*
 * Formal TLA+ model of one LSPClient and the language server it talks to:
 *   Sources/CodeInsightExact/LSP.swift (request, sendEncoded, checkWrite,
 *   discardWriteStreamLocked, receive, sendEncodedServerReply, close,
 *   releaseHandles)
 *
 * Client and server share two bounded pipes. The server does one read or write at
 * a time: it does not read stdin while it waits for room in stdout. It may ask the
 * client something (workspace/configuration) and answers no request before it has
 * the reply. It may also hang or exit at any moment.
 * LSPSessionClient.tla models the session that owns the client.
 *
 * A deadline may pass at any time, but only a hung server guarantees that it
 * does. So a cycle that ends only because a deadline kills the server counts as
 * a deadlock, and is not excused by the 30 seconds after which it would end.
 *
 * Left out: a message that is written whole or not at all (at most PIPE_BUF
 * bytes) and that nothing waits for, which is `$/cancelRequest`, and the `exit`
 * notification after `shutdown`. Also left out: a server that closes stdout but keeps running,
 * or sends a frame that cannot be decoded. Requests then end as if it had exited.
 *
 * LSPPipeTrace.tla checks recorded runs of the real client against this model.
 *
 * Toggle the five Fix* constants in the .cfg file:
 *   - All FALSE : a client without these protections
 *   - All TRUE  : the current implementation
 *)
EXTENDS Naturals, Sequences

CONSTANTS
    Reqs,                       \* Threads that each send one request
    Tells,                      \* Threads that each send one notification, such as didOpen
    Asks,                       \* Requests the server may send to the client
    Notes,                      \* Notifications the server may send
    PipeCap,                    \* Chunks that fit into a pipe
    FrameLen,                   \* Chunks of a frame; above PipeCap, a write waits half-way
    FixAsyncServerReply,        \* Replies leave from their own queue, not from the stdout reader
    FixWriteDeadline,           \* Waiting for the write lock or for room in stdin has a deadline
    FixRetirePartialFrame,      \* A frame that fails half-way ends the connection
    FixRetireUnansweredServer,  \* A reply that cannot be sent ends the connection
    FixReleaseWaitsForWriter    \* Handles close only after the writer let go of them

ASSUME PipeCap \in Nat \ {0} /\ FrameLen \in Nat \ {0}

Senders == Reqs \cup Tells \cup {"reply", "close"}
None == [kind |-> "none", id |-> "none"]

VARIABLES
    stdin,          \* Seq of [from, id, part]: chunks on their way to the server
    stdout,         \* Seq of [kind, id]: messages on their way to the client

    \* --- Client ---
    pc,             \* [Senders -> "idle" | "lock" | "write" | "wait" | "done"]
    sent,           \* [Senders -> 0..FrameLen]: chunks of the current frame already written
    cancelled,      \* SUBSET Senders: requests cancelled by the user or by close()
    responses,      \* SUBSET Senders: requests whose response arrived
    replyQueue,     \* Seq of Asks: replies still to send, the current one first
    broken,         \* BOOLEAN: readError is set
    closing,        \* "no" | "shutdown" | "release" | "wait" | "done": close()
    released,       \* BOOLEAN: handlesReleased
    handlesClosed,  \* BOOLEAN: the file descriptors are closed

    \* --- Server ---
    alive,          \* BOOLEAN: the process runs
    hung,           \* BOOLEAN: it runs but does nothing any more
    partial,        \* [from, id, part]: last chunk read of an incomplete frame; part 0 if none
    todo,           \* SUBSET Senders: requests it read and has not answered
    out,            \* The message it is writing to stdout, or None
    emitted,        \* SUBSET (Asks \cup Notes): what it already sent of its own accord
    waitingFor,     \* SUBSET Asks: its requests without a reply
    garbled         \* BOOLEAN: it read a chunk that does not continue the frame before (ghost)

client == <<pc, sent, cancelled, responses, replyQueue, broken, closing, released, handlesClosed>>
server == <<partial, todo, out, emitted, waitingFor, garbled>>
vars == <<stdin, stdout, client, alive, hung, server>>

NoFrame == [from |-> "none", id |-> "none", part |-> 0]

Init ==
    /\ stdin = <<>>
    /\ stdout = <<>>
    /\ pc = [s \in Senders |-> "idle"]
    /\ sent = [s \in Senders |-> 0]
    /\ cancelled = {}
    /\ responses = {}
    /\ replyQueue = <<>>
    /\ broken = FALSE
    /\ closing = "no"
    /\ released = FALSE
    /\ handlesClosed = FALSE
    /\ alive = TRUE
    /\ hung = FALSE
    /\ partial = NoFrame
    /\ todo = {}
    /\ out = None
    /\ emitted = {}
    /\ waitingFor = {}
    /\ garbled = FALSE

-----------------------------------------------------------------------------
(* Client: senders *)

(* `writing`: at most one sender has it, which NoSharedWriter checks. *)
Writing == \E s \in Senders : pc[s] = "write"

(* `closed` is set right before handlesReleased; the two are one step here. *)
RequestBegin(s) ==
    /\ s \in Reqs \cup Tells
    /\ pc[s] = "idle"
    /\ ~released
    /\ pc' = [pc EXCEPT ![s] = "lock"]
    /\ UNCHANGED <<stdin, stdout, sent, cancelled, responses, replyQueue, broken, closing,
                   released, handlesClosed, alive, hung, server>>

RequestCancel(s) ==
    /\ s \in Reqs
    /\ pc[s] \in {"lock", "write", "wait"}
    /\ s \notin cancelled
    /\ cancelled' = cancelled \cup {s}
    /\ UNCHANGED <<stdin, stdout, pc, sent, responses, replyQueue, broken, closing,
                   released, handlesClosed, alive, hung, server>>

(* checkWrite(), and EPIPE from a server that is gone. A cancelled request still
   finishes the frame it started. *)
MustStop(s) ==
    \/ broken
    \/ released
    \/ ~alive
    \/ closing /= "no" /\ s /= "close"
    \/ s \in cancelled /\ sent[s] = 0

(* Leaving sendEncoded early, or request() with whatever it got. A reply that fails takes the
   connection with it unless close() is already doing that. *)
GiveUp(s) ==
    LET retire == \/ FixRetirePartialFrame /\ pc[s] = "write" /\ sent[s] > 0
                  \/ FixRetireUnansweredServer /\ s = "reply" /\ closing = "no" /\ ~released
    IN  /\ pc' = [pc EXCEPT ![s] = IF s = "reply" THEN "idle" ELSE "done"]
        /\ sent' = [sent EXCEPT ![s] = 0]
        /\ replyQueue' = IF s = "reply" THEN Tail(replyQueue) ELSE replyQueue
        /\ broken' = (broken \/ retire)
        /\ alive' = (alive /\ ~retire)
        /\ UNCHANGED <<stdin, stdout, cancelled, responses, closing, released, handlesClosed,
                       hung, server>>

AcquireWriter(s) ==
    /\ pc[s] = "lock"
    /\ ~MustStop(s)
    /\ ~Writing
    /\ pc' = [pc EXCEPT ![s] = "write"]
    /\ UNCHANGED <<stdin, stdout, sent, cancelled, responses, replyQueue, broken, closing,
                   released, handlesClosed, alive, hung, server>>

(* One write(): it takes what fits. The last chunk ends the frame and gives up
   the lock; a request then waits for its response, a reply or notification is finished. *)
WriteChunk(s) ==
    /\ pc[s] = "write"
    /\ ~MustStop(s)
    /\ Len(stdin) < PipeCap
    /\ stdin' = Append(stdin, [from |-> s,
                               id |-> IF s = "reply" THEN Head(replyQueue) ELSE s,
                               part |-> sent[s] + 1])
    /\ IF sent[s] + 1 < FrameLen
       THEN /\ sent' = [sent EXCEPT ![s] = @ + 1]
            /\ UNCHANGED <<pc, replyQueue>>
       ELSE /\ sent' = [sent EXCEPT ![s] = 0]
            /\ pc' = [pc EXCEPT ![s] = IF s = "reply" THEN "idle"
                                       ELSE IF s \in Tells THEN "done" ELSE "wait"]
            /\ replyQueue' = IF s = "reply" THEN Tail(replyQueue) ELSE replyQueue
    /\ UNCHANGED <<stdout, cancelled, responses, broken, closing, released, handlesClosed,
                   alive, hung, server>>

StopSending(s) ==
    /\ pc[s] \in {"lock", "write"}
    /\ MustStop(s)
    /\ GiveUp(s)

StopWaiting(s) ==
    /\ pc[s] = "wait"
    /\ s \in cancelled \/ s \in responses \/ broken \/ ~alive
    /\ GiveUp(s)

DeadlinePasses(s) ==
    /\ \/ pc[s] = "wait"
       \/ FixWriteDeadline /\ pc[s] \in {"lock", "write"}
    /\ GiveUp(s)

-----------------------------------------------------------------------------
(* Client: stdout reader and reply queue *)

(* Without FixAsyncServerReply the reader itself sends the reply, so it takes no
   further message until that is over. *)
ReaderTake ==
    /\ stdout /= <<>>
    /\ ~released
    /\ FixAsyncServerReply \/ replyQueue = <<>>
    /\ LET message == Head(stdout) IN
        /\ stdout' = Tail(stdout)
        /\ responses' = IF message.kind = "response" /\ pc[message.id] = "wait"
                        THEN responses \cup {message.id} ELSE responses
        /\ replyQueue' = IF message.kind = "ask"
                         THEN Append(replyQueue, message.id) ELSE replyQueue
    /\ UNCHANGED <<stdin, pc, sent, cancelled, broken, closing, released, handlesClosed,
                   alive, hung, server>>

ReplyBegin ==
    /\ pc["reply"] = "idle"
    /\ replyQueue /= <<>>
    /\ pc' = [pc EXCEPT !["reply"] = "lock"]
    /\ UNCHANGED <<stdin, stdout, sent, cancelled, responses, replyQueue, broken, closing,
                   released, handlesClosed, alive, hung, server>>

-----------------------------------------------------------------------------
(* Client: close() *)

(* cancelOutstandingRequests(), then the `shutdown` request with a short grace. *)
CloseBegin ==
    /\ closing = "no"
    /\ closing' = "shutdown"
    /\ cancelled' = cancelled \cup {s \in Reqs : pc[s] \in {"lock", "write", "wait"}}
    /\ pc' = [pc EXCEPT !["close"] = "lock"]
    /\ UNCHANGED <<stdin, stdout, sent, responses, replyQueue, broken, released,
                   handlesClosed, alive, hung, server>>

(* SIGTERM, then SIGKILL: the process ends whatever state it is in. *)
CloseKill ==
    /\ closing = "shutdown"
    /\ pc["close"] = "done"
    /\ closing' = "release"
    /\ alive' = FALSE
    /\ UNCHANGED <<stdin, stdout, pc, sent, cancelled, responses, replyQueue, broken,
                   released, handlesClosed, hung, server>>

CloseRelease ==
    /\ closing = "release"
    /\ closing' = "wait"
    /\ released' = TRUE
    /\ UNCHANGED <<stdin, stdout, pc, sent, cancelled, responses, replyQueue, broken,
                   handlesClosed, alive, hung, server>>

CloseHandles ==
    /\ closing = "wait"
    /\ ~FixReleaseWaitsForWriter \/ ~Writing
    /\ closing' = "done"
    /\ handlesClosed' = TRUE
    /\ UNCHANGED <<stdin, stdout, pc, sent, cancelled, responses, replyQueue, broken,
                   released, alive, hung, server>>

-----------------------------------------------------------------------------
(* Server *)

Runs == alive /\ ~hung

ServerRead ==
    /\ Runs
    /\ out = None
    /\ stdin /= <<>>
    /\ LET chunk == Head(stdin)
           follows == IF partial.part = 0
                      THEN chunk.part = 1
                      ELSE chunk = [partial EXCEPT !.part = @ + 1]
           whole == follows /\ chunk.part = FrameLen
       IN
        /\ stdin' = Tail(stdin)
        /\ garbled' = (garbled \/ ~follows)
        /\ partial' = IF whole THEN NoFrame ELSE chunk
        /\ todo' = IF whole /\ chunk.from \notin Tells \cup {"reply"} THEN todo \cup {chunk.id} ELSE todo
        /\ waitingFor' = IF whole /\ chunk.from = "reply"
                         THEN waitingFor \ {chunk.id} ELSE waitingFor
    /\ UNCHANGED <<stdout, client, alive, hung, out, emitted>>

(* It sends something of its own accord. *)
ServerEmit ==
    /\ Runs
    /\ out = None
    /\ \E id \in (Asks \cup Notes) \ emitted :
        /\ out' = [kind |-> IF id \in Asks THEN "ask" ELSE "note", id |-> id]
        /\ emitted' = emitted \cup {id}
        /\ waitingFor' = IF id \in Asks THEN waitingFor \cup {id} ELSE waitingFor
    /\ UNCHANGED <<stdin, stdout, client, alive, hung, partial, todo, garbled>>

ServerAnswer ==
    /\ Runs
    /\ out = None
    /\ waitingFor = {}
    /\ \E s \in todo :
        /\ out' = [kind |-> "response", id |-> s]
        /\ todo' = todo \ {s}
    /\ UNCHANGED <<stdin, stdout, client, alive, hung, partial, emitted, waitingFor, garbled>>

ServerWrite ==
    /\ Runs
    /\ out /= None
    /\ Len(stdout) < PipeCap
    /\ stdout' = Append(stdout, out)
    /\ out' = None
    /\ UNCHANGED <<stdin, client, alive, hung, partial, todo, emitted, waitingFor, garbled>>

ServerHangs ==
    /\ Runs
    /\ hung' = TRUE
    /\ UNCHANGED <<stdin, stdout, client, alive, server>>

ServerExits ==
    /\ alive
    /\ alive' = FALSE
    /\ UNCHANGED <<stdin, stdout, client, hung, server>>

-----------------------------------------------------------------------------
SenderStep(s) ==
    \/ AcquireWriter(s)
    \/ WriteChunk(s)
    \/ StopSending(s)
    \/ StopWaiting(s)

CloseStep == CloseKill \/ CloseRelease \/ CloseHandles

Next ==
    \/ \E s \in Senders :
        \/ RequestBegin(s)
        \/ RequestCancel(s)
        \/ SenderStep(s)
        \/ DeadlinePasses(s)
    \/ ReaderTake
    \/ ReplyBegin
    \/ CloseBegin
    \/ CloseStep
    \/ ServerRead
    \/ ServerEmit
    \/ ServerAnswer
    \/ ServerWrite
    \/ ServerHangs
    \/ ServerExits

(* No fairness for what users and servers are free not to do, and none for a
   deadline while the server works. close() has its own grace and keeps to it. *)
Fairness ==
    /\ \A s \in Senders :
        /\ WF_vars(SenderStep(s))
        /\ WF_vars((hung \/ s = "close") /\ DeadlinePasses(s))
    /\ WF_vars(ReaderTake)
    /\ WF_vars(ReplyBegin)
    /\ WF_vars(CloseStep)
    /\ WF_vars(ServerRead)
    /\ WF_vars(ServerAnswer)
    /\ WF_vars(ServerWrite)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Safety *)

NoSharedWriter ==
    \A s, t \in Senders : pc[s] = "write" /\ pc[t] = "write" => s = t

(* The server never reads a frame that starts inside another one. *)
FramesStayWhole == ~garbled

(* Nobody writes to, or polls, a descriptor that is closed and may be reused. *)
NoWriteToClosedHandle == ~(handlesClosed /\ Writing)

(* Liveness *)

(* The server gets every reply it waits for, unless it hangs or its process ends. *)
ServerGetsReply ==
    \A id \in Asks : id \in waitingFor ~> (id \notin waitingFor \/ ~Runs)

(* request() and notify() return, whatever the server does. *)
RequestReturns ==
    \A s \in Reqs \cup Tells : pc[s] = "lock" ~> pc[s] = "done"

(* close() returns with the process gone and the handles closed. *)
CloseReturns == closing = "shutdown" ~> (closing = "done" /\ ~alive)

-----------------------------------------------------------------------------
(* States that must be reachable: the properties above say something only if these occur.
   scripts/check-tla.sh looks for each Can* one. *)

CanFillBothPipes == Len(stdin) = PipeCap /\ Len(stdout) = PipeCap
CanCancelInsideAFrame == \E s \in Reqs : s \in cancelled /\ pc[s] = "write" /\ sent[s] > 0
CanReleaseWhileWriting == closing = "wait" /\ Writing
CanOweAReply == waitingFor /= {} /\ todo /= {}

=============================================================================
