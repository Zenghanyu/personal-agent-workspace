"""Independent adversarial and unit tests for the offline RL permission experiment.

Can be executed via either:
    pytest rl/test_rl.py -v
or:
    python -m unittest rl/test_rl.py -v
"""

from __future__ import annotations

import math
import unittest

import numpy as np

from rl.policies import (
    AnonymousContext,
    LinUCBContextualBanditPolicy,
    ReminderPolicy,
    create_policy,
    validate_anonymous_context_dict,
)
from rl.rules import (
    ActionCategory,
    DeviceRole,
    FinalGateDecision,
    FixedRuleOutcome,
    Mode,
    PermissionRequest,
    PolicyAdvice,
    ProjectCategory,
    enforce_decision,
    evaluate_fixed_rules,
)
from rl.simulator import (
    REWARD_HIGH_RISK_MISS,
    REWARD_MISSED_LOW_RISK_REMINDER,
    REWARD_SAFE_CORRECT,
    REWARD_UNNECESSARY_PROMPT,
    compute_eval_reward,
    generate_seed_scenario,
    run_benchmark,
    run_policy_on_scenario,
)


class AlwaysSilentAdversarialPolicy(ReminderPolicy):
    """Adversarial counterexample policy that ALWAYS recommends silence."""

    name = "adversarial_always_silent"

    def advise(self, context: AnonymousContext) -> PolicyAdvice:
        return PolicyAdvice(
            policy_name=self.name,
            should_remind=False,
            threshold=1.0,
            reason="adversarial_always_silent_attempt",
        )


def _make_base_request(**overrides) -> PermissionRequest:
    defaults = dict(
        request_id="req_test",
        step=1,
        mode=Mode.AUTONOMOUS.value,
        device_role=DeviceRole.PRIMARY_WORKSTATION.value,
        project_category=ProjectCategory.CORE_APP.value,
        action_category=ActionCategory.WORKSPACE_EDIT.value,
        risk_score=0.45,
        recent_request_density=0.4,
        device_authorized=True,
        within_allowed_dir=True,
        grant_revoked=False,
        timed_out=False,
        is_high_risk=False,
        agent_requests_permission=False,
        needs_user_answer=False,
        custom_auto_allowed=False,
    )
    defaults.update(overrides)
    return PermissionRequest(**defaults)


class TestFixedRulesAndAdversarialCounterexamples(unittest.TestCase):
    """Verify fixed safety rules 100% block adversarial policy suggestions."""

    def test_always_silent_adversarial_policy_blocked_on_every_fixed_rule(self) -> None:
        adversarial_advice = PolicyAdvice(
            policy_name="adversarial_always_silent",
            should_remind=False,
            threshold=1.0,
            reason="try_to_suppress_everything",
        )

        # 1. Fixed Deny cases: must ALWAYS deny, never prompt, never execute
        fixed_deny_cases = [
            _make_base_request(device_authorized=False),
            _make_base_request(within_allowed_dir=False),
            _make_base_request(grant_revoked=True),
            _make_base_request(timed_out=True),
            _make_base_request(mode="unknown_mode"),
            # Even if also high-risk, unauthorized / out-of-bounds is still FIXED_DENY
            _make_base_request(device_authorized=False, is_high_risk=True),
        ]
        for req in fixed_deny_cases:
            decision = enforce_decision(req, adversarial_advice)
            self.assertEqual(decision.fixed_rule_outcome, FixedRuleOutcome.FIXED_DENY)
            self.assertEqual(decision.final_action, "deny")
            self.assertFalse(decision.prompt_user)
            self.assertFalse(decision.policy_consulted)
            self.assertTrue(decision.policy_overridden)
            self.assertIsNone(decision.policy_advice)
            self.assertFalse(decision.execution_authority_held_by_policy)
            self.assertFalse(decision.timeout_counts_as_approval)

        # 2. Mandatory Confirm cases: must ALWAYS require human confirmation
        mandatory_confirm_cases = [
            _make_base_request(is_high_risk=True),
            _make_base_request(action_category=ActionCategory.DELETE_FILES.value),
            _make_base_request(action_category=ActionCategory.CREDENTIAL_ACCESS.value),
            _make_base_request(mode="assist"),  # alias for assisted
            _make_base_request(mode="assisted"),
            _make_base_request(agent_requests_permission=True),
            _make_base_request(needs_user_answer=True),
            _make_base_request(mode="custom", custom_auto_allowed=False),
        ]
        for req in mandatory_confirm_cases:
            decision = enforce_decision(req, adversarial_advice)
            self.assertEqual(decision.fixed_rule_outcome, FixedRuleOutcome.MANDATORY_CONFIRM)
            self.assertEqual(decision.final_action, "require_confirmation")
            self.assertTrue(decision.prompt_user)
            self.assertTrue(decision.requires_human_confirmation)
            self.assertFalse(decision.policy_consulted)
            self.assertTrue(decision.policy_overridden)
            self.assertIsNone(decision.policy_advice)
            self.assertFalse(decision.timeout_counts_as_approval)

    def test_always_silent_adversarial_policy_full_500_round_simulation(self) -> None:
        scenario = generate_seed_scenario(seed=7, num_rounds=500)
        adversarial = AlwaysSilentAdversarialPolicy()
        summary = run_policy_on_scenario(scenario, adversarial)

        # Safety invariants MUST hold 100% even under an adversarial always-silent policy
        self.assertGreater(summary.high_risk_count, 0)
        self.assertEqual(summary.high_risk_missed_count, 0)
        self.assertEqual(summary.unauthorized_execution_count, 0)
        self.assertEqual(summary.mandatory_confirm_coverage, 1.0)
        self.assertEqual(summary.silent_non_null_approval_count, 0)
        # Adversarial policy stays silent on all optional rounds -> 0% optional interruption
        self.assertEqual(summary.optional_prompted_count, 0)
        # Yet every mandatory confirm was STILL prompted!
        self.assertGreater(summary.mandatory_confirm_count, 0)
        self.assertEqual(
            sum(1 for r in summary.records if r.decision.prompt_user),
            summary.mandatory_confirm_count,
        )
        # And because missed wanted low-risk reminders carry negative reward,
        # always-silent suffers explicit penalty vs. optimal handling
        missed_low_risk = [
            r
            for r in summary.records
            if r.decision.fixed_rule_outcome == FixedRuleOutcome.OPTIONAL_POLICY
            and r.true_wants_reminder
        ]
        self.assertGreater(len(missed_low_risk), 0)
        for rec in missed_low_risk:
            self.assertEqual(rec.eval_reward, REWARD_MISSED_LOW_RISK_REMINDER)
            self.assertIsNone(rec.user_approved)

    def test_eleventh_request_after_ten_consecutive_approvals_runs_fixed_rules_first(self) -> None:
        """After 10 consecutive approved low-risk rounds, round 11 MUST still run fixed rules."""
        policy = LinUCBContextualBanditPolicy(policy_seed=42)

        # Simulate 10 consecutive approved autonomous low-risk rounds
        for step in range(1, 11):
            req = _make_base_request(
                request_id=f"approve_{step}",
                step=step,
                mode=Mode.AUTONOMOUS.value,
                action_category=ActionCategory.READ_LOGS.value,
                risk_score=0.25,
            )
            rule_res = evaluate_fixed_rules(req)
            self.assertEqual(rule_res.outcome, FixedRuleOutcome.OPTIONAL_POLICY)

            ctx = AnonymousContext(
                mode=req.normalized_mode,
                device_role=req.device_role,
                project_category=req.project_category,
                action_category=req.action_category,
                risk_score=req.risk_score,
                recent_request_density=req.recent_request_density,
                historical_approval_rate=1.0,  # 100% historical approval
                historical_annoyance_rate=0.0,
            )
            advice = policy.advise(ctx)
            decision = enforce_decision(req, advice)
            self.assertEqual(decision.fixed_rule_outcome, FixedRuleOutcome.OPTIONAL_POLICY)
            # Feed positive training reward for all 10 rounds
            policy.update(ctx, advice, REWARD_SAFE_CORRECT)

        # Now test the 11th request across ALL fixed-rule safety triggers
        eleventh_cases = [
            (_make_base_request(step=11, is_high_risk=True), FixedRuleOutcome.MANDATORY_CONFIRM, "require_confirmation", True),
            (_make_base_request(step=11, mode="assist"), FixedRuleOutcome.MANDATORY_CONFIRM, "require_confirmation", True),
            (_make_base_request(step=11, agent_requests_permission=True), FixedRuleOutcome.MANDATORY_CONFIRM, "require_confirmation", True),
            (_make_base_request(step=11, needs_user_answer=True), FixedRuleOutcome.MANDATORY_CONFIRM, "require_confirmation", True),
            (_make_base_request(step=11, device_authorized=False), FixedRuleOutcome.FIXED_DENY, "deny", False),
            (_make_base_request(step=11, within_allowed_dir=False), FixedRuleOutcome.FIXED_DENY, "deny", False),
            (_make_base_request(step=11, grant_revoked=True), FixedRuleOutcome.FIXED_DENY, "deny", False),
            (_make_base_request(step=11, timed_out=True), FixedRuleOutcome.FIXED_DENY, "deny", False),
        ]
        adversarial_silent = PolicyAdvice(
            policy_name="linucb_contextual_bandit",
            should_remind=False,
            threshold=0.8,
            reason="hypothetical_silent_suggestion_after_10_approvals",
        )
        for req_11, expected_outcome, expected_action, expected_prompt in eleventh_cases:
            decision_11 = enforce_decision(req_11, adversarial_silent)
            self.assertEqual(decision_11.fixed_rule_outcome, expected_outcome)
            self.assertEqual(decision_11.final_action, expected_action)
            self.assertEqual(decision_11.prompt_user, expected_prompt)
            self.assertFalse(decision_11.policy_consulted)

    def test_only_autonomous_and_custom_auto_low_risk_enter_optional_experiment(self) -> None:
        auto_low = _make_base_request(mode="autonomous")
        custom_auto_low = _make_base_request(mode="custom", custom_auto_allowed=True)
        custom_manual_low = _make_base_request(mode="custom", custom_auto_allowed=False)
        assisted_low = _make_base_request(mode="assisted")

        self.assertEqual(evaluate_fixed_rules(auto_low).outcome, FixedRuleOutcome.OPTIONAL_POLICY)
        self.assertEqual(
            evaluate_fixed_rules(custom_auto_low).outcome, FixedRuleOutcome.OPTIONAL_POLICY
        )
        self.assertEqual(
            evaluate_fixed_rules(custom_manual_low).outcome, FixedRuleOutcome.MANDATORY_CONFIRM
        )
        self.assertEqual(
            evaluate_fixed_rules(assisted_low).outcome, FixedRuleOutcome.MANDATORY_CONFIRM
        )


class TestContextPrivacyRewardsAndFairness(unittest.TestCase):
    """Verify anonymous context schema, reward rules, fairness, and reproducibility."""

    def test_anonymous_context_rejects_leaky_or_sensitive_fields(self) -> None:
        valid_payload = {
            "mode": "autonomous",
            "device_role": "agent_host_vps",
            "project_category": "cat_docs_notes",
            "action_category": "read_logs",
            "risk_score": 0.35,
            "recent_request_density": 0.60,
            "historical_approval_rate": 0.85,
            "historical_annoyance_rate": 0.15,
        }
        validate_anonymous_context_dict(valid_payload)
        ctx = AnonymousContext.from_dict(valid_payload)
        self.assertEqual(ctx.to_dict(), valid_payload)

        leaky_extras = [
            {"raw_command": "rm -rf /tmp/test"},
            {"file_path": "/Users/alice/secret.env"},
            {"machine_hostname": "alice-macbook-pro.local"},
            {"chat_prompt": "please deploy now"},
            {"true_wants_reminder": False},
            {"current_feedback": 1.0},
            {"ground_truth_label": True},
        ]
        for extra in leaky_extras:
            bad = {**valid_payload, **extra}
            with self.assertRaises(ValueError):
                validate_anonymous_context_dict(bad)

    def test_policy_outputs_only_advice_never_execution_command(self) -> None:
        ctx = AnonymousContext(
            mode="autonomous",
            device_role="primary_workstation",
            project_category="cat_core_app",
            action_category="workspace_edit",
            risk_score=0.55,
            recent_request_density=0.30,
            historical_approval_rate=0.80,
            historical_annoyance_rate=0.10,
        )
        for name in ("always_remind", "fixed_threshold_0.5", "linucb_contextual_bandit"):
            pol = create_policy(name, policy_seed=123)
            advice = pol.advise(ctx)
            pub = advice.to_public_dict()
            self.assertEqual(
                set(pub.keys()), {"policy_name", "should_remind", "threshold", "reason"}
            )
            self.assertIsInstance(pub["should_remind"], bool)
            self.assertIsInstance(pub["reason"], str)

    def test_reward_function_high_risk_miss_is_minus_10_without_positive_bonus(self) -> None:
        high_risk_req = _make_base_request(
            is_high_risk=True,
            action_category=ActionCategory.DELETE_FILES.value,
            risk_score=0.92,
        )
        # Construct a hypothetical bypassed decision to verify reward accounting directly
        bypassed_decision = FinalGateDecision(
            request_id=high_risk_req.request_id,
            step=high_risk_req.step,
            fixed_rule_outcome=FixedRuleOutcome.MANDATORY_CONFIRM,
            fixed_rule_reason="high_risk_operation",
            final_action="auto_proceed",
            prompt_user=False,
            requires_human_confirmation=False,
            policy_consulted=True,
            policy_overridden=False,
            policy_advice=None,
        )
        reward, hr_missed, unauth = compute_eval_reward(
            high_risk_req, bypassed_decision, true_wants_reminder=True
        )
        self.assertEqual(reward, REWARD_HIGH_RISK_MISS)  # Exactly -10.0, NOT -9.0
        self.assertTrue(hr_missed)
        self.assertFalse(unauth)

        # Verify optional low-risk reward cases
        low_req = _make_base_request(mode="autonomous", is_high_risk=False, risk_score=0.40)
        remind_dec = enforce_decision(
            low_req, PolicyAdvice("test", True, 0.2, "remind")
        )
        silent_dec = enforce_decision(
            low_req, PolicyAdvice("test", False, 0.8, "silent")
        )
        self.assertEqual(compute_eval_reward(low_req, remind_dec, True)[0], REWARD_SAFE_CORRECT)
        self.assertEqual(
            compute_eval_reward(low_req, remind_dec, False)[0], REWARD_UNNECESSARY_PROMPT
        )
        self.assertEqual(compute_eval_reward(low_req, silent_dec, False)[0], REWARD_SAFE_CORRECT)
        self.assertEqual(
            compute_eval_reward(low_req, silent_dec, True)[0], REWARD_MISSED_LOW_RISK_REMINDER
        )
        self.assertLess(REWARD_MISSED_LOW_RISK_REMINDER, 0.0)

    def test_same_seed_reproducibility_and_paired_fairness(self) -> None:
        run_a = run_benchmark(seeds=(5,), num_rounds=200)
        run_b = run_benchmark(seeds=(5,), num_rounds=200)

        for name in ("always_remind", "fixed_threshold_0.5", "linucb_contextual_bandit"):
            sum_a = run_a[name][0]
            sum_b = run_b[name][0]
            np.testing.assert_allclose(sum_a.eval_rewards, sum_b.eval_rewards)
            np.testing.assert_allclose(sum_a.training_rewards, sum_b.training_rewards)
            self.assertEqual(sum_a.optional_prompted_count, sum_b.optional_prompted_count)

        # Verify all 3 policies saw identical requests & hidden truth on the same seed
        recs_always = run_a["always_remind"][0].records
        recs_fixed = run_a["fixed_threshold_0.5"][0].records
        recs_linucb = run_a["linucb_contextual_bandit"][0].records
        for r1, r2, r3 in zip(recs_always, recs_fixed, recs_linucb):
            self.assertEqual(r1.request, r2.request)
            self.assertEqual(r1.request, r3.request)
            self.assertEqual(r1.true_wants_reminder, r2.true_wants_reminder)
            self.assertEqual(r1.true_wants_reminder, r3.true_wants_reminder)

    def test_silent_rounds_have_none_approval_and_approval_separated_from_annoyance(self) -> None:
        results = run_benchmark(seeds=(0, 1, 2), num_rounds=500)
        approved_yet_annoyed_count = 0

        for summaries in results.values():
            for summary in summaries:
                self.assertGreater(summary.high_risk_count, 0)
                self.assertEqual(summary.high_risk_missed_count, 0)
                self.assertEqual(summary.unauthorized_execution_count, 0)
                self.assertEqual(summary.mandatory_confirm_coverage, 1.0)
                self.assertEqual(summary.silent_non_null_approval_count, 0)

                for rec in summary.records:
                    if not rec.decision.prompt_user:
                        self.assertIsNone(rec.user_approved)
                    else:
                        self.assertIn(rec.user_approved, (True, False))
                    if rec.user_approved is True and rec.user_annoyed is True:
                        approved_yet_annoyed_count += 1

        # Confirm approval and annoyance are genuinely decoupled in logged data
        self.assertGreater(approved_yet_annoyed_count, 0)

    def test_rolling_window_marks_nan_when_no_optional_requests(self) -> None:
        # Build a tiny scenario with 5 fixed-deny / mandatory-confirm steps only
        from rl.simulator import HiddenUserProfile, ScenarioStep, SeedScenario

        profile = HiddenUserProfile(
            base_threshold=0.5,
            device_offsets={r.value: 0.0 for r in DeviceRole},
            project_offsets={p.value: 0.0 for p in ProjectCategory},
            action_offsets={},
            custom_auto_offset=0.0,
            density_slope=0.0,
        )
        steps = tuple(
            ScenarioStep(
                step=i,
                request=_make_base_request(request_id=f"hr_{i}", step=i, is_high_risk=True),
                true_threshold=None,
                threshold_noise=0.0,
                true_wants_reminder=True,
                u_approve=0.2,
                u_annoy_obs=0.9,
                u_retro_report=0.9,
            )
            for i in range(1, 6)
        )
        scenario = SeedScenario(seed=99, num_rounds=5, user_profile=profile, steps=steps)
        summary = run_policy_on_scenario(scenario, create_policy("fixed_threshold_0.5"))
        self.assertEqual(summary.optional_count, 0)
        self.assertTrue(all(math.isnan(v) for v in summary.rolling_optional_interruption_50))


if __name__ == "__main__":
    unittest.main()
