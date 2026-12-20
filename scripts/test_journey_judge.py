"""Run with python3 scripts/test_journey_judge.py. No network or credentials."""
from contextlib import redirect_stderr
import hashlib
import io
import json
from pathlib import Path
import tempfile
import unittest

import journey_judge as judge


class JudgeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.task = dict(project=".", id="private-id", question="用户问题",
                         facts=[dict(claim="参考", any=["file:1-1"])],
                         forbidden=["禁止"], links=[])
        source = "参考源码\n引用源码\n".encode()
        (self.root / "file").write_bytes(source)
        self.route = dict(question=self.task["question"], model="model-secret", id="route-id",
                          steps=[dict(path="file", startLine=2, endLine=2, title="步骤", explanation="解释",
                                      connection="衔接", arm="group-secret")],
                          contentIDs={"file": dict(algorithm=1, bytes=list(hashlib.sha256(source).digest()))})
        self.verdict = dict(steps=[dict(supported=False, relevant=True, link=True, reason="证据不足")],
                            facts=[False], severe=True, violations=[0], reason="有误")
        judge.write_json(self.root / "result.json", dict(status="ok", route=self.route, seconds=978.51))

    def test_metadata_blindness_and_exact_source(self):
        status, job = judge.job(self.root, self.task, self.root, False)
        self.assertEqual(status, "prepared")
        self.assertEqual(job["output"], str(self.root))
        q = job["question"]
        for marker in ("private-id", "route-id", "group-secret", "model-secret", "978.51", str(self.root)):
            self.assertNotIn(marker, q)
        payload = json.loads(q.splitlines()[-1])
        self.assertEqual(payload["steps"][0]["source"], "引用源码")
        self.assertEqual(payload["facts"][0]["any"][0]["source"], "参考源码")
        (self.root / "file").write_text("changed")
        with self.assertRaisesRegex(ValueError, "SHA-256"):
            judge.job(self.root, self.task, self.root, True)

    def test_conclusion_job_is_uniform_and_requires_real_boolean_and_reason(self):
        legacy = judge.prompt(self.route, self.task, self.root)
        self.assertNotIn("conclusionSupported", legacy)
        prompts = [judge.prompt(dict(self.route, arm=arm, conclusionReads=i), self.task, self.root, True)
                   for i, arm in enumerate("DHI")]
        self.assertEqual(len(set(prompts)), 1)
        self.assertIn("conclusionSupported", prompts[0])
        valid = dict(self.verdict, conclusionSupported=False, conclusionReason="反例")
        self.assertEqual(judge.validate(json.dumps(valid), 1, self.task, True), valid)
        for obj in [self.verdict, dict(valid, conclusionSupported=1), dict(valid, conclusionReason=" ")]:
            with self.assertRaises(ValueError):
                judge.validate(json.dumps(obj), 1, self.task, True)
        with self.assertRaises(ValueError):
            judge.validate(json.dumps(valid), 1, self.task)

    def test_bad_dimensions_flags_reason_and_duplicate_keys(self):
        for change in [dict(steps=[]), dict(steps=[dict(self.verdict["steps"][0], link=0)]),
                       dict(facts=[1]), dict(violations=[True]), dict(violations=[1]),
                       dict(violations=[0, 0]), dict(reason=" ")]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                judge.validate(json.dumps({**self.verdict, **change}), 1, self.task)
        with self.assertRaisesRegex(ValueError, "duplicate key"):
            judge.validate('{"facts":[],"facts":[true]}', 1, self.task)

    def test_bad_raw_preserved_and_fenced_retry_accepted_once(self):
        raw = self.root / "judge-raw.txt"
        raw.write_text("not JSON")
        with redirect_stderr(io.StringIO()):
            self.assertEqual(judge.job(self.root, self.task, self.root, True)[0], "retry")
        self.assertEqual((self.root / "judge-raw-1.txt").read_text(), "not JSON")
        fence = chr(96) * 3
        raw.write_text(f"{fence}json\n{json.dumps(self.verdict)}\n{fence}")
        self.assertEqual(judge.job(self.root, self.task, self.root, True), ("graded", None))
        self.assertEqual(json.loads((self.root / "judge.json").read_text()), self.verdict)
        self.assertEqual(judge.job(self.root, self.task, self.root, False), ("graded", None))

    def test_missing_reply_does_not_loop_or_count_as_a_pass(self):
        with redirect_stderr(io.StringIO()):
            self.assertEqual(judge.job(self.root, self.task, self.root, True)[0], "retry")
            self.assertEqual(judge.job(self.root, self.task, self.root, True), ("ungraded", None))
            self.assertEqual(judge.job(self.root, self.task, self.root, False), ("ungraded", None))
        self.assertFalse((self.root / "judge.json").exists())


if __name__ == "__main__":
    unittest.main()
