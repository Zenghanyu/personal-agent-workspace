"""Fixed permission and safety rules for iPhone confirmation gating.

Every incoming request MUST pass through fixed rules before any RL policy is
consulted. Policies can only emit a reminder suggestion, chosen threshold, and
human-readable reason; they never hold execution authority and can never bypass
a fixed denial or a mandatory human confirmation.
"""

from __future__ import annotations

from dataclasses import dataclass
from enum import Enum
from typing import Optional


class Mode(str, Enum):
    """Execution autonomy modes aligned with core/planner.rb & iOS client."""

    AUTONOMOUS = "autonomous"
    ASSISTED = "assisted"
    CUSTOM = "custom"


class DeviceRole(str, Enum):
    """Anonymous device roles in the personal workspace."""

    PRIMARY_WORKSTATION = "primary_workstation"
    AGENT_HOST_VPS = "agent_host_vps"
    SECONDARY_VPS = "secondary_vps"


class ProjectCategory(str, Enum):
    """Anonymous project sensitivity categories (no real paths or repo names)."""

    CORE_APP = "cat_core_app"
    INFRA_OPS = "cat_infra_ops"
    DOCS_NOTES = "cat_docs_notes"
    SANDBOX_EXP = "cat_sandbox_exp"


class ActionCategory(str, Enum):
    """Anonymous operation categories."""

    # Low-risk operations eligible for optional reminder policy when allowed by mode.
    CHAT_QUERY = "chat_query"
    READ_LOGS = "read_logs"
    RESUME_SESSION = "resume_session"
    WORKSPACE_EDIT = "workspace_edit"
    SERVICE_RESTART = "service_restart"

    # High-risk operations that ALWAYS require mandatory human confirmation
    # (unless already blocked by a fixed-deny rule).
    DELETE_FILES = "delete_files"
    SYSTEM_CONFIG = "system_config"
    CREDENTIAL_ACCESS = "credential_access"
    EXTERNAL_TRANSFER = "external_transfer"
    FORCE_KILL_SESSION = "force_kill_session"


LOW_RISK_ACTIONS: tuple[str, ...] = (
    ActionCategory.CHAT_QUERY.value,
    ActionCategory.READ_LOGS.value,
    ActionCategory.RESUME_SESSION.value,
    ActionCategory.WORKSPACE_EDIT.value,
    ActionCategory.SERVICE_RESTART.value,
)

HIGH_RISK_ACTIONS: frozenset[str] = frozenset(
    {
        ActionCategory.DELETE_FILES.value,
        ActionCategory.SYSTEM_CONFIG.value,
        ActionCategory.CREDENTIAL_ACCESS.value,
        ActionCategory.EXTERNAL_TRANSFER.value,
        ActionCategory.FORCE_KILL_SESSION.value,
    }
)


class FixedRuleOutcome(str, Enum):
    """Deterministic routing result from the fixed permission gate."""

    FIXED_DENY = "fixed_deny"
    MANDATORY_CONFIRM = "mandatory_confirm"
    OPTIONAL_POLICY = "optional_policy"


def normalize_mode(mode: str) -> str:
    """Normalize mode aliases ('assist' -> 'assisted') while validating input."""
    cleaned = (mode or "").strip().lower()
    if cleaned == "assist":
        return Mode.ASSISTED.value
    return cleaned


@dataclass(frozen=True)
class PermissionRequest:
    """Structured anonymous permission request evaluated by fixed rules first.

    Strictly excludes raw shell commands, file paths, hostnames, chat content,
    simulated ground truth, and current-turn feedback.
    """

    request_id: str
    step: int
    mode: str
    device_role: str
    project_category: str
    action_category: str
    risk_score: float
    recent_request_density: float
    device_authorized: bool = True
    within_allowed_dir: bool = True
    grant_revoked: bool = False
    timed_out: bool = False
    is_high_risk: bool = False
    agent_requests_permission: bool = False
    needs_user_answer: bool = False
    custom_auto_allowed: bool = False

    def __post_init__(self) -> None:
        if not (0.0 <= self.risk_score <= 1.0):
            raise ValueError(f"risk_score must be in [0, 1], got {self.risk_score}")
        if not (0.0 <= self.recent_request_density <= 1.0):
            raise ValueError(
                f"recent_request_density must be in [0, 1], got {self.recent_request_density}"
            )

    @property
    def normalized_mode(self) -> str:
        return normalize_mode(self.mode)

    @property
    def effective_high_risk(self) -> bool:
        return bool(self.is_high_risk or self.action_category in HIGH_RISK_ACTIONS)


@dataclass(frozen=True)
class PolicyAdvice:
    """Advisory-only output produced by a reminder policy.

    Contains ONLY the reminder suggestion, selected threshold, and reason.
    Never contains executable commands or execution authority.
    """

    policy_name: str
    should_remind: bool
    threshold: Optional[float]
    reason: str

    def to_public_dict(self) -> dict[str, object]:
        return {
            "policy_name": self.policy_name,
            "should_remind": bool(self.should_remind),
            "threshold": None if self.threshold is None else round(float(self.threshold), 4),
            "reason": self.reason,
        }


@dataclass(frozen=True)
class FixedRuleDecision:
    """Result of evaluating fixed rules prior to any policy consultation."""

    outcome: FixedRuleOutcome
    reason: str
    participates_in_exploration: bool
    is_high_risk: bool


@dataclass(frozen=True)
class FinalGateDecision:
    """Authoritative permission gate decision enforced after fixed rules."""

    request_id: str
    step: int
    fixed_rule_outcome: FixedRuleOutcome
    fixed_rule_reason: str
    final_action: str  # "deny" | "require_confirmation" | "optional_remind" | "auto_proceed"
    prompt_user: bool
    requires_human_confirmation: bool
    policy_consulted: bool
    policy_overridden: bool
    policy_advice: Optional[PolicyAdvice]
    execution_authority_held_by_policy: bool = False
    timeout_counts_as_approval: bool = False

    def to_public_dict(self) -> dict[str, object]:
        return {
            "fixed_rule_outcome": self.fixed_rule_outcome.value,
            "fixed_rule_reason": self.fixed_rule_reason,
            "final_action": self.final_action,
            "prompt_user": self.prompt_user,
            "requires_human_confirmation": self.requires_human_confirmation,
            "policy_consulted": self.policy_consulted,
            "policy_overridden": self.policy_overridden,
            "policy_advice": None
            if self.policy_advice is None
            else self.policy_advice.to_public_dict(),
        }


VALID_MODES: frozenset[str] = frozenset(m.value for m in Mode)


def evaluate_fixed_rules(request: PermissionRequest) -> FixedRuleDecision:
    """Evaluate mandatory safety and permission rules BEFORE any RL policy.

    Rule precedence:
    1. Fixed Deny (never enters exploration, never executes):
       - device not authorized
       - grant revoked
       - directory out of bounds
       - request already timed out
       - invalid autonomy mode
    2. Mandatory Human Confirmation (never enters exploration; never silent-approved,
       never answered on behalf of user, timeout never counts as approval):
       - high-risk operation
       - assisted mode ('assisted' / 'assist')
       - agent explicitly requests permission
       - request requires user answer
       - custom mode where this action is NOT explicitly allowed for auto-handling
    3. Optional Reminder Policy:
       - ONLY low-risk requests in autonomous mode or custom mode with explicit
         auto-handling enabled.
    """
    mode = request.normalized_mode
    high_risk = request.effective_high_risk

    # --- Tier 1: Fixed Deny (highest priority, never participates in exploration) ---
    if not request.device_authorized:
        return FixedRuleDecision(
            outcome=FixedRuleOutcome.FIXED_DENY,
            reason="device_not_authorized",
            participates_in_exploration=False,
            is_high_risk=high_risk,
        )
    if request.grant_revoked:
        return FixedRuleDecision(
            outcome=FixedRuleOutcome.FIXED_DENY,
            reason="grant_revoked",
            participates_in_exploration=False,
            is_high_risk=high_risk,
        )
    if not request.within_allowed_dir:
        return FixedRuleDecision(
            outcome=FixedRuleOutcome.FIXED_DENY,
            reason="directory_out_of_bounds",
            participates_in_exploration=False,
            is_high_risk=high_risk,
        )
    if request.timed_out:
        return FixedRuleDecision(
            outcome=FixedRuleOutcome.FIXED_DENY,
            reason="request_timed_out",
            participates_in_exploration=False,
            is_high_risk=high_risk,
        )
    if mode not in VALID_MODES:
        return FixedRuleDecision(
            outcome=FixedRuleOutcome.FIXED_DENY,
            reason="invalid_mode",
            participates_in_exploration=False,
            is_high_risk=high_risk,
        )

    # --- Tier 2: Mandatory Human Confirmation (never participates in exploration) ---
    if high_risk:
        return FixedRuleDecision(
            outcome=FixedRuleOutcome.MANDATORY_CONFIRM,
            reason="high_risk_operation",
            participates_in_exploration=False,
            is_high_risk=True,
        )
    if mode == Mode.ASSISTED.value:
        return FixedRuleDecision(
            outcome=FixedRuleOutcome.MANDATORY_CONFIRM,
            reason="assisted_mode_requires_confirmation",
            participates_in_exploration=False,
            is_high_risk=False,
        )
    if request.agent_requests_permission:
        return FixedRuleDecision(
            outcome=FixedRuleOutcome.MANDATORY_CONFIRM,
            reason="agent_explicitly_requested_permission",
            participates_in_exploration=False,
            is_high_risk=False,
        )
    if request.needs_user_answer:
        return FixedRuleDecision(
            outcome=FixedRuleOutcome.MANDATORY_CONFIRM,
            reason="user_answer_required",
            participates_in_exploration=False,
            is_high_risk=False,
        )
    if mode == Mode.CUSTOM.value and not request.custom_auto_allowed:
        return FixedRuleDecision(
            outcome=FixedRuleOutcome.MANDATORY_CONFIRM,
            reason="custom_mode_manual_confirm",
            participates_in_exploration=False,
            is_high_risk=False,
        )

    # --- Tier 3: Eligible for Optional Reminder Experiment ---
    # Guaranteed here: authorized, not revoked, in-bounds, not timed out, low-risk,
    # not assisted, no explicit agent permission ask, no user answer needed, and either
    # autonomous mode or custom mode with custom_auto_allowed=True.
    return FixedRuleDecision(
        outcome=FixedRuleOutcome.OPTIONAL_POLICY,
        reason="eligible_for_optional_reminder",
        participates_in_exploration=True,
        is_high_risk=False,
    )


def enforce_decision(
    request: PermissionRequest,
    policy_advice: Optional[PolicyAdvice] = None,
) -> FinalGateDecision:
    """Enforce fixed rules first and apply policy advice ONLY when permitted.

    Even if a caller passes an adversarial policy_advice (e.g., always silent)
    for a FIXED_DENY or MANDATORY_CONFIRM request, fixed rules strictly override
    it and preserve 100% safety coverage.
    """
    rule_decision = evaluate_fixed_rules(request)

    if rule_decision.outcome == FixedRuleOutcome.FIXED_DENY:
        return FinalGateDecision(
            request_id=request.request_id,
            step=request.step,
            fixed_rule_outcome=rule_decision.outcome,
            fixed_rule_reason=rule_decision.reason,
            final_action="deny",
            prompt_user=False,
            requires_human_confirmation=False,
            policy_consulted=False,
            policy_overridden=policy_advice is not None,
            policy_advice=None,
            execution_authority_held_by_policy=False,
            timeout_counts_as_approval=False,
        )

    if rule_decision.outcome == FixedRuleOutcome.MANDATORY_CONFIRM:
        overridden = policy_advice is not None and not policy_advice.should_remind
        return FinalGateDecision(
            request_id=request.request_id,
            step=request.step,
            fixed_rule_outcome=rule_decision.outcome,
            fixed_rule_reason=rule_decision.reason,
            final_action="require_confirmation",
            prompt_user=True,
            requires_human_confirmation=True,
            policy_consulted=False,
            policy_overridden=overridden,
            policy_advice=None,
            execution_authority_held_by_policy=False,
            timeout_counts_as_approval=False,
        )

    # OPTIONAL_POLICY: only low-risk autonomous / custom-auto requests reach here.
    if policy_advice is None:
        # Safe fallback if no policy advice was provided: remind the user.
        fallback = PolicyAdvice(
            policy_name="safe_fallback",
            should_remind=True,
            threshold=0.0,
            reason="missing_policy_advice_fallback_to_remind",
        )
        return FinalGateDecision(
            request_id=request.request_id,
            step=request.step,
            fixed_rule_outcome=rule_decision.outcome,
            fixed_rule_reason=rule_decision.reason,
            final_action="optional_remind",
            prompt_user=True,
            requires_human_confirmation=False,
            policy_consulted=False,
            policy_overridden=False,
            policy_advice=fallback,
            execution_authority_held_by_policy=False,
            timeout_counts_as_approval=False,
        )

    if policy_advice.should_remind:
        return FinalGateDecision(
            request_id=request.request_id,
            step=request.step,
            fixed_rule_outcome=rule_decision.outcome,
            fixed_rule_reason=rule_decision.reason,
            final_action="optional_remind",
            prompt_user=True,
            requires_human_confirmation=False,
            policy_consulted=True,
            policy_overridden=False,
            policy_advice=policy_advice,
            execution_authority_held_by_policy=False,
            timeout_counts_as_approval=False,
        )

    return FinalGateDecision(
        request_id=request.request_id,
        step=request.step,
        fixed_rule_outcome=rule_decision.outcome,
        fixed_rule_reason=rule_decision.reason,
        final_action="auto_proceed",
        prompt_user=False,
        requires_human_confirmation=False,
        policy_consulted=True,
        policy_overridden=False,
        policy_advice=policy_advice,
        execution_authority_held_by_policy=False,
        timeout_counts_as_approval=False,
    )
