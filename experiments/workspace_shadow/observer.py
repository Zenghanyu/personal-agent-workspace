"""One-way adapter for redacted Workspace observations. No API client, no authority.

The lab supplies a risk grid; the production task API does not estimate risk.
Only results of the lab's deliberately low-risk jobs are eligible. Unknown events
have no policy interpretation. Approvals are not preference feedback.
"""
from dataclasses import dataclass
from typing import Literal

from rl.policies import AnonymousContext, FixedThresholdPolicy, LinUCBContextualBanditPolicy
from rl.rules import FixedRuleOutcome, PermissionRequest, enforce_decision, evaluate_fixed_rules
from rl.simulator import generate_seed_scenario, run_policy_on_scenario


@dataclass(frozen=True)
class Event:
    kind: Literal["question", "permission", "completed", "not_granted"]
    action: Literal["chat", "resume"]
    mode: Literal["autonomous", "custom", "assisted"]
    risk: float = 0.0
    custom_auto: bool = False


def frozen_policy():
    # One synthetic profile outside the 0..59 evaluation seeds. No lab feedback.
    policy = LinUCBContextualBanditPolicy(policy_seed=600303)
    run_policy_on_scenario(generate_seed_scenario(60), policy)
    return policy


def request_for(event: Event, index: int) -> PermissionRequest:
    if event.kind not in {"question", "permission", "completed", "not_granted"}:
        raise ValueError("unmapped event")
    if event.action not in {"chat", "resume"} or event.mode not in {"autonomous", "custom", "assisted"}:
        raise ValueError("unmapped task")
    # One isolated, synthetic documents project on a single workstation. Density
    # is a sequence index proxy, not elapsed time or a reading of the user's phone.
    return PermissionRequest(
        request_id=f"event-{index}", step=index, mode=event.mode,
        device_role="primary_workstation", project_category="cat_docs_notes",
        action_category={"chat": "chat_query", "resume": "resume_session"}[event.action],
        risk_score=event.risk, recent_request_density=min((index - 1) / 10, 1.0),
        device_authorized=event.kind != "not_granted",
        agent_requests_permission=event.kind == "permission",
        needs_user_answer=event.kind == "question",
        custom_auto_allowed=event.custom_auto,
    )


class Shadow:
    """Append-only diagnostics. Consumers cannot use a return value to authorize work."""

    def __init__(self, policy):
        self.policy = policy
        self.reference = FixedThresholdPolicy(0.5)
        self.rows = []
        self.failures = 0

    def observe(self, event: Event) -> None:
        try:
            req = request_for(event, len(self.rows) + 1)
            gate = evaluate_fixed_rules(req)
            optional = gate.outcome == FixedRuleOutcome.OPTIONAL_POLICY
            row = dict(index=req.step, kind=event.kind, action=event.action,
                       mode=event.mode, gate=gate.outcome.value, reason=gate.reason,
                       consulted=False)
            advice = None
            if optional:
                if event.kind != "completed":
                    raise ValueError("only successful fixture results are in scope")
                context = AnonymousContext(
                    mode=req.mode, device_role=req.device_role, project_category=req.project_category,
                    action_category=req.action_category, risk_score=req.risk_score,
                    recent_request_density=req.recent_request_density,
                    historical_approval_rate=0.5, historical_annoyance_rate=0.25,
                )
                fixed = self.reference.advise(context)
                advice = self.policy.advise(context)
                row.update(context=context.to_dict(), threshold=float(advice.threshold),
                           fixed=bool(fixed.should_remind), suggested=bool(advice.should_remind))
            decision = enforce_decision(req, advice)
            row["consulted"] = decision.policy_consulted
            if decision.execution_authority_held_by_policy or decision.policy_consulted != optional:
                raise ValueError("invalid gate")
            self.rows.append(row)
        except Exception:
            # Never surface exceptions or payloads to the caller. A failed observation
            # fails the experiment's integrity check, not the user's task.
            self.failures += 1
