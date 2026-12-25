#!/usr/bin/env python3
"""external.py TOOL REPOS RUNS pilot|rest [LIMIT]: asks pi, omp or devin the questions, two at a time.

Same model, medium effort, reading tools only, none of the user's extensions, skills or servers.
Writes RUNS/TOOL/ID/result.json with the fields the Cairn test build writes, and keeps the raw output.
A question with a result is not asked again. Stops when LIMIT input tokens are used, all tools together,
or when a tool reports a used-up quota or a refused sign-in."""
import concurrent.futures, json, os, pathlib, re, signal, subprocess, sys, threading, time
from jobs import MODEL, chosen, project, spent
HERE = pathlib.Path(__file__).resolve().parent
QUIET = ["--no-session", "--no-extensions", "--no-skills", "--no-context-files"]
STOP = re.compile(r"usage.?limit|rate.?limit|quota|unauthori[sz]ed|\b(401|403|429)\b|not (logged|signed) in", re.I)

OMP = "/opt/homebrew/Cellar/omp/19.8.14/bin/omp"  # by version: omp and devin update themselves
DEVIN = os.path.expanduser("~/.local/share/devin/cli/_versions/3000.18.2/bin/devin")

def command(tool, out, question):
    if tool == "pi":
        return ["pi", "-p", "--mode", "json", "--model", f"openai-codex/{MODEL}", "--thinking", "medium",
                "--tools", "read,grep,find,ls", *QUIET, "--no-prompt-templates", "--no-mcp", "--no-approve", question]
    if tool == "omp":
        return [OMP, "-p", "--config", str(HERE / "omp.yml"), "--mode", "json", "--model", f"openai-codex/{MODEL}", "--thinking", "medium",
                "--tools", "read,grep,glob", "--no-tools", *QUIET, "--no-rules", "--no-title", "--no-judge",
                "--no-spotlight", question]
    return [DEVIN, "-p", "--process-model", "in-process", "--model", MODEL.replace(".", "-") + "-medium", "--config", str(HERE / "devin.json"),
            "--respect-workspace-trust", "false", "--export", str(out / "export.json"), "--", question]  # without -- it is taken for a path

def lines(path):
    for line in path.read_text(errors="replace").splitlines():
        try: event = json.loads(line)
        except ValueError: continue
        if isinstance(event, dict): yield event

def read_pi(out, log):
    """pi and omp print one JSON object per event; a finished model reply is a message_end."""
    rounds, steps, answer, error = [], [], "", ""
    for event in lines(log):
        message = event.get("message") or {}
        if event.get("type") != "message_end" or message.get("role") != "assistant": continue
        parts = [p for p in message.get("content") or [] if isinstance(p, dict)]
        calls = [p for p in parts if p.get("type") == "toolCall"]
        u = message.get("usage") or {}
        cached = u.get("cacheRead") or 0
        rounds.append(dict(calls=[c.get("name") for c in calls], cached=cached, output=u.get("output") or 0,
                           input=(u.get("input") or 0) + cached + (u.get("cacheWrite") or 0)))
        steps += [dict(kind=c.get("name"), subject=json.dumps(c.get("arguments"), ensure_ascii=False)[:300]) for c in calls]
        text = "".join(p.get("text") or "" for p in parts if p.get("type") == "text")
        answer = "" if calls else text
        error = message.get("errorMessage") or ""
    return dict(rounds=rounds, steps=steps, answer=answer, error=error)

def read_devin(out, log):
    """The exported trajectory: steps with a source, a message, tool calls and token metrics."""
    data = json.loads((out / "export.json").read_text())
    rounds, steps, answer = [], [], ""
    for step in data.get("steps") or []:
        if step.get("source") != "agent": continue
        calls, m = step.get("tool_calls") or [], step.get("metrics") or {}
        rounds.append(dict(calls=[c.get("function_name") for c in calls], input=m.get("prompt_tokens") or 0,
                           cached=m.get("cached_tokens") or 0, output=m.get("completion_tokens") or 0))
        steps += [dict(kind=c.get("function_name"), subject=json.dumps(c.get("arguments"), ensure_ascii=False)[:300]) for c in calls]
        if step.get("message") and not calls: answer = step["message"]
    total = data.get("final_metrics") or {}
    return dict(rounds=rounds, steps=steps, answer=answer, error="", input=total.get("total_prompt_tokens"),
                cached=total.get("total_cached_tokens"), output=total.get("total_completion_tokens"))

def ask(tool, repos, runs, q):
    out = runs / tool / q["id"]; result = out / "result.json"
    if result.exists(): return ""
    out.mkdir(parents=True, exist_ok=True)
    stamp = int(time.time()); log, err = out / f"events-{stamp}.jsonl", out / f"stderr-{stamp}.txt"
    start, status = time.monotonic(), "ok"
    with open(log, "w") as o, open(err, "w") as e:
        p = subprocess.Popen(command(tool, out, q["question"]), cwd=project(repos, q), stdin=subprocess.DEVNULL,
                             env={**os.environ, "DEVIN_SESSIONS_DIR": str(runs / "devin-sessions")},  # not among the user's
                             stdout=o, stderr=e, start_new_session=True)
        try:
            if p.wait(900): status = "failed"
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGTERM); status = "timeout"
    seconds = time.monotonic() - start
    try: got = (read_devin if tool == "devin" else read_pi)(out, log)
    except (OSError, ValueError) as problem: got = dict(rounds=[], steps=[], answer="", error=f"unreadable output: {problem}")
    if not got["answer"]: status = "failed" if status == "ok" else status
    if status != "ok": got["error"] = (got["error"] + " " + (log.read_text(errors="replace")[-600:] if tool == "devin" else "") + " " + err.read_text(errors="replace")[-600:]).strip()
    for key in ("input", "cached", "output"):
        if got.get(key) is None: got[key] = sum(r[key] for r in got["rounds"])
    refused = status != "ok" and STOP.search(got["error"])  # to be asked again another time
    (out / "refused.json" if refused else result).write_text(json.dumps(dict(question=q["question"], model=MODEL, status=status, seconds=seconds, timestamp=time.time(), **got),
                                 indent=1, ensure_ascii=False))
    print(tool, q["id"], status, "rounds", len(got["rounds"]), "input", got["input"], "cached", got["cached"], f"{seconds:.0f} s", got["error"][:200], flush=True)
    return got["error"] if refused else ""

if __name__ == "__main__":
    tool, repos, runs, phase = sys.argv[1:5]; limit = int(sys.argv[5]) if len(sys.argv) > 5 else 20_000_000
    assert tool in ("pi", "omp", "devin")
    runs = pathlib.Path(runs).resolve(); queue = iter(chosen(phase)); lock = threading.Lock(); stop = []
    def work():
        while not stop:
            with lock: q = next(queue, None)
            if q is None: return
            if spent(runs) >= limit: stop.append("input token limit"); return
            if reason := ask(tool, repos, runs, q): stop.append(reason)
    with concurrent.futures.ThreadPoolExecutor(2) as pool:
        for f in [pool.submit(work) for _ in range(2)]: f.result()
    if stop: sys.exit(f"{tool} stopped: {stop[0]}")
