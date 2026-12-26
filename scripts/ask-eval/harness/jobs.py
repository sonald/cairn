#!/usr/bin/env python3
"""The same questions for four tools.

  jobs.py clone REPOS                    the projects at their commits, one commit deep
  jobs.py cairn REPOS RUNS OUT pilot|rest   the job list the Cairn test build reads
  jobs.py effort REPOS RUNS OUT          the questions Cairn lost points on, twice each at medium and high effort
  jobs.py hint REPOS RUNS OUT            wp-calypso's caching question 12 times without and with a hint on searching
  jobs.py wide REPOS RUNS OUT            the other 11 questions and 6 new ones, once without and once with that hint
  jobs.py spent RUNS                     input tokens used so far, unfinished runs included
"""
import json, pathlib, subprocess, sys
MODEL = "gpt-6.2-sol"
QUESTIONS = json.loads((pathlib.Path(__file__).parent / "questions.json").read_text())

HINT = ("\n- More than one place can fit a question that describes behavior instead of naming code. Before you settle on "
        "one, search the whole project for a second behavior from the question; a name you guess finds only what is called that.")

def project(repos, question):
    return pathlib.Path(repos).resolve() / question["repository"].split("/")[-1]

def chosen(phase):
    assert phase in ("pilot", "rest")
    return [q for q in QUESTIONS if q["pilot"] == (phase == "pilot")]

def clone(repos):
    for q in {q["repository"]: q for q in QUESTIONS}.values():
        path = project(repos, q)
        git = lambda *a: subprocess.run(["git", "-C", str(path), *a], check=True)
        if not (path / ".git").exists():
            path.mkdir(parents=True, exist_ok=True)
            git("init", "-q")
            git("remote", "add", "origin", f"https://github.com/{q['repository']}")
        git("fetch", "-q", "--depth", "1", "origin", q["commit"])
        git("checkout", "-q", "--detach", q["commit"])
        print(path.name, q["commit"][:7], flush=True)

def usage(event):
    """Input tokens (cached ones included) one line of a kept log accounts for."""
    if "input_tokens" in event: return event["input_tokens"] or 0  # Cairn's helper
    if event.get("type") == "message_end" and event.get("message", {}).get("role") == "assistant":  # pi, omp
        u = event["message"].get("usage") or {}
        return sum(u.get(k) or 0 for k in ("input", "cacheRead", "cacheWrite"))
    return 0

def spent(runs):
    total = 0
    for log in pathlib.Path(runs).rglob("events-*.jsonl"):
        for line in log.read_text(errors="replace").splitlines():
            try: total += usage(json.loads(line))
            except (ValueError, AttributeError, TypeError): pass
    for result in pathlib.Path(runs).glob("devin/*/result.json"):
        total += json.loads(result.read_text())["input"]
    return total

if __name__ == "__main__":
    do, *a = sys.argv[1:]
    if do == "clone": clone(*a)
    elif do == "spent": print(spent(*a))
    elif do == "cairn":
        repos, runs, out, phase = a
        jobs = [dict(project=str(project(repos, q)), question=q["question"], model=MODEL,
                     output=str(pathlib.Path(runs).resolve() / "cairn" / q["id"])) for q in chosen(phase)]
        pathlib.Path(out).write_text(json.dumps(jobs, indent=1, ensure_ascii=False)); print(len(jobs), "jobs")
    elif do == "effort":
        repos, runs, out = a
        # genai reads the effort from the end of the model's name; without one the model uses medium.
        # Medium and high take turns, so that a slow hour meets both.
        lost = [q for q in QUESTIONS if q["id"] in ("7ba9a7", "7ba9b6", "7ba999", "7baa14", "7baa16")]
        jobs = [dict(project=str(project(repos, q)), question=q["question"], model=f"{MODEL}-{effort}",
                     output=str(pathlib.Path(runs).resolve() / f"{effort}-{time}" / q["id"]))
                for time in (1, 2) for q in lost for effort in ("medium", "high")]
        pathlib.Path(out).write_text(json.dumps(jobs, indent=1, ensure_ascii=False)); print(len(jobs), "jobs")
    elif do == "hint":
        repos, runs, out = a
        q = next(q for q in QUESTIONS if q["id"] == "7ba999")
        # Each pair runs side by side; who starts first takes turns.
        jobs = [dict(project=str(project(repos, q)), question=q["question"], model=MODEL, hint=HINT if arm == "new" else "",
                     output=str(pathlib.Path(runs).resolve() / f"{arm}-{time:02}" / q["id"]))
                for time in range(1, 13) for arm in (("old", "new") if time % 2 else ("new", "old"))]
        pathlib.Path(out).write_text(json.dumps(jobs, indent=1, ensure_ascii=False)); print(len(jobs), "jobs")
    elif do == "wide":
        repos, runs, out = a
        new = json.loads((pathlib.Path(__file__).parent / "questions-new.json").read_text())
        jobs = [dict(project=str(project(repos, q)), question=q["question"], model=MODEL, hint=HINT if arm == "new" else "",
                     output=str(pathlib.Path(runs).resolve() / arm / q["id"]))
                for i, q in enumerate([q for q in QUESTIONS if q["id"] != "7ba999"] + new)
                for arm in (("old", "new") if i % 2 else ("new", "old"))]
        pathlib.Path(out).write_text(json.dumps(jobs, indent=1, ensure_ascii=False)); print(len(jobs), "jobs")
    else: sys.exit(__doc__)
