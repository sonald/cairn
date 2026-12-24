#!/usr/bin/env python3
"""Repository rules that used to live as prose in AGENTS.md.

python3 scripts/check-repo-rules.py               # working-tree checks
python3 scripts/check-repo-rules.py --commits A..B # also commit titles
"""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
failures = []


def fail(message):
    failures.append(message)


# Tests use Swift Testing (@Test, #expect), never XCTest.
for path in sorted(ROOT.glob("Tests/**/*.swift")) + sorted(ROOT.glob("Sources/**/*.swift")):
    if re.search(r"^\s*(@testable\s+)?import\s+XCTest\b", path.read_text(errors="replace"), re.M):
        fail(f"{path.relative_to(ROOT)}: use Swift Testing, not XCTest")

# docs/ holds one current document per topic; plans, milestones and backlogs
# belong to the task, history to Git.
DOC_TOPICS = {"README.md", "product.md", "architecture.md", "development.md", "testing.md"}
for path in sorted((ROOT / "docs").glob("*")):
    if path.is_file() and path.name not in DOC_TOPICS:
        fail(f"docs/{path.name}: not a topic document; fold it into {sorted(DOC_TOPICS)} or docs/evidence/")
    if path.is_dir() and path.name != "evidence":
        fail(f"docs/{path.name}/: only docs/evidence/ may hold subdirectories")

# Relative links in agent- and developer-facing Markdown must resolve.
markdown = [ROOT / "AGENTS.md", ROOT / "README.md", ROOT / "README.zh-CN.md"]
markdown += sorted((ROOT / "docs").rglob("*.md"))
markdown += sorted((ROOT / ".claude/skills").rglob("*.md"))
for path in markdown:
    if not path.exists():
        continue
    text = re.sub(r"```.*?```", "", path.read_text(), flags=re.S)
    for target in re.findall(r"\]\(([^)\s]+)\)", text):
        if re.match(r"[a-z]+:", target) or target.startswith("#"):
            continue
        file = target.split("#", 1)[0]
        if file and not (path.parent / file).exists():
            fail(f"{path.relative_to(ROOT)}: broken link {target}")


# The English and Chinese READMEs describe the same thing: same heading
# levels, link targets, bullet count and commands.
def readme_shape(name):
    text = (ROOT / name).read_text()
    other = {"README.md", "README.zh-CN.md"}
    return {
        "headings": [len(h) for h in re.findall(r"^(#+) ", text, re.M)],
        "links": sorted({t.split("#")[0] for t in re.findall(r"\]\(([^)\s]+)\)", text)} - other),
        "bullets": len(re.findall(r"^\s*[-*] ", text, re.M)),
        "code": re.findall(r"```.*?```", text, re.S),
    }


english, chinese = readme_shape("README.md"), readme_shape("README.zh-CN.md")
for key in english:
    if english[key] != chinese[key]:
        fail(f"README.md and README.zh-CN.md differ in {key}; update both")

# Commit titles: `type(scope): subject`.
if len(sys.argv) == 3 and sys.argv[1] == "--commits":
    titles = subprocess.check_output(["git", "log", "--format=%s", sys.argv[2]], cwd=ROOT, text=True)
    pattern = re.compile(r"^(fix|feat|docs|test|chore|refactor|perf|build|ci|style|revert)(\([a-z0-9/_.-]+\))?!?: \S")
    for title in titles.splitlines():
        if not pattern.match(title):
            fail(f"commit title not `type(scope): subject`: {title}")

for message in failures:
    print(f"FAIL: {message}", file=sys.stderr)
sys.exit(1 if failures else 0)
