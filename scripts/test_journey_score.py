"""Run with python3 scripts/test_journey_score.py."""
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import subprocess
import sys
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

    def generation_jobs(self, arms):
        gold = self.gold / "project.json"
        sample = json.loads(gold.read_text())[0]
        gold.write_text(json.dumps([dict(sample, id=f"q{i}", question=f"Question {i}") for i in range(30)]))
        out = self.root / "jobs.json"
        subprocess.run([sys.executable, "-B", str(Path(__file__).with_name("journey_jobs.py")),
                        "--gold", str(self.gold), "--projects", str(self.root), "--runs", str(self.root),
                        "--arms", arms, "--out", str(out)], check=True, capture_output=True)
        return json.loads(out.read_text())

    def test_balanced_generation_order_and_no_reference_leakage(self):
        for arms in ("A,D,E", "D,F,H", "D,H,I"):
            with self.subTest(arms=arms):
                self.check_three_arm_order(arms)

    def check_three_arm_order(self, arms):
        jobs = self.generation_jobs(arms)
        self.assertEqual(len(set(j["output"] for j in jobs)), 270)
        firsts = defaultdict(set)
        for offset in range(0, len(jobs), 90):
            orders = Counter()
            for i in range(offset, offset + 90, 3):
                group = jobs[i:i + 3]
                self.assertEqual({j["arm"] for j in group}, set(arms.split(",")))
                self.assertEqual(len({j["question"] for j in group}), 1)
                for job in group:
                    self.assertEqual(set(job), {"project", "arm", "question", "output"})
                    self.assertRegex(job["question"], r"^Question [0-9]+$")
                orders[tuple(j["arm"] for j in group)] += 1
                firsts[group[0]["question"]].add(group[0]["arm"])
            self.assertEqual(sorted(orders.values()), [5] * 6)
        self.assertTrue(all(len(arms) == 3 for arms in firsts.values()))

    def test_four_way_rotations_balance_positions_and_orders(self):
        jobs = self.generation_jobs("A,D,F,G")
        self.assertEqual(len({j["output"] for j in jobs}), 360)
        orders = Counter()
        locations = defaultdict(set)
        for offset in range(0, len(jobs), 120):
            positions = [Counter() for _ in range(4)]
            for i in range(offset, offset + 120, 4):
                group = jobs[i:i + 4]
                arms = tuple(job["arm"] for job in group)
                self.assertEqual(set(arms), set("ADFG"))
                self.assertEqual(len({job["question"] for job in group}), 1)
                orders[arms] += 1
                for pos, arm in enumerate(arms):
                    locations[group[0]["question"], arm].add(pos)
                    positions[pos][arm] += 1
            for counts in positions:
                self.assertEqual(sorted(counts.values()), [7, 7, 8, 8])
        self.assertEqual(len(orders), 24)
        self.assertEqual(set(orders.values()), {3, 4})
        self.assertTrue(all(len(positions) == 3 for positions in locations.values()))

    def test_recovery_counts_include_final_failures_and_keep_combined_time(self):
        cases = [
            dict(firstFailure="", recovered=False, retries=0, evidenceReads=2),
            dict(firstFailure="timeout", recovered=True, retries=1, evidenceReads=4),
            dict(status="error", firstFailure="provider", recovered=False, retries=2),
            dict(status="timeout", firstFailure="timeout", recovered=False, retries=0),
            {},
        ]
        for i, fields in enumerate(cases, 1):
            target = self.root / "H/q" / str(i)
            target.mkdir(parents=True)
            raw = dict(status="ok", arm="H", seconds=15 if i == 2 else 5, route=self.route)
            raw.update(fields)
            (target / "result.json").write_text(json.dumps(raw))
        target = self.root / "F/q/2"
        target.mkdir(parents=True)
        (target / "result.json").write_text(json.dumps(dict(status="ok", arm="F", seconds=10, route=self.route)))
        report = score.report(self.tasks, ["D", "F", "H"], 6, self.root, self.root)
        h = report["arms"]["H"]
        self.assertEqual(h["recovery"]["firstReasons"], {"timeout": 2, "provider": 1})
        self.assertEqual(h["recovery"]["finalFailures"], 3)
        self.assertEqual(h["eligible"]["evidenceReads"], 2)
        self.assertEqual(report["paired"]["F→H"]["timeSaved"]["estimate"], -.5)
        self.assertIn("|H|3 / 4|2 / 4|3|1 / 3|3 / 6|3.00|", score.markdown(report))

    def test_conclusion_pairing_excludes_ungraded_runs_and_ignores_missing_counts(self):
        base = dict(facts=[False, True], severe=False, violations=[], reason="review",
                    steps=[dict(supported=True, relevant=True, link=True, reason="step")])
        for arm in "DHI":
            for rep in range(1, 3):
                folder = self.root / arm / "q" / str(rep)
                folder.mkdir(parents=True)
                result = dict(status="ok", seconds=10, route=self.route)
                if arm == "I" and rep == 1:
                    result.update(conclusionReads=4, conclusionChecks=2)
                (folder / "result.json").write_text(json.dumps(result))
                verdict = dict(base)
                if arm != "H" or rep != 2:
                    verdict.update(conclusionSupported=(arm == "I"), conclusionReason="support")
                (folder / "judge.json").write_text(json.dumps(verdict))
        result = score.report(self.tasks, list("DHI"), 2, self.root, self.root)
        self.assertEqual(result["arms"]["H"]["judged"], 1)
        self.assertEqual(result["arms"]["I"]["mean"]["conclusionReads"], 4)
        self.assertEqual(result["paired"]["H→I"]["conclusionSupported"]["pairs"], 1)
        self.assertEqual(result["paired"]["D→I"]["conclusionSupported"]["estimate"], 1)
        self.assertEqual(result["paired"]["D→I"]["support"]["estimate"], 0)
        self.assertIn("|I|2 / 2|100.0%|4.00|2.00|", score.markdown(result))

    def test_fast_plan_diagnostics_do_not_count_missing_fields_as_zero(self):
        for i, fields in enumerate([{}, dict(planLocal=False, plannedTerms=4, patchSteps=2,
                                             repairFallback=False, planFailure="timeout"),
                                     dict(planLocal=True, plannedTerms=6, repairFallback=True)], 1):
            target = self.root / "G/q" / str(i)
            target.mkdir(parents=True)
            (target / "result.json").write_text(json.dumps(dict(status="ok", arm="G", seconds=6,
                                                                  route=self.route, **fields)))
        result = score.report(self.tasks, list("ADFG"), 3, self.root, self.root)
        stats = result["arms"]["G"]
        self.assertEqual(stats["planFailures"], {"timeout": 1})
        self.assertEqual(stats["eligible"]["patchSteps"], 1)
        self.assertEqual(stats["mean"]["planLocal"], .5)
        self.assertEqual(stats["mean"]["plannedTerms"], 5)
        self.assertEqual(stats["mean"]["repairFallback"], .5)
        self.assertEqual(len(result["paired"]), 6)
        self.assertIn("|G|50.0%|5.00|2.00|50.0%|", score.markdown(result))

    def test_extra_metrics_use_only_reported_successes(self):
        for i, fields in enumerate([{}, dict(planSeconds=0, extraReads=3, checkedClaims=8, weakClaims=1,
                                             decisionSeconds=1.1, revised=True, planFallback=False),
                                     dict(planSeconds=3, revised=False)], 1):
            target = self.root / "E/q" / str(i)
            target.mkdir(parents=True)
            (target / "result.json").write_text(json.dumps(dict(status="ok", arm="E", seconds=6,
                                                                  route=self.route, **fields)))
        result = score.report(self.tasks, ["A", "D", "E"], 3, self.root, self.root)
        stats = result["arms"]["E"]
        self.assertEqual(stats["ok"], 3)
        self.assertEqual(stats["eligible"]["weakClaims"], 1)
        self.assertEqual(stats["mean"]["planSeconds"], 1.5)
        self.assertEqual(stats["mean"]["revised"], .5)
        self.assertEqual(stats["mean"]["planFallback"], 0)
        self.assertIn("|E|1.50|3.00|8.00|1.00|1.10|50.0%|0.0%|", score.markdown(result))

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
