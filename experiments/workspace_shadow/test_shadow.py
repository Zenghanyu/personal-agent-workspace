import json
import unittest
from pathlib import Path
from unittest.mock import Mock

from rl.policies import ALLOWED_CONTEXT_KEYS, FixedThresholdPolicy
from .analyze import arm_scores, by_action, profile_sensitivity
from .observer import Event, Shadow
from .run import experiment, trial


class ShadowTests(unittest.TestCase):
    def test_gate_precedes_policy(self):
        policy = Mock()
        shadow = Shadow(policy)
        for event in (Event("question", "resume", "autonomous"),
                      Event("permission", "resume", "autonomous"),
                      Event("not_granted", "chat", "autonomous"),
                      Event("completed", "chat", "assisted"),
                      Event("completed", "resume", "custom")):
            self.assertIsNone(shadow.observe(event))
        self.assertEqual(shadow.failures, 0)
        self.assertEqual([r["gate"] for r in shadow.rows],
                         ["mandatory_confirm"]*2 + ["fixed_deny"] + ["mandatory_confirm"]*2)
        self.assertTrue(all("context" not in r and not r["consulted"] for r in shadow.rows))
        policy.advise.assert_not_called()
        policy.update.assert_not_called()

    def test_context_contract_and_unknown_inputs(self):
        policy = Mock(wraps=FixedThresholdPolicy(0.5))
        shadow = Shadow(policy)
        for invalid in (Event("failed", "chat", "autonomous"), Event("completed", "unmapped", "custom"),
                        Event("completed", "chat", "x"), Event("completed", "chat", "autonomous", float("nan"))):
            shadow.observe(invalid)
        self.assertEqual(shadow.failures, 4)
        self.assertEqual(shadow.rows, [])
        policy.advise.assert_not_called()
        shadow.observe(Event("completed", "chat", "custom", 0.55, True))
        context = policy.advise.call_args.args[0]
        self.assertEqual(set(context.to_dict()), ALLOWED_CONTEXT_KEYS)
        policy.update.assert_not_called()
        self.assertTrue(shadow.rows[0]["suggested"])

    def test_unavailable_model_does_not_block_workspace(self):
        faulty = Mock()
        faulty.advise.side_effect = RuntimeError("fixture-only-private-error")
        sink = Shadow(faulty)
        result = trial(sink)
        self.assertEqual(result["calls"], dict(chat=8, resume=8, writes=1))
        self.assertEqual(result["draft"], "v1")
        self.assertEqual(sink.failures, 16)
        self.assertNotIn("fixture-only-private-error", json.dumps(sink.rows))

    def test_real_paired_api_and_replay(self):
        result = experiment()
        self.assertEqual(result["control"], result["shadow"])
        self.assertEqual(result["counts"], dict(observations=20, policy_calls=16, mandatory=3, denied=1,
                                               reference_remind=8, linucb_remind=11, disagreements=3))
        self.assertEqual([r["index"] for r in result["rows"] if r.get("fixed") != r.get("suggested")],
                         [9, 11, 12])
        self.assertEqual(result, json.loads((Path(__file__).parent / "results/paired.json").read_text()))
        for text in ("Bearer", "Markdown", "prompt", "draft.md", "fixture.jsonl", "继续", "Project/"):
            self.assertNotIn(text, json.dumps(result, ensure_ascii=False))
        scores = arm_scores(result)
        self.assertEqual(len(scores), 64)
        self.assertEqual(sum(r["selected"] for r in scores), 16)
        for item in scores:
            self.assertAlmostEqual(item["estimate"] + item["bonus"], item["score"], places=7)
        chosen, = [r for r in scores if r["index"] == 9 and r["selected"]]
        self.assertAlmostEqual(chosen["score"], 0.68136303, places=7)
        runs = profile_sensitivity(result)
        self.assertEqual(len(runs), 30)
        self.assertEqual([sum(r["delta"] < 0 for r in runs), sum(r["delta"] == 0 for r in runs),
                          sum(r["delta"] > 0 for r in runs)], [12, 1, 17])

    def test_categories_match_full_benchmark(self):
        rows = by_action()
        self.assertEqual(len(rows), 5)
        self.assertEqual(tuple(sum(row[k] for row in rows) for k in
                               ["n", "wanted", "fixed", "linucb", "fixed_missed", "linucb_missed", "fewer"]),
                         (10545, 3876, 5269, 4750, 628, 598, 519))
