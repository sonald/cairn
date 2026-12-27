#!/usr/bin/env python3
"""Checks recorded AI runs against specs/tla/AIRunProtocol.tla (see specs/tla/AIRunTrace.tla).

usage: python3 scripts/check-ai-traces.py <tla2tools.jar> <trace dir>

The Swift tests write one <test>.jsonl per helper (AITrace in Tests/CodeInsightAITests). Every
conversation in it must be a behaviour of the model. To show that the check can fail, each
one is also changed in ways the code never behaves, and TLC must refuse every one.
"""
import json
import re
import shutil
import subprocess
import sys
import tempfile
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


def traces_in(path):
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


def tampered(trace):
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


def tla(value):
    if isinstance(value, dict):
        return "[" + ", ".join(f"{key} |-> {tla(item)}" for key, item in value.items()) + "]"
    if isinstance(value, list):
        return "<<" + ", ".join(map(tla, value)) + ">>"
    return json.dumps(value)


def reached(jar, traces, ask_may_fail):
    """How many events of each trace the model can follow."""
    with tempfile.TemporaryDirectory() as work:
        for name in ("AIRunProtocol.tla", "AIRunTrace.tla", "AIRunTrace.cfg"):
            shutil.copy(SPECS / name, work)
        body = ",\n".join(map(tla, traces))
        may_fail = ", ".join("TRUE" if fails else "FALSE" for fails in ask_may_fail)
        Path(work, "AIRunTraceData.tla").write_text(
            f"---- MODULE AIRunTraceData ----\n\nAskMayFail == <<{may_fail}>>\nTraces == <<\n{body}\n>>\n====\n")
        run = subprocess.run(
            ["java", "-XX:+UseParallelGC", f"-Djava.io.tmpdir={work}", "-cp", str(Path(jar).resolve()), "tlc2.TLC",
             "-workers", "1", "-deadlock", "AIRunTrace"],
            cwd=work, capture_output=True, text=True, timeout=600)
    if run.returncode != 0:
        sys.exit(f"{run.stdout}{run.stderr}\nFAIL: TLC stopped with status {run.returncode}")
    furthest = [0] * len(traces)
    for t, i in re.findall(r'<<"reached", (\d+), (\d+)>>', run.stdout):
        furthest[int(t) - 1] = max(furthest[int(t) - 1], int(i) - 1)
    return furthest


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    recordings = sorted(Path(sys.argv[2]).glob("*.jsonl"))
    real = [(path.stem, trace) for path in recordings for trace in traces_in(path)]
    failing = {path.stem for path in recordings if '"ask failed"' in path.read_text()}
    if not real:
        sys.exit(f"FAIL: no recorded AI runs in {sys.argv[2]}")
    changed = [(name, what, trace) for name, original in real for what, trace in tampered(original)]
    furthest = reached(sys.argv[1], [trace for _, trace in real] + [trace for _, _, trace in changed],
                       [name in failing for name, *_ in real + changed])
    failed = False
    for (name, trace), count in zip(real, furthest):
        if count < len(trace):
            failed = True
            print(f"FAIL: {name}: AIRunProtocol.tla does not allow event {count + 1} of {len(trace)}", file=sys.stderr)
            for n, event in enumerate(trace[:count + 1], 1):
                print(f"  {'>' if n > count else ' '} {n} {json.dumps(event)}", file=sys.stderr)
    for (name, what, trace), count in zip(changed, furthest[len(real):]):
        if count == len(trace):
            failed = True
            print(f"FAIL: the check accepts {name} with {what}", file=sys.stderr)
    if failed:
        sys.exit(1)
    events = sum(len(trace) for _, trace in real)
    print(f"PASS: {len(real)} recorded AI runs ({events} events) are behaviours of AIRunProtocol.tla; "
          f"{len(changed)} changed ones are not")


main()
