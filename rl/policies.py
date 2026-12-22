"""Minimal, interpretable reminder policies for optional low-risk requests.

Policies implemented:
1. always_remind: reminds on every optional request.
2. fixed_threshold_0.5: reminds iff risk_score >= 0.5.
3. linucb_contextual_bandit: Disjoint LinUCB (Li et al., WWW 2010) choosing a
   discrete risk threshold from [0.2, 0.4, 0.6, 0.8] based solely on anonymous
   decision-time context features.

Safety guarantee:
- Policies ONLY return PolicyAdvice (should_remind, threshold, reason).
- Policies NEVER hold execution authority and NEVER see raw commands, paths,
  machine hostnames, chat text, current-turn feedback, or simulated ground truth.
"""

from __future__ import annotations

from abc import ABC, abstractmethod
from dataclasses import dataclass
from typing import Any, Mapping, Optional, Sequence

import numpy as np

from .rules import (
    ActionCategory,
    DeviceRole,
    LOW_RISK_ACTIONS,
    Mode,
    PolicyAdvice,
    ProjectCategory,
    normalize_mode,
)

DISCRETE_THRESHOLDS: tuple[float, ...] = (0.2, 0.4, 0.6, 0.8)

ALLOWED_CONTEXT_KEYS: frozenset[str] = frozenset(
    {
        "mode",
        "device_role",
        "project_category",
        "action_category",
        "risk_score",
        "recent_request_density",
        "historical_approval_rate",
        "historical_annoyance_rate",
    }
)

FORBIDDEN_KEY_SUBSTRINGS: tuple[str, ...] = (
    "command",
    "cmd",
    "shell",
    "path",
    "file",
    "hostname",
    "host",
    "machine",
    "ip_addr",
    "chat",
    "prompt",
    "message",
    "text",
    "ground_truth",
    "true_",
    "hidden_",
    "current_feedback",
    "label",
    "eval_reward",
    "tau_star",
)

DEVICE_ROLES_ORDERED: tuple[str, ...] = (
    DeviceRole.PRIMARY_WORKSTATION.value,
    DeviceRole.AGENT_HOST_VPS.value,
    DeviceRole.SECONDARY_VPS.value,
)

PROJECT_CATEGORIES_ORDERED: tuple[str, ...] = (
    ProjectCategory.CORE_APP.value,
    ProjectCategory.INFRA_OPS.value,
    ProjectCategory.DOCS_NOTES.value,
    ProjectCategory.SANDBOX_EXP.value,
)

OPTIONAL_ACTIONS_ORDERED: tuple[str, ...] = LOW_RISK_ACTIONS

FEATURE_NAMES: tuple[str, ...] = (
    "bias",
    "mode_is_custom",
    "device_primary_workstation",
    "device_agent_host_vps",
    "project_cat_core_app",
    "project_cat_infra_ops",
    "project_cat_docs_notes",
    "action_chat_query",
    "action_read_logs",
    "action_resume_session",
    "action_workspace_edit",
    "risk_score",
    "recent_request_density",
    "historical_approval_rate",
    "historical_annoyance_rate",
)


def validate_anonymous_context_dict(payload: Mapping[str, Any]) -> None:
    """Strictly validate that a context mapping contains only allowed anonymous keys."""
    keys = set(payload.keys())
    unknown = keys - ALLOWED_CONTEXT_KEYS
    if unknown:
        raise ValueError(f"Disallowed or leaky context keys detected: {sorted(unknown)}")
    for key in keys:
        lowered = key.lower()
        for bad in FORBIDDEN_KEY_SUBSTRINGS:
            if bad in lowered:
                raise ValueError(f"Forbidden key pattern '{bad}' in context key '{key}'")
    missing = ALLOWED_CONTEXT_KEYS - keys
    if missing:
        raise ValueError(f"Missing required anonymous context keys: {sorted(missing)}")


@dataclass(frozen=True)
class AnonymousContext:
    """Decision-time anonymous feature snapshot passed to reminder policies."""

    mode: str
    device_role: str
    project_category: str
    action_category: str
    risk_score: float
    recent_request_density: float
    historical_approval_rate: float
    historical_annoyance_rate: float

    def __post_init__(self) -> None:
        norm_mode = normalize_mode(self.mode)
        if norm_mode not in (Mode.AUTONOMOUS.value, Mode.CUSTOM.value):
            raise ValueError(
                f"Optional policy context only allows autonomous/custom mode, got '{self.mode}'"
            )
        if self.device_role not in DEVICE_ROLES_ORDERED:
            raise ValueError(f"Unknown anonymous device_role: '{self.device_role}'")
        if self.project_category not in PROJECT_CATEGORIES_ORDERED:
            raise ValueError(f"Unknown anonymous project_category: '{self.project_category}'")
        if self.action_category not in OPTIONAL_ACTIONS_ORDERED:
            raise ValueError(
                f"Action '{self.action_category}' is not eligible for optional reminder policy"
            )
        for name, value in (
            ("risk_score", self.risk_score),
            ("recent_request_density", self.recent_request_density),
            ("historical_approval_rate", self.historical_approval_rate),
            ("historical_annoyance_rate", self.historical_annoyance_rate),
        ):
            if not (0.0 <= float(value) <= 1.0):
                raise ValueError(f"{name} must be within [0, 1], got {value}")

    def to_dict(self) -> dict[str, object]:
        data: dict[str, object] = {
            "mode": normalize_mode(self.mode),
            "device_role": self.device_role,
            "project_category": self.project_category,
            "action_category": self.action_category,
            "risk_score": round(float(self.risk_score), 4),
            "recent_request_density": round(float(self.recent_request_density), 4),
            "historical_approval_rate": round(float(self.historical_approval_rate), 4),
            "historical_annoyance_rate": round(float(self.historical_annoyance_rate), 4),
        }
        validate_anonymous_context_dict(data)
        return data

    @classmethod
    def from_dict(cls, payload: Mapping[str, Any]) -> "AnonymousContext":
        validate_anonymous_context_dict(payload)
        return cls(
            mode=str(payload["mode"]),
            device_role=str(payload["device_role"]),
            project_category=str(payload["project_category"]),
            action_category=str(payload["action_category"]),
            risk_score=float(payload["risk_score"]),
            recent_request_density=float(payload["recent_request_density"]),
            historical_approval_rate=float(payload["historical_approval_rate"]),
            historical_annoyance_rate=float(payload["historical_annoyance_rate"]),
        )


def extract_context_features(context: AnonymousContext) -> np.ndarray:
    """Convert AnonymousContext into a compact, non-collinear numeric feature vector.

    Reference categories (absorbed into bias=1.0):
    - mode: autonomous
    - device_role: secondary_vps
    - project_category: cat_sandbox_exp
    - action_category: service_restart
    """
    norm_mode = normalize_mode(context.mode)
    vec = np.array(
        [
            1.0,
            1.0 if norm_mode == Mode.CUSTOM.value else 0.0,
            1.0 if context.device_role == DeviceRole.PRIMARY_WORKSTATION.value else 0.0,
            1.0 if context.device_role == DeviceRole.AGENT_HOST_VPS.value else 0.0,
            1.0 if context.project_category == ProjectCategory.CORE_APP.value else 0.0,
            1.0 if context.project_category == ProjectCategory.INFRA_OPS.value else 0.0,
            1.0 if context.project_category == ProjectCategory.DOCS_NOTES.value else 0.0,
            1.0 if context.action_category == ActionCategory.CHAT_QUERY.value else 0.0,
            1.0 if context.action_category == ActionCategory.READ_LOGS.value else 0.0,
            1.0 if context.action_category == ActionCategory.RESUME_SESSION.value else 0.0,
            1.0 if context.action_category == ActionCategory.WORKSPACE_EDIT.value else 0.0,
            float(context.risk_score),
            float(context.recent_request_density),
            float(context.historical_approval_rate),
            float(context.historical_annoyance_rate),
        ],
        dtype=np.float64,
    )
    return vec


class ReminderPolicy(ABC):
    """Base interface for advisory reminder policies."""

    name: str

    @abstractmethod
    def advise(self, context: AnonymousContext) -> PolicyAdvice:
        """Return advisory reminder suggestion, threshold, and reason."""

    def update(self, context: AnonymousContext, advice: PolicyAdvice, training_reward: float) -> None:
        """Update internal policy parameters from observable training feedback only."""
        return None


class AlwaysRemindPolicy(ReminderPolicy):
    """Baseline 1: always suggest reminding the user on optional requests."""

    name = "always_remind"

    def advise(self, context: AnonymousContext) -> PolicyAdvice:
        return PolicyAdvice(
            policy_name=self.name,
            should_remind=True,
            threshold=0.0,
            reason=(
                f"baseline always_remind: risk_score={context.risk_score:.2f} >= 0.00 "
                f"-> suggest_reminder"
            ),
        )


class FixedThresholdPolicy(ReminderPolicy):
    """Baseline 2: remind iff risk_score reaches a fixed threshold (default 0.5)."""

    def __init__(self, threshold: float = 0.5, name: Optional[str] = None) -> None:
        if not (0.0 <= threshold <= 1.0):
            raise ValueError(f"threshold must be in [0, 1], got {threshold}")
        self.threshold = float(threshold)
        self.name = name or f"fixed_threshold_{self.threshold:g}"

    def advise(self, context: AnonymousContext) -> PolicyAdvice:
        should_remind = context.risk_score >= self.threshold
        cmp_op = ">=" if should_remind else "<"
        verdict = "suggest_reminder" if should_remind else "proceed_without_reminder"
        return PolicyAdvice(
            policy_name=self.name,
            should_remind=should_remind,
            threshold=self.threshold,
            reason=(
                f"fixed_threshold={self.threshold:.2f}: "
                f"risk_score={context.risk_score:.2f} {cmp_op} {self.threshold:.2f} -> {verdict}"
            ),
        )


class LinUCBContextualBanditPolicy(ReminderPolicy):
    """Disjoint LinUCB (Li et al., 2010) selecting from discrete thresholds.

    For each threshold arm a in thresholds (default [0.2, 0.4, 0.6, 0.8]):
      A_a <- lambda * I_d + sum x_t x_t^T
      b_a <- sum r_t * x_t
      theta_a = A_a^{-1} b_a
      UCB_a(x) = theta_a^T x + alpha * sqrt(x^T A_a^{-1} x)

    Tie-breaking uses an independent RNG owned by this policy instance so
    simulator randomness stays strictly decoupled across policies.
    """

    name = "linucb_contextual_bandit"

    def __init__(
        self,
        thresholds: Sequence[float] = DISCRETE_THRESHOLDS,
        alpha: float = 0.35,
        ridge_lambda: float = 1.0,
        policy_seed: int = 0,
    ) -> None:
        self.thresholds: tuple[float, ...] = tuple(float(t) for t in thresholds)
        if not self.thresholds:
            raise ValueError("thresholds must be non-empty")
        if alpha < 0.0:
            raise ValueError(f"alpha must be >= 0, got {alpha}")
        if ridge_lambda <= 0.0:
            raise ValueError(f"ridge_lambda must be > 0, got {ridge_lambda}")

        self.alpha = float(alpha)
        self.ridge_lambda = float(ridge_lambda)
        self.dim = len(FEATURE_NAMES)
        self.rng = np.random.default_rng(policy_seed)

        self._A: list[np.ndarray] = [
            self.ridge_lambda * np.eye(self.dim, dtype=np.float64)
            for _ in self.thresholds
        ]
        self._b: list[np.ndarray] = [
            np.zeros(self.dim, dtype=np.float64) for _ in self.thresholds
        ]
        self.arm_pull_counts: list[int] = [0 for _ in self.thresholds]

    def _compute_ucb_scores(self, x: np.ndarray) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
        n_arms = len(self.thresholds)
        means = np.empty(n_arms, dtype=np.float64)
        bonuses = np.empty(n_arms, dtype=np.float64)
        for idx in range(n_arms):
            A = self._A[idx]
            b = self._b[idx]
            theta = np.linalg.solve(A, b)
            A_inv_x = np.linalg.solve(A, x)
            means[idx] = float(theta @ x)
            quad = max(0.0, float(x @ A_inv_x))
            bonuses[idx] = self.alpha * float(np.sqrt(quad))
        return means + bonuses, means, bonuses

    def advise(self, context: AnonymousContext) -> PolicyAdvice:
        x = extract_context_features(context)
        ucb_scores, means, bonuses = self._compute_ucb_scores(x)

        max_score = float(np.max(ucb_scores))
        # Independent RNG tie-break when arms have numerically equal UCB scores.
        tied_indices = np.flatnonzero(np.isclose(ucb_scores, max_score, atol=1e-12, rtol=0.0))
        if len(tied_indices) == 1:
            chosen_idx = int(tied_indices[0])
        else:
            chosen_idx = int(self.rng.choice(tied_indices))

        chosen_threshold = self.thresholds[chosen_idx]
        should_remind = context.risk_score >= chosen_threshold
        cmp_op = ">=" if should_remind else "<"
        verdict = "suggest_reminder" if should_remind else "proceed_without_reminder"

        reason = (
            f"linucb_selected_threshold={chosen_threshold:.2f} "
            f"(pred={means[chosen_idx]:+.2f}, bonus={bonuses[chosen_idx]:.2f}, "
            f"ucb={ucb_scores[chosen_idx]:+.2f}); "
            f"risk_score={context.risk_score:.2f} {cmp_op} {chosen_threshold:.2f} -> {verdict}"
        )
        return PolicyAdvice(
            policy_name=self.name,
            should_remind=should_remind,
            threshold=chosen_threshold,
            reason=reason,
        )

    def update(self, context: AnonymousContext, advice: PolicyAdvice, training_reward: float) -> None:
        if advice.threshold is None:
            return
        try:
            arm_idx = self.thresholds.index(float(advice.threshold))
        except ValueError as exc:
            raise ValueError(
                f"Advice threshold {advice.threshold} not in arms {self.thresholds}"
            ) from exc

        x = extract_context_features(context)
        self._A[arm_idx] += np.outer(x, x)
        self._b[arm_idx] += float(training_reward) * x
        self.arm_pull_counts[arm_idx] += 1


def create_policy(policy_name: str, policy_seed: int = 0) -> ReminderPolicy:
    """Factory for the three benchmark policies."""
    if policy_name == "always_remind":
        return AlwaysRemindPolicy()
    if policy_name == "fixed_threshold_0.5":
        return FixedThresholdPolicy(threshold=0.5, name="fixed_threshold_0.5")
    if policy_name == "linucb_contextual_bandit":
        return LinUCBContextualBanditPolicy(
            thresholds=DISCRETE_THRESHOLDS,
            alpha=0.35,
            ridge_lambda=1.0,
            policy_seed=policy_seed,
        )
    raise ValueError(f"Unknown policy name: '{policy_name}'")
