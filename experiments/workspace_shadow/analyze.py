"""Two checks with different denominators. These never modify the original RL data."""
import argparse
import csv
import json
from collections import Counter, defaultdict
from pathlib import Path
from statistics import median

from rl.policies import AnonymousContext, FixedThresholdPolicy, LinUCBContextualBanditPolicy
from rl.policies import extract_context_features
from .observer import frozen_policy
from rl.simulator import generate_seed_scenario, run_policy_on_scenario


def by_action():
    """Paired, online learning and fixed policy using identical synthetic cases."""
    counts = defaultdict(Counter)
    for seed in range(30):
        scenario = generate_seed_scenario(seed)
        fixed = run_policy_on_scenario(scenario, FixedThresholdPolicy(0.5))
        online = run_policy_on_scenario(scenario, LinUCBContextualBanditPolicy(policy_seed=seed*10000+303))
        for left, right in zip(fixed.records, online.records, strict=True):
            if left.request != right.request or left.true_wants_reminder != right.true_wants_reminder:
                raise ValueError("unpaired requests")
            if right.decision.policy_advice is None:
                if left.decision.policy_advice is not None or left.decision.prompt_user != right.decision.prompt_user:
                    raise ValueError("protected path changed")
                continue
            c = counts[right.request.action_category]
            c["n"] += 1
            c["wanted"] += int(right.true_wants_reminder)
            for key, rec in (("fixed", left), ("linucb", right)):
                c[key] += int(rec.decision.prompt_user)
                c[key + "_missed"] += int(rec.true_wants_reminder and not rec.decision.prompt_user)
            c["fewer"] += left.decision.prompt_user - right.decision.prompt_user
            c["reward_delta"] += right.eval_reward - left.eval_reward
    return [dict(action=k, **c) for k, c in sorted(counts.items())]


def profile_sensitivity(paired):
    """Hold every input fixed. Vary only the synthetic training run, not the job mix."""
    cases = [r for r in paired["rows"] if r["consulted"]]
    contexts = [AnonymousContext.from_dict(r["context"]) for r in cases]
    fixed = sum(FixedThresholdPolicy(0.5).advise(c).should_remind for c in contexts)
    rows = []
    for seed in range(60, 90):
        policy = LinUCBContextualBanditPolicy(policy_seed=seed*10000+303)
        run_policy_on_scenario(generate_seed_scenario(seed), policy)
        suggestions = [policy.advise(context) for context in contexts]
        if seed == 60 and [s.threshold for s in suggestions] != [r["threshold"] for r in cases]:
            raise ValueError("seed 60 did not reproduce the observer")
        count = sum(int(s.should_remind) for s in suggestions)
        rows.append(dict(training_seed=seed, events=len(cases), fixed=fixed,
                         linucb=count, delta=count - fixed))
    return rows


def arm_scores(paired):
    """Explain each recommendation with the exact simulator implementation."""
    model = frozen_policy()
    rows = []
    for item in paired["rows"]:
        if not item["consulted"]:
            continue
        context = AnonymousContext.from_dict(item["context"])
        scores, estimates, bonuses = model._compute_ucb_scores(extract_context_features(context))
        selected = model.advise(context)
        if selected.threshold != item["threshold"] or selected.should_remind != item["suggested"]:
            raise ValueError("arm and API record diverged")
        for arm, threshold in enumerate(model.thresholds):
            rows.append(dict(index=item["index"], risk=context.risk_score, threshold=threshold,
                             estimate=round(float(estimates[arm]), 8), bonus=round(float(bonuses[arm]), 8),
                             score=round(float(scores[arm]), 8), selected=int(selected.threshold == threshold)))
    return rows


def save(folder, file, rows):
    with (folder / file).open("w", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=list(rows[0]), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True, help="folder containing paired.json")
    args = parser.parse_args()
    paired = json.loads((args.out / "paired.json").read_text())
    actions = by_action()
    profiles = profile_sensitivity(paired)
    save(args.out, "by_action.csv", actions)
    save(args.out, "profiles.csv", profiles)
    save(args.out, "arm_scores.csv", arm_scores(paired))
    y = [r["linucb"] for r in profiles]
    d = [r["delta"] for r in profiles]
    print("Offline optional cases:", sum(a["n"] for a in actions),
          "net fewer:", sum(a["fewer"] for a in actions))
    print("Frozen replay | min, median, max:", min(y), median(y), max(y),
          "| fewer, equal, more:", sum(x < 0 for x in d), d.count(0), sum(x > 0 for x in d))
