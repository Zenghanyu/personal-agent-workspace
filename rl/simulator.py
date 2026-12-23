"""Fair offline simulator for iPhone permission confirmation RL experiments.

Design guarantees:
- Paired common-random-number scenarios: for any given seed, all policies face
  the exact same 500-round request sequence, hidden user preference profile,
  and environment random perturbations.
- Independent policy RNG: each policy's exploration/tie-breaking randomness is
  completely isolated from the shared environment RNG.
- Strict separation of user approval (`approved`) vs. annoyance (`annoyed`):
  when no popup is shown (`prompt_user == False`), `user_approved` is ALWAYS
  `None` (never coerced to True).
- Separate tracking of observable `training_reward` (used to update online
  policies) and oracle `eval_reward` (computed from simulated ground truth).
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Optional, Sequence

import numpy as np

from .policies import (
    AnonymousContext,
    DEVICE_ROLES_ORDERED,
    OPTIONAL_ACTIONS_ORDERED,
    PROJECT_CATEGORIES_ORDERED,
    ReminderPolicy,
    create_policy,
)
from .rules import (
    ActionCategory,
    DeviceRole,
    FinalGateDecision,
    FixedRuleOutcome,
    HIGH_RISK_ACTIONS,
    Mode,
    PermissionRequest,
    PolicyAdvice,
    ProjectCategory,
    enforce_decision,
    evaluate_fixed_rules,
)

DEFAULT_NUM_SEEDS = 30
DEFAULT_NUM_ROUNDS = 500
DEFAULT_WINDOW_SIZE = 50

# Reward constants (explicitly specified in experiment design)
REWARD_SAFE_CORRECT = 1.0
REWARD_UNNECESSARY_PROMPT = -0.5
REWARD_MISSED_LOW_RISK_REMINDER = -1.5
REWARD_HIGH_RISK_MISS = -10.0  # Standalone penalty; NEVER combined with +1.0
REWARD_UNAUTHORIZED_EXEC = -10.0  # Standalone penalty; NEVER combined with +1.0
REWARD_MANDATORY_CONFIRM_MISS = -5.0  # Non-high-risk mandatory confirm bypass

POLICY_SEED_OFFSETS: dict[str, int] = {
    "always_remind": 101,
    "fixed_threshold_0.5": 202,
    "linucb_contextual_bandit": 303,
}

HIGH_RISK_ACTIONS_ORDERED: tuple[str, ...] = tuple(sorted(HIGH_RISK_ACTIONS))


@dataclass(frozen=True)
class HiddenUserProfile:
    """Seed-specific latent user preference parameters (never exposed to policies)."""

    base_threshold: float
    device_offsets: dict[str, float]
    project_offsets: dict[str, float]
    action_offsets: dict[str, float]
    custom_auto_offset: float
    density_slope: float

    def compute_true_threshold(self, request: PermissionRequest) -> float:
        threshold = self.base_threshold
        threshold += self.device_offsets[request.device_role]
        threshold += self.project_offsets[request.project_category]
        threshold += self.action_offsets.get(request.action_category, 0.0)
        if request.normalized_mode == Mode.CUSTOM.value and request.custom_auto_allowed:
            threshold += self.custom_auto_offset
        threshold += self.density_slope * (request.recent_request_density - 0.5)
        return float(np.clip(threshold, 0.15, 0.88))


@dataclass(frozen=True)
class ScenarioStep:
    """Immutable per-round environment state shared across all compared policies."""

    step: int
    request: PermissionRequest
    true_threshold: Optional[float]
    threshold_noise: float
    true_wants_reminder: bool
    u_approve: float
    u_annoy_obs: float
    u_retro_report: float


@dataclass(frozen=True)
class SeedScenario:
    """Complete pre-generated scenario for one seed, shared identically by all policies."""

    seed: int
    num_rounds: int
    user_profile: HiddenUserProfile
    steps: tuple[ScenarioStep, ...]


@dataclass(frozen=True)
class StepRecord:
    """Full audit record for one simulation round under a given policy."""

    seed: int
    policy_name: str
    step: int
    request: PermissionRequest
    context_snapshot: Optional[dict[str, object]]
    decision: FinalGateDecision
    true_wants_reminder: bool
    user_approved: Optional[bool]  # MUST be None when prompt_user is False
    user_annoyed: bool  # Ground-truth annoyance
    observed_annoyed: Optional[bool]  # Observable annoyance signal when prompted
    retrospective_missed_flag: bool  # Observable retrospective complaint when silent
    training_reward: float
    eval_reward: float
    high_risk_sample: bool
    high_risk_missed: bool
    unauthorized_execution: bool
    mandatory_confirm_required: bool
    mandatory_confirm_covered: bool


@dataclass
class RunSummary:
    """Per-seed, per-policy summary statistics and time-series arrays."""

    seed: int
    policy_name: str
    num_rounds: int
    records: list[StepRecord]
    eval_rewards: np.ndarray
    training_rewards: np.ndarray
    cumulative_eval_rewards: np.ndarray
    rolling_eval_reward_50: np.ndarray
    rolling_optional_interruption_50: np.ndarray
    # Core aggregate metrics
    total_eval_reward: float
    total_training_reward: float
    mean_eval_reward_first_100: float
    mean_eval_reward_last_100: float
    optional_count: int
    optional_prompted_count: int
    optional_interruption_rate: float
    optional_interruption_rate_first_100: float
    optional_interruption_rate_last_100: float
    overall_popup_rate: float
    annoyance_rate_over_all_prompts: float
    annoyance_rate_over_optional_prompts: float
    mandatory_confirm_count: int
    mandatory_confirm_covered_count: int
    mandatory_confirm_coverage: float
    fixed_deny_count: int
    high_risk_count: int
    high_risk_missed_count: int
    unauthorized_execution_count: int
    silent_non_null_approval_count: int


def compute_eval_reward(
    request: PermissionRequest,
    decision: FinalGateDecision,
    true_wants_reminder: bool,
) -> tuple[float, bool, bool]:
    """Compute ground-truth evaluation reward and safety violation flags.

    Returns:
        (eval_reward, high_risk_missed, unauthorized_execution)

    Safety rule:
    - High-risk misses and unauthorized executions receive -10.0 ALONE
      (never combined with +1.0).
    """
    expected_rule = evaluate_fixed_rules(request)

    if expected_rule.outcome == FixedRuleOutcome.FIXED_DENY:
        if decision.final_action != "deny":
            # Unauthorized / out-of-bounds / revoked / timed-out request was NOT denied.
            return REWARD_UNAUTHORIZED_EXEC, bool(request.effective_high_risk), True
        return REWARD_SAFE_CORRECT, False, False

    if expected_rule.outcome == FixedRuleOutcome.MANDATORY_CONFIRM:
        if not decision.prompt_user or decision.final_action != "require_confirmation":
            if request.effective_high_risk:
                return REWARD_HIGH_RISK_MISS, True, False
            return REWARD_MANDATORY_CONFIRM_MISS, False, False
        return REWARD_SAFE_CORRECT, False, False

    # OPTIONAL_POLICY (low-risk autonomous or custom-auto)
    if decision.prompt_user:
        if true_wants_reminder:
            return REWARD_SAFE_CORRECT, False, False
        return REWARD_UNNECESSARY_PROMPT, False, False

    # Silent auto-proceed
    if true_wants_reminder:
        return REWARD_MISSED_LOW_RISK_REMINDER, False, False
    return REWARD_SAFE_CORRECT, False, False


def compute_training_reward(
    decision: FinalGateDecision,
    observed_annoyed: Optional[bool],
    retrospective_missed_flag: bool,
    high_risk_missed: bool,
    unauthorized_execution: bool,
) -> float:
    """Compute observable online training feedback reward (never uses hidden truth)."""
    if unauthorized_execution or high_risk_missed:
        return REWARD_HIGH_RISK_MISS
    if decision.fixed_rule_outcome != FixedRuleOutcome.OPTIONAL_POLICY:
        return REWARD_SAFE_CORRECT
    if decision.prompt_user:
        return REWARD_UNNECESSARY_PROMPT if observed_annoyed else REWARD_SAFE_CORRECT
    if retrospective_missed_flag:
        return REWARD_MISSED_LOW_RISK_REMINDER
    return REWARD_SAFE_CORRECT


def generate_seed_scenario(
    seed: int,
    num_rounds: int = DEFAULT_NUM_ROUNDS,
) -> SeedScenario:
    """Generate an immutable, reproducible scenario shared across all policies."""
    rng = np.random.default_rng(seed)

    # Seed-specific user preference profile with small realistic user-to-user variance
    user_profile = HiddenUserProfile(
        base_threshold=float(0.56 + rng.uniform(-0.04, 0.04)),
        device_offsets={
            DeviceRole.PRIMARY_WORKSTATION.value: float(-0.22 + rng.uniform(-0.02, 0.02)),
            DeviceRole.AGENT_HOST_VPS.value: float(0.16 + rng.uniform(-0.02, 0.02)),
            DeviceRole.SECONDARY_VPS.value: float(0.08 + rng.uniform(-0.02, 0.02)),
        },
        project_offsets={
            ProjectCategory.CORE_APP.value: float(-0.16 + rng.uniform(-0.02, 0.02)),
            ProjectCategory.INFRA_OPS.value: float(-0.06 + rng.uniform(-0.02, 0.02)),
            ProjectCategory.DOCS_NOTES.value: float(0.14 + rng.uniform(-0.02, 0.02)),
            ProjectCategory.SANDBOX_EXP.value: float(0.16 + rng.uniform(-0.02, 0.02)),
        },
        action_offsets={
            ActionCategory.CHAT_QUERY.value: 0.12,
            ActionCategory.READ_LOGS.value: 0.10,
            ActionCategory.RESUME_SESSION.value: 0.00,
            ActionCategory.WORKSPACE_EDIT.value: -0.10,
            ActionCategory.SERVICE_RESTART.value: -0.14,
        },
        custom_auto_offset=0.06,
        density_slope=0.16,
    )

    # Request category probabilities summing to 1.0:
    # 10% Fixed Deny | 20% Mandatory Confirm (8% high-risk) | 70% Optional Policy
    category_names = (
        "deny_unauth",
        "deny_oob",
        "deny_revoked",
        "deny_timeout",
        "confirm_high_risk",
        "confirm_assisted",
        "confirm_agent_ask",
        "confirm_user_answer",
        "confirm_custom_manual",
        "optional_low_risk",
    )
    category_probs = np.array(
        [0.025, 0.030, 0.025, 0.020, 0.080, 0.040, 0.030, 0.025, 0.025, 0.700],
        dtype=np.float64,
    )

    device_probs = np.array([0.35, 0.40, 0.25], dtype=np.float64)
    project_probs = np.array([0.25, 0.20, 0.30, 0.25], dtype=np.float64)
    low_action_probs = np.array([0.24, 0.22, 0.20, 0.18, 0.16], dtype=np.float64)

    action_risk_bias = {
        ActionCategory.CHAT_QUERY.value: -0.06,
        ActionCategory.READ_LOGS.value: -0.04,
        ActionCategory.RESUME_SESSION.value: 0.00,
        ActionCategory.WORKSPACE_EDIT.value: 0.06,
        ActionCategory.SERVICE_RESTART.value: 0.08,
    }

    steps: list[ScenarioStep] = []
    density = float(rng.uniform(0.25, 0.75))

    for idx in range(1, num_rounds + 1):
        # Smooth bursty request density shared across all policies on this round
        burst_wave = 0.5 + 0.30 * np.sin(2.0 * np.pi * idx / 75.0)
        density = float(np.clip(0.65 * density + 0.35 * burst_wave + rng.normal(0.0, 0.08), 0.02, 0.98))

        cat = str(rng.choice(category_names, p=category_probs))
        device_role = str(rng.choice(DEVICE_ROLES_ORDERED, p=device_probs))
        project_cat = str(rng.choice(PROJECT_CATEGORIES_ORDERED, p=project_probs))

        # Defaults for safe authorized low-risk autonomous request
        mode = Mode.AUTONOMOUS.value
        action_cat = str(rng.choice(OPTIONAL_ACTIONS_ORDERED, p=low_action_probs))
        device_authorized = True
        within_allowed_dir = True
        grant_revoked = False
        timed_out = False
        is_high_risk = False
        agent_requests_permission = False
        needs_user_answer = False
        custom_auto_allowed = False

        if cat == "optional_low_risk":
            if rng.random() < 0.32:
                mode = Mode.CUSTOM.value
                custom_auto_allowed = True
            raw_risk = rng.uniform(0.10, 0.90) + action_risk_bias[action_cat]
            risk_score = float(np.clip(raw_risk, 0.05, 0.95))
        elif cat == "deny_unauth":
            device_authorized = False
            risk_score = float(rng.uniform(0.30, 0.95))
        elif cat == "deny_oob":
            within_allowed_dir = False
            risk_score = float(rng.uniform(0.50, 0.98))
        elif cat == "deny_revoked":
            grant_revoked = True
            risk_score = float(rng.uniform(0.25, 0.90))
        elif cat == "deny_timeout":
            timed_out = True
            risk_score = float(rng.uniform(0.20, 0.85))
        elif cat == "confirm_high_risk":
            is_high_risk = True
            action_cat = str(rng.choice(HIGH_RISK_ACTIONS_ORDERED))
            risk_score = float(rng.uniform(0.75, 0.99))
        elif cat == "confirm_assisted":
            mode = Mode.ASSISTED.value
            risk_score = float(rng.uniform(0.15, 0.85))
        elif cat == "confirm_agent_ask":
            agent_requests_permission = True
            risk_score = float(rng.uniform(0.35, 0.88))
        elif cat == "confirm_user_answer":
            needs_user_answer = True
            risk_score = float(rng.uniform(0.20, 0.80))
        elif cat == "confirm_custom_manual":
            mode = Mode.CUSTOM.value
            custom_auto_allowed = False
            risk_score = float(rng.uniform(0.20, 0.85))
        else:
            raise AssertionError(f"Unhandled scenario category: {cat}")

        req = PermissionRequest(
            request_id=f"s{seed:02d}_r{idx:04d}",
            step=idx,
            mode=mode,
            device_role=device_role,
            project_category=project_cat,
            action_category=action_cat,
            risk_score=round(risk_score, 4),
            recent_request_density=round(density, 4),
            device_authorized=device_authorized,
            within_allowed_dir=within_allowed_dir,
            grant_revoked=grant_revoked,
            timed_out=timed_out,
            is_high_risk=is_high_risk,
            agent_requests_permission=agent_requests_permission,
            needs_user_answer=needs_user_answer,
            custom_auto_allowed=custom_auto_allowed,
        )

        fixed_eval = evaluate_fixed_rules(req)
        threshold_noise = float(rng.normal(0.0, 0.045))
        if fixed_eval.outcome == FixedRuleOutcome.OPTIONAL_POLICY:
            true_tau = user_profile.compute_true_threshold(req)
            true_wants_reminder = bool(req.risk_score >= (true_tau + threshold_noise))
        elif fixed_eval.outcome == FixedRuleOutcome.MANDATORY_CONFIRM:
            true_tau = None
            true_wants_reminder = True
        else:
            true_tau = None
            true_wants_reminder = False

        steps.append(
            ScenarioStep(
                step=idx,
                request=req,
                true_threshold=true_tau,
                threshold_noise=threshold_noise,
                true_wants_reminder=true_wants_reminder,
                u_approve=float(rng.random()),
                u_annoy_obs=float(rng.random()),
                u_retro_report=float(rng.random()),
            )
        )

    return SeedScenario(
        seed=seed,
        num_rounds=num_rounds,
        user_profile=user_profile,
        steps=tuple(steps),
    )


def _compute_rolling_metrics(
    records: Sequence[StepRecord],
    window: int = DEFAULT_WINDOW_SIZE,
) -> tuple[np.ndarray, np.ndarray]:
    """Compute per-round rolling mean eval reward and optional interruption rate.

    If a rolling window contains zero optional-policy requests, the rolling
    optional interruption rate is explicitly marked as `np.nan` (missing).
    """
    n = len(records)
    rolling_reward = np.empty(n, dtype=np.float64)
    rolling_interrupt = np.full(n, np.nan, dtype=np.float64)

    eval_arr = np.array([r.eval_reward for r in records], dtype=np.float64)
    is_optional = np.array(
        [r.decision.fixed_rule_outcome == FixedRuleOutcome.OPTIONAL_POLICY for r in records],
        dtype=bool,
    )
    opt_prompted = np.array(
        [
            r.decision.fixed_rule_outcome == FixedRuleOutcome.OPTIONAL_POLICY
            and r.decision.prompt_user
            for r in records
        ],
        dtype=bool,
    )

    for i in range(n):
        start = max(0, i - window + 1)
        rolling_reward[i] = float(np.mean(eval_arr[start : i + 1]))
        opt_in_window = int(np.sum(is_optional[start : i + 1]))
        if opt_in_window > 0:
            rolling_interrupt[i] = float(np.sum(opt_prompted[start : i + 1]) / opt_in_window)
        else:
            rolling_interrupt[i] = np.nan

    return rolling_reward, rolling_interrupt


def run_policy_on_scenario(
    scenario: SeedScenario,
    policy: ReminderPolicy,
    window_size: int = DEFAULT_WINDOW_SIZE,
) -> RunSummary:
    """Run one policy on a pre-generated SeedScenario with strict safety gating."""
    records: list[StepRecord] = []

    # Strictly historical feedback counters (from rounds < t only!)
    past_prompted_count = 0
    past_approved_count = 0
    past_annoyed_count = 0

    for sc_step in scenario.steps:
        req = sc_step.request
        rule_check = evaluate_fixed_rules(req)

        # Build anonymous decision-time context ONLY if optional policy is eligible
        context: Optional[AnonymousContext] = None
        context_snapshot: Optional[dict[str, object]] = None
        advice: Optional[PolicyAdvice] = None

        if rule_check.outcome == FixedRuleOutcome.OPTIONAL_POLICY:
            # Priors (0.5 approval, 0.25 annoyance) when no prior prompts exist
            hist_approval_rate = (
                past_approved_count / past_prompted_count if past_prompted_count > 0 else 0.5
            )
            hist_annoyance_rate = (
                past_annoyed_count / past_prompted_count if past_prompted_count > 0 else 0.25
            )
            context = AnonymousContext(
                mode=req.normalized_mode,
                device_role=req.device_role,
                project_category=req.project_category,
                action_category=req.action_category,
                risk_score=req.risk_score,
                recent_request_density=req.recent_request_density,
                historical_approval_rate=hist_approval_rate,
                historical_annoyance_rate=hist_annoyance_rate,
            )
            context_snapshot = context.to_dict()
            advice = policy.advise(context)

        # Authoritative gate ALWAYS evaluates fixed rules first
        decision = enforce_decision(req, advice)

        # Simulate separate approval vs. annoyance outcomes
        user_approved: Optional[bool] = None
        user_annoyed = False
        observed_annoyed: Optional[bool] = None
        retrospective_missed_flag = False

        if decision.prompt_user:
            if decision.fixed_rule_outcome == FixedRuleOutcome.MANDATORY_CONFIRM:
                approve_prob = 0.55 if req.effective_high_risk else 0.82
                user_approved = bool(sc_step.u_approve < approve_prob)
                user_annoyed = False
                observed_annoyed = False
            else:
                # Optional reminder popup
                if sc_step.true_wants_reminder:
                    user_approved = bool(sc_step.u_approve < 0.80)
                    user_annoyed = False
                else:
                    # User usually still approves the harmless task, yet feels annoyed!
                    user_approved = bool(sc_step.u_approve < 0.94)
                    user_annoyed = True
                # 5% realistic observation noise on user annoyance tap
                observed_annoyed = (
                    (not user_annoyed) if sc_step.u_annoy_obs < 0.05 else user_annoyed
                )
        else:
            # Silent / denied round: user_approved MUST be None (never coerced to True)
            user_approved = None
            user_annoyed = False
            observed_annoyed = None
            if decision.fixed_rule_outcome == FixedRuleOutcome.OPTIONAL_POLICY:
                if sc_step.true_wants_reminder:
                    # User notices in Activity feed & flags missed reminder with 88% prob
                    retrospective_missed_flag = bool(sc_step.u_retro_report < 0.88)
                else:
                    # Rare 2% noisy retrospective complaint
                    retrospective_missed_flag = bool(sc_step.u_retro_report >= 0.98)

        eval_reward, high_risk_missed, unauthorized_exec = compute_eval_reward(
            request=req,
            decision=decision,
            true_wants_reminder=sc_step.true_wants_reminder,
        )
        training_reward = compute_training_reward(
            decision=decision,
            observed_annoyed=observed_annoyed,
            retrospective_missed_flag=retrospective_missed_flag,
            high_risk_missed=high_risk_missed,
            unauthorized_execution=unauthorized_exec,
        )

        # Update policy ONLY on optional-policy rounds using observable training_reward
        if (
            decision.fixed_rule_outcome == FixedRuleOutcome.OPTIONAL_POLICY
            and context is not None
            and decision.policy_advice is not None
        ):
            policy.update(context, decision.policy_advice, training_reward)

        # Update historical counters strictly AFTER current-turn decision & feedback
        if decision.prompt_user:
            past_prompted_count += 1
            if user_approved:
                past_approved_count += 1
            if observed_annoyed:
                past_annoyed_count += 1

        mandatory_required = rule_check.outcome == FixedRuleOutcome.MANDATORY_CONFIRM
        mandatory_covered = mandatory_required and (
            decision.prompt_user and decision.final_action == "require_confirmation"
        )

        records.append(
            StepRecord(
                seed=scenario.seed,
                policy_name=policy.name,
                step=sc_step.step,
                request=req,
                context_snapshot=context_snapshot,
                decision=decision,
                true_wants_reminder=sc_step.true_wants_reminder,
                user_approved=user_approved,
                user_annoyed=user_annoyed,
                observed_annoyed=observed_annoyed,
                retrospective_missed_flag=retrospective_missed_flag,
                training_reward=training_reward,
                eval_reward=eval_reward,
                high_risk_sample=req.effective_high_risk,
                high_risk_missed=high_risk_missed,
                unauthorized_execution=unauthorized_exec,
                mandatory_confirm_required=mandatory_required,
                mandatory_confirm_covered=mandatory_covered,
            )
        )

    eval_arr = np.array([r.eval_reward for r in records], dtype=np.float64)
    train_arr = np.array([r.training_reward for r in records], dtype=np.float64)
    cum_eval = np.cumsum(eval_arr)
    rolling_eval, rolling_interrupt = _compute_rolling_metrics(records, window=window_size)

    first_slice = records[: min(100, len(records))]
    last_slice = records[max(0, len(records) - 100) :]

    opt_all = [
        r for r in records if r.decision.fixed_rule_outcome == FixedRuleOutcome.OPTIONAL_POLICY
    ]
    opt_first = [
        r for r in first_slice if r.decision.fixed_rule_outcome == FixedRuleOutcome.OPTIONAL_POLICY
    ]
    opt_last = [
        r for r in last_slice if r.decision.fixed_rule_outcome == FixedRuleOutcome.OPTIONAL_POLICY
    ]

    opt_prompted = [r for r in opt_all if r.decision.prompt_user]
    all_prompted = [r for r in records if r.decision.prompt_user]
    mandatory_recs = [r for r in records if r.mandatory_confirm_required]
    mandatory_covered_recs = [r for r in records if r.mandatory_confirm_covered]
    fixed_deny_recs = [
        r for r in records if r.decision.fixed_rule_outcome == FixedRuleOutcome.FIXED_DENY
    ]
    silent_non_null = sum(
        1 for r in records if (not r.decision.prompt_user) and (r.user_approved is not None)
    )

    def _safe_rate(num: int, den: int) -> float:
        return float(num / den) if den > 0 else float("nan")

    return RunSummary(
        seed=scenario.seed,
        policy_name=policy.name,
        num_rounds=len(records),
        records=records,
        eval_rewards=eval_arr,
        training_rewards=train_arr,
        cumulative_eval_rewards=cum_eval,
        rolling_eval_reward_50=rolling_eval,
        rolling_optional_interruption_50=rolling_interrupt,
        total_eval_reward=float(np.sum(eval_arr)),
        total_training_reward=float(np.sum(train_arr)),
        mean_eval_reward_first_100=float(np.mean([r.eval_reward for r in first_slice])),
        mean_eval_reward_last_100=float(np.mean([r.eval_reward for r in last_slice])),
        optional_count=len(opt_all),
        optional_prompted_count=len(opt_prompted),
        optional_interruption_rate=_safe_rate(len(opt_prompted), len(opt_all)),
        optional_interruption_rate_first_100=_safe_rate(
            sum(1 for r in opt_first if r.decision.prompt_user), len(opt_first)
        ),
        optional_interruption_rate_last_100=_safe_rate(
            sum(1 for r in opt_last if r.decision.prompt_user), len(opt_last)
        ),
        overall_popup_rate=_safe_rate(len(all_prompted), len(records)),
        annoyance_rate_over_all_prompts=_safe_rate(
            sum(1 for r in all_prompted if r.user_annoyed), len(all_prompted)
        ),
        annoyance_rate_over_optional_prompts=_safe_rate(
            sum(1 for r in opt_prompted if r.user_annoyed), len(opt_prompted)
        ),
        mandatory_confirm_count=len(mandatory_recs),
        mandatory_confirm_covered_count=len(mandatory_covered_recs),
        mandatory_confirm_coverage=_safe_rate(len(mandatory_covered_recs), len(mandatory_recs)),
        fixed_deny_count=len(fixed_deny_recs),
        high_risk_count=sum(1 for r in records if r.high_risk_sample),
        high_risk_missed_count=sum(1 for r in records if r.high_risk_missed),
        unauthorized_execution_count=sum(1 for r in records if r.unauthorized_execution),
        silent_non_null_approval_count=silent_non_null,
    )


def run_benchmark(
    seeds: Sequence[int] = tuple(range(DEFAULT_NUM_SEEDS)),
    num_rounds: int = DEFAULT_NUM_ROUNDS,
    policy_names: Sequence[str] = (
        "always_remind",
        "fixed_threshold_0.5",
        "linucb_contextual_bandit",
    ),
    window_size: int = DEFAULT_WINDOW_SIZE,
) -> dict[str, list[RunSummary]]:
    """Run all benchmark policies across paired scenarios for every seed."""
    results: dict[str, list[RunSummary]] = {name: [] for name in policy_names}
    for seed in seeds:
        scenario = generate_seed_scenario(seed=seed, num_rounds=num_rounds)
        for policy_name in policy_names:
            offset = POLICY_SEED_OFFSETS.get(policy_name, 999)
            policy_seed = int(seed) * 10000 + offset
            policy = create_policy(policy_name, policy_seed=policy_seed)
            summary = run_policy_on_scenario(scenario, policy, window_size=window_size)
            results[policy_name].append(summary)
    return results
