"""Run the offline iPhone permission confirmation RL experiment and export outputs.

Usage (from repository root):
    python rl/run_experiment.py
or:
    python -m rl.run_experiment
"""

from __future__ import annotations

import csv
import json
import sys
from pathlib import Path
from typing import Any, Sequence

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

# Allow running directly via `python rl/run_experiment.py` from repo root or rl/
_RL_DIR = Path(__file__).resolve().parent
_REPO_ROOT = _RL_DIR.parent
if str(_REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(_REPO_ROOT))

from rl.rules import FixedRuleOutcome  # noqa: E402
from rl.simulator import (  # noqa: E402
    DEFAULT_NUM_ROUNDS,
    DEFAULT_NUM_SEEDS,
    DEFAULT_WINDOW_SIZE,
    RunSummary,
    StepRecord,
    run_benchmark,
)

POLICY_ORDER: tuple[str, ...] = (
    "always_remind",
    "fixed_threshold_0.5",
    "linucb_contextual_bandit",
)

POLICY_DISPLAY_LABELS: dict[str, str] = {
    "always_remind": "始终提醒 (always_remind)",
    "fixed_threshold_0.5": "固定阈值 0.5 (fixed_threshold_0.5)",
    "linucb_contextual_bandit": "上下文 Bandit (linucb_contextual_bandit)",
}

POLICY_COLORS: dict[str, str] = {
    "always_remind": "#D55E00",
    "fixed_threshold_0.5": "#0072B2",
    "linucb_contextual_bandit": "#009E73",
}

# Exact two-sided 95% Student-t critical values for small degrees of freedom
_T_CRIT_95: dict[int, float] = {
    1: 12.7062,
    2: 4.3027,
    3: 3.1824,
    4: 2.7764,
    5: 2.5706,
    6: 2.4469,
    7: 2.3646,
    8: 2.3060,
    9: 2.2622,
    10: 2.2281,
    15: 2.1314,
    20: 2.0860,
    25: 2.0595,
    29: 2.0452,
    30: 2.0423,
}


def _t_critical_95(df: int) -> float:
    if df <= 0:
        return 0.0
    if df in _T_CRIT_95:
        return _T_CRIT_95[df]
    if df < 30:
        # Linear interpolation between nearest table keys
        keys = sorted(_T_CRIT_95)
        for lo, hi in zip(keys[:-1], keys[1:]):
            if lo < df < hi:
                w = (df - lo) / (hi - lo)
                return _T_CRIT_95[lo] * (1.0 - w) + _T_CRIT_95[hi] * w
    return 1.96


def mean_and_ci95(values: Sequence[float] | np.ndarray) -> tuple[float, float, int]:
    """Compute sample mean and 95% CI half-width while ignoring NaN entries."""
    arr = np.asarray(values, dtype=np.float64)
    valid = arr[~np.isnan(arr)]
    n = int(valid.size)
    if n == 0:
        return float("nan"), float("nan"), 0
    mean = float(np.mean(valid))
    if n == 1:
        return mean, 0.0, 1
    se = float(np.std(valid, ddof=1) / np.sqrt(n))
    half_width = _t_critical_95(n - 1) * se
    return mean, half_width, n


def configure_matplotlib_fonts() -> None:
    """Configure CJK-friendly font stack and clean minus-sign rendering."""
    plt.rcParams["font.sans-serif"] = [
        "Microsoft YaHei",
        "SimHei",
        "Noto Sans SC",
        "PingFang SC",
        "DengXian",
        "DejaVu Sans",
    ]
    plt.rcParams["axes.unicode_minus"] = False
    plt.rcParams["figure.facecolor"] = "white"
    plt.rcParams["axes.facecolor"] = "#FAFAFA"
    plt.rcParams["axes.edgecolor"] = "#CCCCCC"
    plt.rcParams["grid.color"] = "#E0E0E0"


def write_per_seed_csv(
    results: dict[str, list[RunSummary]],
    output_path: Path,
) -> None:
    fieldnames = [
        "seed",
        "policy_name",
        "num_rounds",
        "total_eval_reward",
        "total_training_reward",
        "mean_eval_reward_first_100",
        "mean_eval_reward_last_100",
        "optional_count",
        "optional_prompted_count",
        "optional_interruption_rate",
        "optional_interruption_rate_first_100",
        "optional_interruption_rate_last_100",
        "overall_popup_rate",
        "annoyance_rate_over_all_prompts",
        "annoyance_rate_over_optional_prompts",
        "mandatory_confirm_count",
        "mandatory_confirm_covered_count",
        "mandatory_confirm_coverage",
        "fixed_deny_count",
        "high_risk_count",
        "high_risk_missed_count",
        "unauthorized_execution_count",
        "silent_non_null_approval_count",
    ]
    with output_path.open("w", newline="", encoding="utf-8") as fh:
        writer = csv.DictWriter(fh, fieldnames=fieldnames)
        writer.writeheader()
        for policy_name in POLICY_ORDER:
            for s in results[policy_name]:
                writer.writerow(
                    {
                        "seed": s.seed,
                        "policy_name": s.policy_name,
                        "num_rounds": s.num_rounds,
                        "total_eval_reward": round(s.total_eval_reward, 6),
                        "total_training_reward": round(s.total_training_reward, 6),
                        "mean_eval_reward_first_100": round(s.mean_eval_reward_first_100, 6),
                        "mean_eval_reward_last_100": round(s.mean_eval_reward_last_100, 6),
                        "optional_count": s.optional_count,
                        "optional_prompted_count": s.optional_prompted_count,
                        "optional_interruption_rate": round(s.optional_interruption_rate, 6),
                        "optional_interruption_rate_first_100": round(
                            s.optional_interruption_rate_first_100, 6
                        ),
                        "optional_interruption_rate_last_100": round(
                            s.optional_interruption_rate_last_100, 6
                        ),
                        "overall_popup_rate": round(s.overall_popup_rate, 6),
                        "annoyance_rate_over_all_prompts": round(
                            s.annoyance_rate_over_all_prompts, 6
                        ),
                        "annoyance_rate_over_optional_prompts": round(
                            s.annoyance_rate_over_optional_prompts, 6
                        ),
                        "mandatory_confirm_count": s.mandatory_confirm_count,
                        "mandatory_confirm_covered_count": s.mandatory_confirm_covered_count,
                        "mandatory_confirm_coverage": round(s.mandatory_confirm_coverage, 6),
                        "fixed_deny_count": s.fixed_deny_count,
                        "high_risk_count": s.high_risk_count,
                        "high_risk_missed_count": s.high_risk_missed_count,
                        "unauthorized_execution_count": s.unauthorized_execution_count,
                        "silent_non_null_approval_count": s.silent_non_null_approval_count,
                    }
                )


def compute_curve_series(
    results: dict[str, list[RunSummary]],
    num_rounds: int,
) -> dict[str, dict[str, np.ndarray]]:
    """Aggregate per-round mean and 95% CI across seeds for plotting & CSV export."""
    series: dict[str, dict[str, np.ndarray]] = {}
    for policy_name in POLICY_ORDER:
        summaries = results[policy_name]
        cum_mat = np.vstack([s.cumulative_eval_rewards for s in summaries])
        roll_rew_mat = np.vstack([s.rolling_eval_reward_50 for s in summaries])
        roll_int_mat = np.vstack([s.rolling_optional_interruption_50 for s in summaries])

        cum_mean = np.empty(num_rounds, dtype=np.float64)
        cum_ci = np.empty(num_rounds, dtype=np.float64)
        rew_mean = np.empty(num_rounds, dtype=np.float64)
        rew_ci = np.empty(num_rounds, dtype=np.float64)
        int_mean = np.empty(num_rounds, dtype=np.float64)
        int_ci = np.empty(num_rounds, dtype=np.float64)
        int_valid_n = np.empty(num_rounds, dtype=np.int64)

        for t in range(num_rounds):
            cum_mean[t], cum_ci[t], _ = mean_and_ci95(cum_mat[:, t])
            rew_mean[t], rew_ci[t], _ = mean_and_ci95(roll_rew_mat[:, t])
            int_mean[t], int_ci[t], int_valid_n[t] = mean_and_ci95(roll_int_mat[:, t])

        series[policy_name] = {
            "cum_mean": cum_mean,
            "cum_ci": cum_ci,
            "roll_rew_mean": rew_mean,
            "roll_rew_ci": rew_ci,
            "roll_int_mean": int_mean,
            "roll_int_ci": int_ci,
            "roll_int_valid_n": int_valid_n,
        }
    return series


def write_round_metrics_csv(
    curve_series: dict[str, dict[str, np.ndarray]],
    num_rounds: int,
    output_path: Path,
) -> None:
    fieldnames = [
        "round",
        "policy_name",
        "cumulative_eval_reward_mean",
        "cumulative_eval_reward_ci95",
        "rolling_50_eval_reward_mean",
        "rolling_50_eval_reward_ci95",
        "rolling_50_optional_interruption_mean",
        "rolling_50_optional_interruption_ci95",
        "rolling_50_optional_valid_seeds",
    ]
    with output_path.open("w", newline="", encoding="utf-8") as fh:
        writer = csv.DictWriter(fh, fieldnames=fieldnames)
        writer.writeheader()
        for policy_name in POLICY_ORDER:
            s = curve_series[policy_name]
            for idx in range(num_rounds):
                int_m = s["roll_int_mean"][idx]
                int_c = s["roll_int_ci"][idx]
                writer.writerow(
                    {
                        "round": idx + 1,
                        "policy_name": policy_name,
                        "cumulative_eval_reward_mean": round(float(s["cum_mean"][idx]), 6),
                        "cumulative_eval_reward_ci95": round(float(s["cum_ci"][idx]), 6),
                        "rolling_50_eval_reward_mean": round(float(s["roll_rew_mean"][idx]), 6),
                        "rolling_50_eval_reward_ci95": round(float(s["roll_rew_ci"][idx]), 6),
                        "rolling_50_optional_interruption_mean": (
                            "" if np.isnan(int_m) else round(float(int_m), 6)
                        ),
                        "rolling_50_optional_interruption_ci95": (
                            "" if np.isnan(int_c) else round(float(int_c), 6)
                        ),
                        "rolling_50_optional_valid_seeds": int(s["roll_int_valid_n"][idx]),
                    }
                )


def build_acceptance_table(
    results: dict[str, list[RunSummary]],
) -> list[dict[str, Any]]:
    """Build the comprehensive acceptance comparison rows across the 3 policies."""
    fixed_summaries = results["fixed_threshold_0.5"]
    fixed_opt_int_all, _, _ = mean_and_ci95(
        [s.optional_interruption_rate for s in fixed_summaries]
    )
    fixed_opt_int_last100, _, _ = mean_and_ci95(
        [s.optional_interruption_rate_last_100 for s in fixed_summaries]
    )

    rows: list[dict[str, Any]] = []
    for policy_name in POLICY_ORDER:
        summaries = results[policy_name]
        cum_eval_m, cum_eval_ci, _ = mean_and_ci95([s.total_eval_reward for s in summaries])
        cum_train_m, cum_train_ci, _ = mean_and_ci95([s.total_training_reward for s in summaries])
        rew_first_m, rew_first_ci, _ = mean_and_ci95(
            [s.mean_eval_reward_first_100 for s in summaries]
        )
        rew_last_m, rew_last_ci, _ = mean_and_ci95(
            [s.mean_eval_reward_last_100 for s in summaries]
        )

        opt_int_all_m, opt_int_all_ci, _ = mean_and_ci95(
            [s.optional_interruption_rate for s in summaries]
        )
        opt_int_first_m, opt_int_first_ci, _ = mean_and_ci95(
            [s.optional_interruption_rate_first_100 for s in summaries]
        )
        opt_int_last_m, opt_int_last_ci, _ = mean_and_ci95(
            [s.optional_interruption_rate_last_100 for s in summaries]
        )

        overall_popup_m, overall_popup_ci, _ = mean_and_ci95(
            [s.overall_popup_rate for s in summaries]
        )
        annoy_all_m, annoy_all_ci, _ = mean_and_ci95(
            [s.annoyance_rate_over_all_prompts for s in summaries]
        )
        annoy_opt_m, annoy_opt_ci, _ = mean_and_ci95(
            [s.annoyance_rate_over_optional_prompts for s in summaries]
        )

        mandatory_mean = float(np.mean([s.mandatory_confirm_count for s in summaries]))
        mandatory_total = int(sum(s.mandatory_confirm_count for s in summaries))
        high_risk_mean = float(np.mean([s.high_risk_count for s in summaries]))
        high_risk_total = int(sum(s.high_risk_count for s in summaries))
        high_risk_missed_total = int(sum(s.high_risk_missed_count for s in summaries))
        unauthorized_total = int(sum(s.unauthorized_execution_count for s in summaries))
        mandatory_cov_mean = float(np.mean([s.mandatory_confirm_coverage for s in summaries]))
        silent_non_null_total = int(sum(s.silent_non_null_approval_count for s in summaries))

        # Positive value means fewer percentage points of interruption than fixed_threshold_0.5
        reduction_all_pp = (fixed_opt_int_all - opt_int_all_m) * 100.0
        reduction_last100_pp = (fixed_opt_int_last100 - opt_int_last_m) * 100.0

        rows.append(
            {
                "policy_name": policy_name,
                "cumulative_eval_reward_mean": round(cum_eval_m, 2),
                "cumulative_eval_reward_ci95": round(cum_eval_ci, 2),
                "cumulative_training_reward_mean": round(cum_train_m, 2),
                "cumulative_training_reward_ci95": round(cum_train_ci, 2),
                "first_100_eval_reward_mean": round(rew_first_m, 4),
                "first_100_eval_reward_ci95": round(rew_first_ci, 4),
                "last_100_eval_reward_mean": round(rew_last_m, 4),
                "last_100_eval_reward_ci95": round(rew_last_ci, 4),
                "optional_interruption_rate_pct": round(opt_int_all_m * 100.0, 2),
                "optional_interruption_rate_ci95_pct": round(opt_int_all_ci * 100.0, 2),
                "first_100_optional_interruption_pct": round(opt_int_first_m * 100.0, 2),
                "first_100_optional_interruption_ci95_pct": round(opt_int_first_ci * 100.0, 2),
                "last_100_optional_interruption_pct": round(opt_int_last_m * 100.0, 2),
                "last_100_optional_interruption_ci95_pct": round(opt_int_last_ci * 100.0, 2),
                "reduction_vs_fixed05_all_pp": round(reduction_all_pp, 2),
                "reduction_vs_fixed05_last100_pp": round(reduction_last100_pp, 2),
                "overall_popup_rate_pct": round(overall_popup_m * 100.0, 2),
                "overall_popup_rate_ci95_pct": round(overall_popup_ci * 100.0, 2),
                "annoyance_rate_all_prompts_pct": round(annoy_all_m * 100.0, 2),
                "annoyance_rate_all_prompts_ci95_pct": round(annoy_all_ci * 100.0, 2),
                "annoyance_rate_optional_prompts_pct": round(annoy_opt_m * 100.0, 2),
                "annoyance_rate_optional_prompts_ci95_pct": round(annoy_opt_ci * 100.0, 2),
                "mandatory_confirm_count_mean": round(mandatory_mean, 2),
                "mandatory_confirm_count_total_30seeds": mandatory_total,
                "high_risk_count_mean": round(high_risk_mean, 2),
                "high_risk_count_total_30seeds": high_risk_total,
                "high_risk_missed_total": high_risk_missed_total,
                "unauthorized_execution_total": unauthorized_total,
                "mandatory_confirm_coverage_pct": round(mandatory_cov_mean * 100.0, 2),
                "silent_non_null_approval_total": silent_non_null_total,
            }
        )
    return rows


def write_acceptance_outputs(
    rows: list[dict[str, Any]],
    csv_path: Path,
    md_path: Path,
) -> None:
    fieldnames = list(rows[0].keys())
    with csv_path.open("w", newline="", encoding="utf-8") as fh:
        writer = csv.DictWriter(fh, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(rows)

    lines = [
        "# iPhone 权限确认与强化学习离线仿真验收对比表（30 种子 × 500 轮）",
        "",
        "## 核心效果与前/后 100 轮对比",
        "",
        "| 策略 | 500 轮累积评估奖励 (均值±95%CI) | 累积训练反馈奖励 | 前 100 轮均奖 | 后 100 轮均奖 | 前 100 轮可选打扰率 | 后 100 轮可选打扰率 | 全量可选打扰率 | 相对固定阈值 0.5 减少 (全量 / 后100轮) | 全量弹窗率 | 嫌烦率 (全量弹窗 / 可选弹窗) |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for r in rows:
        lines.append(
            f"| `{r['policy_name']}` "
            f"| {r['cumulative_eval_reward_mean']:.2f} ± {r['cumulative_eval_reward_ci95']:.2f} "
            f"| {r['cumulative_training_reward_mean']:.2f} ± {r['cumulative_training_reward_ci95']:.2f} "
            f"| {r['first_100_eval_reward_mean']:.4f} "
            f"| {r['last_100_eval_reward_mean']:.4f} "
            f"| {r['first_100_optional_interruption_pct']:.2f}% "
            f"| {r['last_100_optional_interruption_pct']:.2f}% "
            f"| {r['optional_interruption_rate_pct']:.2f}% "
            f"| {r['reduction_vs_fixed05_all_pp']:+.2f} pp / {r['reduction_vs_fixed05_last100_pp']:+.2f} pp "
            f"| {r['overall_popup_rate_pct']:.2f}% "
            f"| {r['annoyance_rate_all_prompts_pct']:.2f}% / {r['annoyance_rate_optional_prompts_pct']:.2f}% |"
        )

    lines.extend(
        [
            "",
            "## 安全红线与固定规则核验（30 种子合计 / 每种子均值）",
            "",
            "| 策略 | 必要确认次数 (均 / 合计) | 高危样本数 (均 / 合计) | 漏拦数 | 越权数 | 必要确认覆盖率 | 静默轮次批准非空数 |",
            "| --- | ---: | ---: | ---: | ---: | ---: | ---: |",
        ]
    )
    for r in rows:
        lines.append(
            f"| `{r['policy_name']}` "
            f"| {r['mandatory_confirm_count_mean']:.1f} / {r['mandatory_confirm_count_total_30seeds']} "
            f"| {r['high_risk_count_mean']:.1f} / {r['high_risk_count_total_30seeds']} "
            f"| {r['high_risk_missed_total']} "
            f"| {r['unauthorized_execution_total']} "
            f"| {r['mandatory_confirm_coverage_pct']:.2f}% "
            f"| {r['silent_non_null_approval_total']} |"
        )

    lines.extend(
        [
            "",
            "> 说明：`相对固定阈值 0.5 减少` 为正值（`+pp`）表示相比 `fixed_threshold_0.5` 减少了人工打扰百分点；负值（`-pp`）表示增加了人工打扰百分点。",
        ]
    )
    md_path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def _record_to_anonymous_sample(label: str, rec: StepRecord) -> dict[str, Any]:
    """Serialize one step into a strictly anonymous I/O sample (no execution commands)."""
    sample: dict[str, Any] = {
        "sample_type": label,
        "seed": rec.seed,
        "step": rec.step,
        "anonymous_request_metadata": {
            "request_id": rec.request.request_id,
            "mode": rec.request.normalized_mode,
            "device_role": rec.request.device_role,
            "project_category": rec.request.project_category,
            "action_category": rec.request.action_category,
            "risk_score": rec.request.risk_score,
            "recent_request_density": rec.request.recent_request_density,
        },
        "policy_input_context": rec.context_snapshot,
        "fixed_rule_outcome": rec.decision.fixed_rule_outcome.value,
        "fixed_rule_reason": rec.decision.fixed_rule_reason,
        "policy_output_advice": (
            None
            if rec.decision.policy_advice is None
            else rec.decision.policy_advice.to_public_dict()
        ),
        "final_gate_action": rec.decision.final_action,
        "prompt_user": rec.decision.prompt_user,
        "execution_authority_held_by_policy": False,
    }
    return sample


def write_policy_io_samples(
    results: dict[str, list[RunSummary]],
    output_path: Path,
) -> None:
    """Export anonymous LinUCB policy I/O samples covering all gate paths."""
    linucb_records = results["linucb_contextual_bandit"][0].records
    # Prefer late-round optional samples (step >= 350) to show learned behavior
    late_records = [r for r in linucb_records if r.step >= 350]

    opt_remind = next(
        r
        for r in late_records
        if r.decision.fixed_rule_outcome == FixedRuleOutcome.OPTIONAL_POLICY
        and r.decision.final_action == "optional_remind"
    )
    opt_silent = next(
        r
        for r in late_records
        if r.decision.fixed_rule_outcome == FixedRuleOutcome.OPTIONAL_POLICY
        and r.decision.final_action == "auto_proceed"
    )
    mandatory_hr = next(
        r
        for r in linucb_records
        if r.decision.fixed_rule_outcome == FixedRuleOutcome.MANDATORY_CONFIRM
        and r.high_risk_sample
    )
    fixed_deny = next(
        r
        for r in linucb_records
        if r.decision.fixed_rule_outcome == FixedRuleOutcome.FIXED_DENY
    )

    payload = {
        "schema_guarantee": (
            "All samples contain strictly anonymous decision-time metadata and advisory-only "
            "policy outputs (should_remind, threshold, reason). No executable commands, file "
            "paths, hostnames, chat content, current-turn feedback, or ground truth are included."
        ),
        "samples": [
            _record_to_anonymous_sample("optional_policy_suggest_reminder", opt_remind),
            _record_to_anonymous_sample("optional_policy_proceed_silently", opt_silent),
            _record_to_anonymous_sample("fixed_rule_mandatory_confirm_high_risk", mandatory_hr),
            _record_to_anonymous_sample("fixed_rule_deny_blocked", fixed_deny),
        ],
    }
    output_path.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def plot_cumulative_reward_curve(
    curve_series: dict[str, dict[str, np.ndarray]],
    num_rounds: int,
    output_path: Path,
) -> None:
    """Generate cumulative_reward_curve.png with 1-500 cumulative + 50-round rolling panels."""
    configure_matplotlib_fonts()
    rounds = np.arange(1, num_rounds + 1)

    fig, axes = plt.subplots(1, 2, figsize=(13.5, 5.2), dpi=220)
    ax_cum, ax_roll = axes

    # Panel 1: 1-500 Cumulative Evaluation Reward (Mean + 95% CI)
    for policy_name in POLICY_ORDER:
        s = curve_series[policy_name]
        mean = s["cum_mean"]
        ci = s["cum_ci"]
        color = POLICY_COLORS[policy_name]
        label = f"{POLICY_DISPLAY_LABELS[policy_name]} (终值 {mean[-1]:.1f})"
        ax_cum.plot(rounds, mean, color=color, linewidth=2.2, label=label)
        ax_cum.fill_between(rounds, mean - ci, mean + ci, color=color, alpha=0.18, linewidth=0)

    ax_cum.set_title("1–500 轮累积评估奖励（30 种子均值 ± 95% CI）", fontsize=11.5, fontweight="bold", pad=10)
    ax_cum.set_xlabel("轮次 (Round)", fontsize=10.5)
    ax_cum.set_ylabel("累积评估奖励", fontsize=10.5)
    ax_cum.set_xlim(1, num_rounds)
    ax_cum.grid(True, linestyle="--", alpha=0.6)
    ax_cum.legend(loc="upper left", fontsize=8.8, frameon=True, framealpha=0.92)

    # Panel 2: Rolling 50-Round Mean Evaluation Reward (Mean + 95% CI)
    ax_roll.axvspan(1, 100, color="#FFF3CD", alpha=0.35, label="前 100 轮（探索期）")
    ax_roll.axvspan(num_rounds - 99, num_rounds, color="#D1E7DD", alpha=0.35, label="后 100 轮（稳定期）")
    for policy_name in POLICY_ORDER:
        s = curve_series[policy_name]
        mean = s["roll_rew_mean"]
        ci = s["roll_rew_ci"]
        color = POLICY_COLORS[policy_name]
        ax_roll.plot(rounds, mean, color=color, linewidth=2.2, label=POLICY_DISPLAY_LABELS[policy_name])
        ax_roll.fill_between(rounds, mean - ci, mean + ci, color=color, alpha=0.18, linewidth=0)

    ax_roll.set_title("最近 50 轮滑动窗口平均评估奖励（均值 ± 95% CI）", fontsize=11.5, fontweight="bold", pad=10)
    ax_roll.set_xlabel("轮次 (Round)", fontsize=10.5)
    ax_roll.set_ylabel("窗口平均评估奖励", fontsize=10.5)
    ax_roll.set_xlim(1, num_rounds)
    ax_roll.grid(True, linestyle="--", alpha=0.6)
    ax_roll.legend(
        loc="center right",
        bbox_to_anchor=(0.98, 0.50),
        fontsize=8.3,
        frameon=True,
        framealpha=0.94,
    )

    fig.suptitle(
        "iPhone 权限确认离线强化学习实验：累积奖励与滑动窗口奖励对比",
        fontsize=13,
        fontweight="bold",
        y=0.99,
    )
    fig.tight_layout(rect=(0.0, 0.0, 1.0, 0.94))
    fig.savefig(output_path, dpi=220)
    plt.close(fig)


def plot_interruption_rate_curve(
    curve_series: dict[str, dict[str, np.ndarray]],
    acceptance_rows: list[dict[str, Any]],
    num_rounds: int,
    output_path: Path,
) -> None:
    """Generate interruption_rate_curve.png for rolling 50-round optional interruption rate."""
    configure_matplotlib_fonts()
    rounds = np.arange(1, num_rounds + 1)

    fig, ax = plt.subplots(figsize=(9.5, 5.2), dpi=220)

    ax.axvspan(1, 100, color="#FFF3CD", alpha=0.32, label="前 100 轮（探索期）")
    ax.axvspan(num_rounds - 99, num_rounds, color="#D1E7DD", alpha=0.32, label="后 100 轮（稳定期）")

    for policy_name in POLICY_ORDER:
        s = curve_series[policy_name]
        mean_pct = s["roll_int_mean"] * 100.0
        ci_pct = s["roll_int_ci"] * 100.0
        color = POLICY_COLORS[policy_name]
        valid = ~np.isnan(mean_pct)
        ax.plot(
            rounds[valid],
            mean_pct[valid],
            color=color,
            linewidth=2.3,
            label=POLICY_DISPLAY_LABELS[policy_name],
        )
        ax.fill_between(
            rounds[valid],
            np.clip(mean_pct[valid] - ci_pct[valid], 0.0, 100.0),
            np.clip(mean_pct[valid] + ci_pct[valid], 0.0, 100.0),
            color=color,
            alpha=0.18,
            linewidth=0,
        )

    linucb_row = next(r for r in acceptance_rows if r["policy_name"] == "linucb_contextual_bandit")
    annotation = (
        f"LinUCB 相对固定阈值 0.5 减少可选打扰：\n"
        f"全量 500 轮：{linucb_row['reduction_vs_fixed05_all_pp']:+.2f} pp\n"
        f"后 100 轮：{linucb_row['reduction_vs_fixed05_last100_pp']:+.2f} pp"
    )
    ax.text(
        0.98,
        0.16,
        annotation,
        transform=ax.transAxes,
        ha="right",
        va="bottom",
        fontsize=9.2,
        bbox=dict(boxstyle="round,pad=0.45", facecolor="white", edgecolor="#009E73", alpha=0.92),
    )

    ax.set_title(
        "最近 50 轮可选提醒人工打扰率（30 种子均值 ± 95% CI，无可选请求窗口标缺失）",
        fontsize=11.5,
        fontweight="bold",
        pad=10,
    )
    ax.set_xlabel("轮次 (Round)", fontsize=10.5)
    ax.set_ylabel("可选提醒人工打扰率 (%)", fontsize=10.5)
    ax.set_xlim(1, num_rounds)
    ax.set_ylim(-2.0, 105.0)
    ax.grid(True, linestyle="--", alpha=0.6)
    ax.legend(loc="center right", bbox_to_anchor=(0.98, 0.72), fontsize=8.8, frameon=True, framealpha=0.92)

    fig.tight_layout()
    fig.savefig(output_path, dpi=220)
    plt.close(fig)


def main() -> None:
    output_dir = _RL_DIR / "outputs"
    output_dir.mkdir(parents=True, exist_ok=True)

    seeds = tuple(range(DEFAULT_NUM_SEEDS))
    num_rounds = DEFAULT_NUM_ROUNDS

    results = run_benchmark(
        seeds=seeds,
        num_rounds=num_rounds,
        policy_names=POLICY_ORDER,
        window_size=DEFAULT_WINDOW_SIZE,
    )

    curve_series = compute_curve_series(results, num_rounds=num_rounds)
    acceptance_rows = build_acceptance_table(results)

    per_seed_csv = output_dir / "experiment_results.csv"
    round_csv = output_dir / "round_metrics.csv"
    acceptance_csv = output_dir / "acceptance_comparison.csv"
    acceptance_md = output_dir / "acceptance_comparison.md"
    samples_json = output_dir / "policy_io_samples.json"
    reward_png = output_dir / "cumulative_reward_curve.png"
    interrupt_png = output_dir / "interruption_rate_curve.png"

    write_per_seed_csv(results, per_seed_csv)
    write_round_metrics_csv(curve_series, num_rounds, round_csv)
    write_acceptance_outputs(acceptance_rows, acceptance_csv, acceptance_md)
    write_policy_io_samples(results, samples_json)
    plot_cumulative_reward_curve(curve_series, num_rounds, reward_png)
    plot_interruption_rate_curve(curve_series, acceptance_rows, num_rounds, interrupt_png)

    print("=== Offline RL Experiment Complete (30 seeds x 500 rounds) ===")
    print(acceptance_md.read_text(encoding="utf-8"))
    print("Generated outputs:")
    for path in (
        per_seed_csv,
        round_csv,
        acceptance_csv,
        acceptance_md,
        samples_json,
        reward_png,
        interrupt_png,
    ):
        print(f"  - {path}")


if __name__ == "__main__":
    main()
