"""Run with python3 scripts/test_journey_score.py."""
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

import journey_score as score


class ScoringTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.project = self.root / "project"
        self.project.mkdir()
        raw = "input\r\n处理中\noutput\n".encode()
        self.file = self.project / "entry.swift"
        self.file.write_bytes(raw)
        self.gold = self.root / "gold"
        self.gold.mkdir()
        (self.gold / "project.json").write_text(json.dumps([{
            "id": "q", "question": "How?",
            "facts": [{"claim": "input", "any": ["entry.swift:1-2"]},
                      {"claim": "output", "any": ["entry.swift:3-3", "entry.swift:2-2"]}],
            "forbidden": ["no output"], "links": [[0, 1, "data"]],
        }]))
        self.tasks = score.load_gold(self.gold, self.root)
        self.route = {
            "question": "How?",
            "steps": [dict(path=self.file.name, startLine=2, endLine=2, title="input", explanation="…", connection="…")],
            "contentIDs": {self.file.name: {"algorithm": 1, "bytes": list(hashlib.sha256(raw).digest())}},
        }

    def test_partial_alternative_hit_and_failed_semantic_review(self):
        location = self.root / "A/q/1"
        location.mkdir(parents=True)
        (location / "result.json").write_text(json.dumps(dict(status="ok", seconds=5, route=self.route)))
        (location / "judge.json").write_text(json.dumps({
            "facts": [False, False], "violations": [0], "severe": True, "reason": "contradiction",
            "steps": [dict(supported=False, relevant=True, link=True, reason="unsupported")],
        }))
        result = score.report(self.tasks, ["A", "B"], 3, self.root, self.root)
        s = result["arms"]["A"]
        self.assertEqual(s["coverageAll"], 1 / 3)
        self.assertEqual(s["mean"]["endpoints"], 1)
        self.assertEqual(s["mean"]["contained"], .5)
        self.assertEqual(s["mean"]["facts"], 0)
        self.assertEqual(s["severe"], 1)
        self.assertIsNone(s["mean"]["link"])
        self.assertEqual(result["paired"]["A→B"]["completion"]["pairs"], 3)
        self.assertNotIn("timeSaved", result["paired"]["A→B"])
        self.assertIn("0 / 3", score.markdown(result))

    def test_wrong_file_version_and_phantom_trailing_line(self):
        self.route["steps"][0]["endLine"] = 4
        with self.assertRaisesRegex(ValueError, "invalid citation"):
            score.evidence(self.route, self.tasks["q"], self.project)
        self.route["steps"][0]["endLine"] = 2
        self.file.write_bytes(b"new\ndata\nhere\n")
        with self.assertRaisesRegex(ValueError, "SHA-256"):
            score.evidence(self.route, self.tasks["q"], self.project)
        with self.assertRaises(ValueError):
            score.source(self.project, "../gold/project.json")

    def test_prefetch_partial_read_is_not_full_evidence(self):
        self.route["steps"][0].update(startLine=1, endLine=3)
        m = score.prefetch_metrics(self.route, self.tasks["q"], ["entry.swift:2-2", "other.swift:1-3"])
        self.assertEqual(m["prefetchGold"], 1)  # The second fact has an alternative.
        self.assertEqual(m["prefetchOverlap"], 1)
        self.assertEqual(m["prefetchFull"], 0)

    def test_repeat_matching_and_question_weighting(self):
        good = dict(ok=True, seconds=10, coverage=1)
        missing = dict(ok=False)
        a = {("q", 1): good, ("q", 2): good, ("q", 3): missing, ("r", 1): good}
        b = {("q", 1): dict(good, seconds=5), ("q", 2): dict(good, seconds=5),
             ("q", 3): good, ("r", 1): dict(good, seconds=20)}
        delta = score.compare(a, b)
        # q is 50% faster, r takes twice as long. Repeats cannot outweigh r.
        self.assertEqual(delta["timeSaved"]["pairs"], 3)
        self.assertEqual(delta["timeSaved"]["questions"], 2)
        self.assertEqual(delta["timeSaved"]["estimate"], -.25)
        self.assertEqual(delta["timeSaved"]["ci95"], [-1, .5])
        self.assertEqual(delta["completion"]["estimate"], 1 / 6)


if __name__ == "__main__":
    unittest.main()
