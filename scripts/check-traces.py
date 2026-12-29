#!/usr/bin/env python3
"""Checks what the tests recorded of real runs against the models in specs/tla.

usage: python3 scripts/check-traces.py <tla2tools.jar> <trace dir>

The directory's name says which model: ai-traces (AITrace.swift, AIRunTrace.tla), lsp-traces
(LSPTraceTests.swift, LSPPipeTrace.tla), workspace-traces (WorkspaceTraceTests.swift,
WorkspaceTrace.tla), checkout-traces (CheckoutTraceTests.swift, CheckoutTrace.tla),
trust-traces (TrustTraceTests.swift, TrustTrace.tla), exact-traces (ExactTraceTests.swift,
ExactTrace.tla), session-traces (LSPSessionTraceTests.swift, LSPSessionTrace.tla), budget-traces
(AIRunBudgetTests.swift, AIRunBudgetTrace.tla) or retry-traces (retry_trace.rs, AIRetryTrace.tla).
Every recorded run must be a behaviour of the model. To show that the check can fail, each one is
also changed in ways the code never behaves, and TLC must refuse every one.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

SPECS = Path(__file__).resolve().parent.parent / "specs/tla"
SENT = {"ask", "tool_results", "cancel", "close"}
ENDS_ROUND = {"done", "tool_calls", "error"}


def blocks(message):
    content = message.get("content")
    return content if isinstance(content, list) else [{"type": "text", "text": content or ""}]


def kind(message):
    """The model's name for a message of either wire protocol; None for the system prompt."""
    role, types = message["role"], {block.get("type") for block in blocks(message)}
    if role == "system":
        return None
    if role == "tool" or "tool_result" in types:
        return "ToolRes"
    if role == "assistant":
        return "AsstTool" if message.get("tool_calls") or "tool_use" in types else "AsstText"
    if role == "user":
        return "User"
    raise ValueError(f"unknown role: {role}")


def history(messages):
    kinds = []
    for message in messages:
        name = kind(message)
        # OpenAI's protocol has one message per tool result; the history has one per round.
        if name and not (name == "ToolRes" and kinds[-1:] == ["ToolRes"]):
            kinds.append(name)
    return kinds


def question(messages):
    """The text of the last question in a request."""
    for message in reversed(messages):
        if kind(message) == "User":
            return "".join(block.get("text", "") for block in blocks(message))
    return ""


def ai_traces(path):
    """The events of each conversation in one recording, or all of them if one run had them."""
    found, asked, others = {}, {}, set()
    one_run = False
    for line in path.read_text().splitlines():
        entry = json.loads(line)
        what, data = entry["ev"], entry["line"]
        if what == "ask failed":
            continue
        if what == "one run":
            one_run = True
            continue
        if what == "request":
            # A request does not name its conversation: it is the last one that asked this question.
            owner = asked.get(question(data["messages"]))
            if owner is None:
                sys.exit(f"FAIL: {path.name}: nobody asked what a provider request says")
            found["run" if one_run else owner].append({"ev": what, "kinds": history(data["messages"])})
            continue
        conversation, name = data["conversation"], data["type"]
        # The list of models has no history and no rounds.
        if name == "list_models":
            others.add(conversation)
        if conversation in others:
            continue
        if what == "send":
            if name not in SENT:
                sys.exit(f"FAIL: {path.name}: the model has no line {name!r}")
            if name == "ask":
                asked[data["text"]] = conversation
        elif name not in ENDS_ROUND:
            continue
        found.setdefault("run" if one_run else conversation, []).append({"ev": what, "type": name, "r": data.get("round", 0)})
    return list(found.values())


def tampered_ai(trace):
    """(what, trace): changes after which no behaviour of the model fits."""
    for n, event in enumerate(trace):
        before, after = trace[:n], trace[n + 1:]
        if event["ev"] == "send" and event["type"] == "tool_results":
            yield "tool results in the wrong round", before + [event | {"r": event["r"] + 1}] + after
            asked = [e for e in before if not (e["ev"] == "recv" and e["r"] == event["r"] - 1)]
            yield "tool results nobody asked for", asked + [event] + after
        if event["ev"] == "recv":
            yield "a round that ends twice", before + [event, event] + after
        if event["ev"] == "request":
            yield "two user turns in a row", before + [event | {"kinds": event["kinds"] + ["User", "User"]}] + after


def ai_data(traces, recordings):
    """AskMayFail: the runs in which the test let an ask fail."""
    failing = {path.stem for path in recordings if '"ask failed"' in path.read_text()}
    return {"AskMayFail": [name in failing for name in traces]}, {}


def lsp_traces(path):
    events = [json.loads(line) for line in path.read_text().splitlines()]
    return [[event for event in events if event["ev"] != "ready"]]


def tampered_lsp(trace):
    ended = {event["id"]: event["how"] for event in trace if event["ev"] == "ret"}
    for n, event in enumerate(trace):
        before, after = trace[:n], trace[n + 1:]
        if event["ev"] == "read":
            yield "a message read twice", before + [event, event] + after
        if event["ev"] == "ret" and event["how"] == "ok" and event["id"].startswith("r"):
            answer = {"ev": "write", "id": event["id"]}
            yield "a result nobody sent", [e for e in before if e != answer] + [event] + after
        if event["ev"] == "ret" and event["how"] != "cancelled" and "cancel" not in {e["ev"] for e in before}:
            if not any(e["ev"] == "close" for e in before):
                yield "a cancel nobody asked for", before + [event | {"how": "cancelled"}] + after
        if event["ev"] == "write" and event["id"].startswith("r") and ended.get(event["id"]) == "ok":
            read = {"ev": "read", "id": event["id"]}
            yield "an answer to an unread request", [e for e in before if e != read] + [event] + after


def lsp_data(traces, recordings):
    """The constants of LSPPipe.tla: every name that occurs."""
    names = {event["id"] for path in recordings for trace in lsp_traces(path) for event in trace if "id" in event}
    kinds = {"Reqs": "r", "Tells": "t", "Asks": "a", "Notes": "n"}
    return {}, {key: "{" + ", ".join(f'"{n}"' for n in sorted(names) if n[0] == letter and n != "close") + "}"
                for key, letter in kinds.items()}


def workspace_traces(path):
    trace = []
    for line in path.read_text().splitlines()[1:]:
        event = json.loads(line)
        trace.append({"ev": event["ev"]} | {k: v for k, v in event.items() if k != "shown"} | event.get("shown", {}))
    return [trace]


def tampered_workspace(trace):
    for n, event in enumerate(trace):
        before, after = trace[:n], trace[n + 1:]
        if event["ev"] == "op":
            yield "something the user never did", before + after
        if event["ev"] == "show":
            if event["sessions"]:
                yield "an index of another version", before + [event | {"sessions": event["sessions"] + 1}] + after
            if event["phase"] == "full":
                yield "a refresh that never ends", before + [event | {"refreshing": True}] + after
                index = {"ev": "return", "op": event["sessions"], "stage": "complete"}
                unfinished = [e for e in before if not index.items() <= e.items()]
                if event["sessions"]:
                    yield "a full index that never arrived", unfinished + [event] + after


def workspace_data(traces, recordings):
    remote = {path.stem: json.loads(path.read_text().splitlines()[0])["remote"] for path in recordings}
    ops = [event["op"] for path in recordings for event in workspace_traces(path)[0] if event["ev"] == "op"]
    return {"Remote": [remote[name] for name in traces]}, {"MaxOps": max(ops)}


def checkout_traces(path):
    """The events of a run; what a call returned is with the call."""
    events = [json.loads(line) for line in path.read_text().splitlines()]
    results = {event["id"]: event for event in events if event["ev"] == "ret"}
    trace = []
    for event in events:
        if event["ev"] == "call":
            event = event | {k: v for k, v in results[event["id"]].items() if k != "ev"}
        elif event["ev"] == "ret":
            event = {"ev": "ret", "id": event["id"]}
        trace.append({k: v for k, v in event.items() if k != "shown"} | event.get("shown", {}))
    return [trace]


def tampered_checkout(trace):
    for n, event in enumerate(trace):
        # The next look at the disk tells; what follows only costs memory.
        looks = [m for m in range(n + 1, len(trace)) if trace[m]["ev"] == "show"]
        before, after = trace[:n], trace[n + 1:looks[0] + 1] if looks else []
        if event["ev"] == "show":
            if event["held"]:
                yield "a held directory that is gone", before + [event | {"exists": []}] + after
                yield "a lease nobody has", before + [event | {"held": []}] + after
            if event["linked"]:
                yield "a link nobody made", [e | {"links": False} if e.get("op") == "checkout" else e
                                             for e in before] + [event] + after
            yield "a write into the workspace", before + [event | {"intact": False}] + after
        # Of calls at the same time, one may explain what another returned.
        if event["ev"] == "call" and before[-1:] and before[-1]["ev"] == "show" and trace[n + 1]["ev"] == "ret":
            if event["how"] == "stale":
                yield "a checkout by a root that let go", before + [event | {"how": "ok"}] + after
            if event["how"] == "inUse" and event["op"] == "clear":
                yield "a clear of held directories", before + [event | {"how": "ok"}] + after
            if event["how"] == "maintenance":
                yield "a refusal without maintenance", [e for e in before if e.get("op") != "begin"
                                                        and e["ev"] != "show"] + [event] + after


def checkout_data(traces, recordings):
    return {}, {}


def trust_traces(path):
    events = [json.loads(line) for line in path.read_text().splitlines()]
    # The windows of two processes meet only in the file. TLC looks at one at a time, or there would
    # be too many orders to try: in each of these traces the other process never opens a window.
    traces = []
    for seen, other in (("P1", "P2"), ("P2", "P1")):
        trace = []
        for event in events:
            if event["ev"] == "show":
                shown = event["shown"]
                event = {"ev": "show", "file": shown["file"], "life": shown["life"] | {other: "closed"},
                         "mode": shown["mode"] | {other: "none"}}
            elif event["ev"] not in ("call", "ret") and event["p"] == other:
                continue
            trace.append(event)
        traces.append(trace)
    return traces


def tampered_trust(trace):
    """Changes between one look at what is there and the next; TLC starts from the first look."""
    look = {"file": ["A"], "life": {"P1": "closed", "P2": "closed"}, "mode": {"P1": "none", "P2": "none"}}
    start, live = 0, {"P1": [], "P2": []}
    for end, show in enumerate(trace):
        if show["ev"] != "show":
            continue
        before, part = [{"ev": "from"} | look | {"live": live}], trace[start:end]
        calls = [event for event in part if event["ev"] == "call"]
        changes = {(call["op"], call["repo"]) for call in calls}
        revokes = {call["id"] for call in calls if (call["op"], call["repo"]) == ("revoke", "A")}
        for n, event in enumerate(part):
            rest = part[:n] + part[n + 1:]
            if event["ev"] == "exit":
                if show["mode"][event["p"]] != "trusted":
                    yield "a trusted server that never exits", before + rest + [show]
                # Later than it may be: after the window is gone, or after a revoke has returned
                own = {call["id"] for call in calls if call["p"] == event["p"]} & revokes
                for m in range(n, len(rest)):
                    if rest[m]["ev"] == "closed" or rest[m]["ev"] == "ret" and rest[m]["id"] in own and (
                            ("grant", "A") not in changes):
                        yield "a trusted server that outlives its window or a revoke", (
                            before + rest[:m + 1] + [event] + rest[m + 1:] + [show])
                        break
            if event["ev"] == "call" and [call["repo"] for call in calls].count(event["repo"]) == 1:
                if (event["repo"] in show["file"]) != (event["repo"] in look["file"]):
                    yield "a change nobody made", before + [e for e in part if e.get("id") != event["id"]] + [show]
        if "A" not in show["file"]:
            for p, mode in show["mode"].items():
                if mode == "safe":
                    yield "trust that the file does not grant", (
                        before + part + [show | {"mode": show["mode"] | {p: "trusted"}}])
                    if "A" not in look["file"] and ("grant", "A") not in changes:
                        server = {"id": 0, "p": p}
                        yield "a trusted server without trust", (
                            before + part + [{"ev": "start"} | server, {"ev": "exit"} | server, show])
        if not any(call["repo"] == "B" for call in calls):
            yield "a lost change", before + part + [show | {"file": sorted({"B"} ^ set(show["file"]))}]
        exited = {event["id"] for event in part if event["ev"] == "exit"}
        live = {p: [id for id in ids + [e["id"] for e in part if e["ev"] == "start" and e["p"] == p]
                    if id not in exited] for p, ids in live.items()}
        start, look = end + 1, {key: show[key] for key in look}


def trust_data(traces, recordings):
    return {}, {}


def exact_traces(path):
    """The events with names for servers and restarts as the model gives them: the first that is free."""
    servers, restarts, calls, trace = {}, {}, {}, []

    def first_free(names):
        return min(set(range(1, len(names) + 2)) - set(names.values()))

    for line in path.read_text().splitlines():
        event = json.loads(line)
        shown = event.pop("shown", None)
        if event["ev"] == "start":
            servers[event["id"]] = first_free(servers)
            event["id"] = servers[event["id"]]
        elif event["ev"] == "exit":
            event["id"] = servers.pop(event["id"])
        elif event["ev"] == "call":
            calls[event["id"]] = event["op"]
            restarts[event["id"]] = event["r"] = first_free(restarts) if event["op"] == "ask" else 0
        elif event["ev"] == "ret":
            event |= {"op": calls[event["id"]], "r": restarts.pop(event["id"])}
        elif shown:
            # 99: a server that has exited must not answer.
            event |= shown | {"active": servers.get(shown["active"], 99) if shown["active"] else 0}
        trace.append(event)
    return [trace]


def tampered_exact(trace):
    """Changes between one idle moment and the next; TLC starts from the first."""
    look = {"active": 0, "slots": [], "checkout": False, "suspended": False}
    start, trust, running = 0, True, {}
    for end, idle in enumerate(trace):
        if idle["ev"] != "idle":
            continue
        before = [{"ev": "from"} | look | {"servers": list(running.values()), "trust": trust}]
        part = trace[start:end]
        ops = [event.get("op", event["ev"]) for event in part if event["ev"] in ("call", "prepare", "invalidate")]
        last = [op for op in ops if op not in ("ask", "grant")][-1:]
        old = {id: server["trusted"] for id, server in running.items()}
        for n, event in enumerate(part):
            rest = part[:n] + part[n + 1:]
            if event["ev"] == "exit":
                yield "a server that never exits", before + rest + [idle]
                # Later than it may be: after a call that waits for it has returned
                started = max((m for m in range(n) if part[m]["ev"] == "start" and part[m]["id"] == event["id"]),
                              default=-1)
                trusted = part[started]["trusted"] if started >= 0 else old[event["id"]]
                for m in range(n, len(rest)):
                    if rest[m]["ev"] != "ret" or rest[m]["op"] not in ("revoke", "shutdown"):
                        continue
                    called = next(k for k, e in enumerate(rest) if e["ev"] == "call" and e["id"] == rest[m]["id"])
                    if rest[m]["op"] == "revoke" and trusted or rest[m]["op"] == "shutdown" and not any(
                            e["ev"] == "prepare" for e in rest[called:m]):
                        yield f"a server that outlives a {rest[m]['op']}", before + rest[:m + 1] + [event]
                        break
            if event["ev"] == "start" and not {"grant", "revoke"} & set(ops):
                # A restart takes the trust of the server that crashed.
                if (not trust) not in old.values():
                    yield "a server with the wrong trust", before + part[:n] + [event | {"trusted": not trust}]
        if "revoke" not in ops:
            yield "a revoke nobody asked for", before + part + [idle | {"suspended": True}]
        if not {"prepare", "ask"} & set(ops):
            yield "a server nobody asked for", before + part + [
                {"ev": "start", "id": 8, "slot": "worktree", "trusted": trust}]
        if last == ["prepare"] and idle["active"]:
            yield "a prepared server that does not answer", before + part + [idle | {"active": 0}]
        if idle["checkout"] and "checkout" in idle["slots"]:
            yield "a server whose checkout is gone", before + part + [idle | {"checkout": False}]
        if last and last[0] in ("clear", "shutdown"):
            yield "a checkout that was not deleted", before + part + [idle | {"checkout": True}]
        for event in part:
            if event["ev"] == "start":
                running[event["id"]] = {key: event[key] for key in ("id", "slot", "trusted")}
            elif event["ev"] == "exit":
                del running[event["id"]]
            elif event["ev"] == "call" and event["op"] in ("grant", "revoke"):
                trust = event["op"] == "grant"
        start, look = end + 1, {key: idle[key] for key in look}


def exact_data(traces, recordings):
    return {}, {}


def session_traces(path):
    trace = []
    for line in path.read_text().splitlines()[1:]:
        event = json.loads(line)
        for key in ("n", "version", "server", "running"):
            if key in event:
                event[key] = 999 if event[key] == "none" else int(event[key])
        if "changed" in event:
            event["changed"] = event["changed"] == "yes"
        trace.append(event)
    return [trace]


def tampered_session(trace):
    for n, event in enumerate(trace):
        # What does not fit shows by the time that the session is idle again. TLC would need minutes
        # for all that comes after.
        idle = next((m for m in range(n + 1, len(trace)) if trace[m]["ev"] == "idle"), n)
        before, after = trace[:n], trace[n + 1:idle + 1]
        what = event["ev"]
        same = [e for e in after if e.get("server") == event.get("server") and e["ev"] in ("open", "shut", "changed", "read")]
        if what in ("open", "shut", "changed") and same:
            yield "a message that was never sent", before + after
        if what == "read":
            yield "a question about another version", before + [event | {"version": event["version"] + 1}] + after
        if what == "ready":
            yield "a server that starts while the files change", before + [event | {"version": event["version"] + 1}] + after
        if what == "switched" and event["how"] == "ok" and not {
                "crash", "cancel", "close", "no files"} & {e["ev"] for e in before}:
            yield "a switch that fails for no reason", before + [event | {"how": "failed"}] + after
        if what == "spawn":
            yield "a second restart", before + [event, event] + after
        if what == "idle":
            if event["state"] == "unavailable":
                yield "a crash that the session does not know of", before + [event | {"state": "ready"}] + after
            yield "a server that nobody closes", before + [event | {"running": event["running"] + 1}] + after
        if what == "ret" and event["how"] == "ok":
            mine = {"id": event["id"], "n": event["n"]}
            unanswered = [e for e in before if not (e["ev"] == "answer" and mine.items() <= e.items())]
            yield "an answer that nobody gave", unanswered + [event] + after
            seen = {e["ev"] for e in before}
            if seen & {"cancel", "close", "switch"}:
                continue
            if {"ev": "drop"} | mine not in before:
                yield "a cancel that nobody asked for", before + [event | {"how": "nil"}] + after
            if "crash" not in seen:
                yield "an error without a crash", before + [event | {"how": "failed"}] + after


def session_data(traces, recordings):
    settles = {path.stem: '"settles":"yes"' in path.read_text().splitlines()[0] for path in recordings}
    return {"Settles": [settles[name] for name in traces]}, {}


def retry_traces(path):
    return [[json.loads(line) for line in path.read_text().splitlines()]]


def tampered_retry(trace):
    for n, event in enumerate(trace):
        before, after = trace[:n], trace[n + 1:]
        what = event["ev"]
        if what == "request":
            yield "a request sent twice", before + [event, event] + after
        if what == "told" and event["how"] != "text":
            yield "a round that ends twice", before + [event, event] + after
            other = "done" if event["how"] == "error" else "error"
            yield "a round that ends otherwise", before + [event | {"how": other}] + after
        if what == "told" and event["how"] == "text":
            silent = [e for e in before if not (e["ev"] in ("show", "answer") and e["r"] == event["r"])]
            yield "a text nobody sent", silent + [event] + after


def retry_data(traces, recordings):
    rounds = [event["r"] for path in recordings for event in retry_traces(path)[0] if "r" in event]
    return {}, {"MaxRound": max(rounds)}


def budget_traces(path):
    return [[json.loads(line) for line in path.read_text().splitlines()[1:]]]


def tampered_budget(trace):
    for n, event in enumerate(trace):
        before, after = trace[:n], trace[n + 1:]
        what = event["ev"]
        if what == "results":
            yield "rounds that are not counted", before + [event | {"round": event["round"] + 1}] + after
            left = 4 if event["left"] == 99 else 99 if event["left"] == 4 else event["left"] + 1
            yield "a wrong number of rounds left", before + [event | {"left": left}] + after
            if event["ran"] or event["refused"]:
                swapped = {"ran": event["refused"], "refused": event["ran"]}
                yield "lookups that ran past the limit, or did not before it", before + [event | swapped] + after
        if what == "end":
            other = "contextLimit" if event["how"] == "roundLimit" else "roundLimit"
            yield "a run that ends otherwise", before + [event | {"how": other}] + after
            if after:
                yield "a run that ends without a word", before + after
        if what == "ask" and event["continuing"] and after[:1] != [{"ev": "stop"}]:
            yield "a second reminder", before + [event, {"ev": "done", "over": False, "calls": []}, event] + after


def budget_data(traces, recordings):
    terminal = {path.stem: '"terminal":true' in path.read_text().splitlines()[0] for path in recordings}
    return {"Terminal": [terminal[name] for name in traces]}, {}


def tla(value):
    if isinstance(value, bool):
        return str(value).upper()
    if isinstance(value, dict):
        return "[" + ", ".join(f"{key} |-> {tla(item)}" for key, item in value.items()) + "]"
    if isinstance(value, list):
        return "<<" + ", ".join(map(tla, value)) + ">>"
    return json.dumps(value)


def reached(jar, model, trace_spec, traces, definitions, constants):
    """How many events of each trace the model can follow."""
    with tempfile.TemporaryDirectory() as work:
        for name in (f"{model}.tla", f"{trace_spec}.tla", f"{trace_spec}.cfg"):
            shutil.copy(SPECS / name, work)
        with open(Path(work, f"{trace_spec}.cfg"), "a") as config:
            config.writelines(f"CONSTANT {name} = {value}\n" for name, value in constants.items())
        body = ",\n".join(map(tla, traces))
        defined = "".join(f"{name} == {tla(value)}\n" for name, value in definitions.items())
        Path(work, f"{trace_spec}Data.tla").write_text(
            f"---- MODULE {trace_spec}Data ----\n{defined}Traces == <<\n{body}\n>>\n====\n")
        run = subprocess.run(
            ["java", "-XX:+UseParallelGC", "-Xmx3g", f"-Djava.io.tmpdir={work}", "-cp", str(Path(jar).resolve()), "tlc2.TLC",
             "-workers", "1", "-deadlock", trace_spec],
            cwd=work, capture_output=True, text=True, timeout=600)
    if run.returncode != 0:
        sys.exit(f"{run.stdout[-20000:]}{run.stderr}\nFAIL: TLC stopped with status {run.returncode}")
    furthest = [0] * len(traces)
    for t, i in re.findall(r'<<"reached", (\d+), (\d+)>>', run.stdout):
        furthest[int(t) - 1] = max(furthest[int(t) - 1], int(i) - 1)
    return furthest


KINDS = {
    "ai-traces": ("AIRunProtocol", "AIRunTrace", ai_traces, tampered_ai, ai_data),
    "workspace-traces": ("WorkspacePublication", "WorkspaceTrace", workspace_traces, tampered_workspace, workspace_data),
    "checkout-traces": ("CheckoutStore", "CheckoutTrace", checkout_traces, tampered_checkout, checkout_data),
    "trust-traces": ("TrustRevocation", "TrustTrace", trust_traces, tampered_trust, trust_data),
    "exact-traces": ("ExactCoordinator", "ExactTrace", exact_traces, tampered_exact, exact_data),
    "session-traces": ("LSPSessionClient", "LSPSessionTrace", session_traces, tampered_session, session_data),
    "retry-traces": ("AIRetry", "AIRetryTrace", retry_traces, tampered_retry, retry_data),
    "budget-traces": ("AIRunBudget", "AIRunBudgetTrace", budget_traces, tampered_budget, budget_data),
    "lsp-traces": ("LSPPipe", "LSPPipeTrace", lsp_traces, tampered_lsp, lsp_data),
}


def main():
    if len(sys.argv) != 3 or Path(sys.argv[2]).name not in KINDS:
        sys.exit(__doc__)
    jar, directory = sys.argv[1], Path(sys.argv[2])
    model, trace_spec, traces_in, tampered, data = KINDS[directory.name]
    recordings = sorted(directory.glob("*.jsonl"))
    real = [(path.stem, trace) for path in recordings for trace in traces_in(path)]
    if not real:
        sys.exit(f"FAIL: no recorded runs in {directory}")
    changed = []
    for name, original in real:
        every = list(tampered(original))
        # Long runs can be changed in very many places; some of them, all along the run, will do.
        changed += [(name, what, trace) for what, trace in every[::len(every) // 20 + 1]]
    # Counting how far each trace got needs a TLC with one worker, so a few of them share the traces.
    every = [(name, trace) for name, *_, trace in real + changed]
    shares = min(4, os.cpu_count() or 1, len(every))

    def check(share):
        names, traces = zip(*every[share::shares])
        return reached(jar, model, trace_spec, traces, *data(names, recordings))

    furthest = [0] * len(every)
    with ThreadPoolExecutor(shares) as pool:
        for share, counts in enumerate(pool.map(check, range(shares))):
            furthest[share::shares] = counts
    failed = False
    for (name, trace), count in zip(real, furthest):
        if count < len(trace):
            failed = True
            print(f"FAIL: {name}: {model}.tla does not allow event {count + 1} of {len(trace)}", file=sys.stderr)
            for n, event in enumerate(trace[:count + 1], 1):
                print(f"  {'>' if n > count else ' '} {n} {json.dumps(event)}", file=sys.stderr)
    for (name, what, trace), count in zip(changed, furthest[len(real):]):
        if count == len(trace):
            failed = True
            print(f"FAIL: the check accepts {name} with {what}", file=sys.stderr)
    if failed:
        sys.exit(1)
    events = sum(len(trace) for _, trace in real)
    print(f"PASS: {len(real)} recorded runs ({events} events) are behaviours of {model}.tla; "
          f"{len(changed)} changed ones are not")


if __name__ == "__main__":
    main()
