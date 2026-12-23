#!/usr/bin/env python3
"""The 64 runs: 8 files x 2 models x 2 versions x 2 repetitions.

  jobs.py spent  <runs>                                      input tokens used so far, interrupted runs included
  jobs.py make   <runs> <projects> <old|new> <rep> <out> [--pilot] [--small MODEL]
"""
import argparse, json, pathlib
FILES = [  # project, file, language; the first two are the pilot
    ("Cairn", "Sources/CodeInsightEngine/SSHTransport.swift", "Swift"),
    ("morphic", "lib/agents/researcher.tsx", "TypeScript"),
    ("swift-argument-parser", "Sources/ArgumentParser/Parsing/ArgumentSet.swift", "Swift"),
    ("Cairn", "Helpers/cairn-ai/src/main.rs", "Rust"),
    ("ripgrep-14.1.1", "crates/core/main.rs", "Rust"),
    ("cobra", "completions.go", "Go"),
    ("mcp-python-sdk", "src/mcp/client/session.py", "Python"),
    ("morphic", "components/chat-panel.tsx", "TypeScript"),
]
LARGE, SMALL = "gpt-6.2-sol", "gpt-6-luna"

def spent(runs):
    total = 0
    for log in pathlib.Path(runs).rglob("events-*.jsonl"):
        for line in log.read_text(errors="replace").splitlines():
            try: total += json.loads(line).get("input_tokens") or 0
            except ValueError: pass
    return total

if __name__ == "__main__":
    p = argparse.ArgumentParser(); s = p.add_subparsers(dest="do", required=True)
    a = s.add_parser("spent"); a.add_argument("runs")
    a = s.add_parser("make")
    for name in ("runs", "projects", "version", "rep", "out"): a.add_argument(name)
    a.add_argument("--pilot", action="store_true"); a.add_argument("--small", default=SMALL)
    o = p.parse_args()
    if o.do == "spent":
        print(spent(o.runs))
    else:
        jobs = []
        projects, runs = pathlib.Path(o.projects).resolve(), pathlib.Path(o.runs).resolve()
        for i, (project, file, _) in enumerate(FILES[:2] if o.pilot else FILES):
            assert (projects / project / file).is_file(), projects / project / file
            for model in ((LARGE, o.small) if i % 2 == 0 else (o.small, LARGE)):
                name = f"{project}__{file.replace('/', '_')}"
                jobs.append(dict(project=str(projects / project), file=file, model=model,
                                 output=str(runs / o.version / model / name / f"r{o.rep}")))
        pathlib.Path(o.out).write_text(json.dumps(jobs, indent=1))
        print(len(jobs), "jobs")
