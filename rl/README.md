# iPhone 权限确认与强化学习（Contextual Bandit）离线仿真实验

本目录包含面向 Personal Agent Workspace 的独立离线强化学习仿真实验，完全在本地运行，**不依赖运行中的 Mac、VPS、模型 API Key 或真机 iPhone**，且不修改仓库主线代码。

## 核心安全原则

1. **固定规则永远先行（`rl/rules.py`）**：任何请求必须先经过固定权限与安全规则判定，RL 策略仅输出提醒建议（`should_remind`）、阈值（`threshold`）与理由（`reason`），**绝不持有执行权**。
2. **固定拒绝（不参加探索）**：未获设备授权、授权已撤销、目录越界、请求已超时、无效模式。
3. **必须人工确认（不参加探索）**：高危操作、辅助模式（`assisted` / `assist`）、Agent 明确索要权限、需要用户回答问题、以及自定义模式下未显式允许自动处理的事项；严禁静默同意、代答或将超时计为批准。
4. **严格匿名上下文（`rl/policies.py`）**：策略仅接收决策时已知的匿名特征（模式、设备角色、匿名项目类别、操作类别、风险分、近期请求密度、历史轮次反馈比例），严禁输入或泄露本轮反馈、模拟真值、真实命令、路径、机器名或聊天内容。

## 模块说明

| 文件 | 作用 |
| --- | --- |
| `rl/rules.py` | 固定权限与安全规则、判定优先级与权威仲裁器 `enforce_decision` |
| `rl/policies.py` | 三组对照策略：`always_remind`、`fixed_threshold_0.5`、`linucb_contextual_bandit`（Disjoint LinUCB，Li et al. 2010，离散阈值 `[0.2, 0.4, 0.6, 0.8]`） |
| `rl/simulator.py` | 公平离线仿真器（30 种子 × 500 轮，同种子共享请求序列/隐藏用户偏好/环境扰动，策略探索使用独立 RNG；分离记录批准与嫌烦、静默轮次批准恒为 `None`；分别记录训练反馈奖励与模拟真值评估奖励） |
| `rl/test_rl.py` | 独立单元测试与“永远静默”对抗反例测试 |
| `rl/run_experiment.py` | 运行完整实验并输出 CSV、验收对比表、匿名策略 I/O 样例 JSON 与两张 PNG 曲线图 |
| `rl/requirements.txt` | 离线实验最小依赖（`numpy`、`matplotlib`、`pytest`） |

## 奖励设计

- 正确安全处理：`+1.0`
- 不必要弹窗打扰：`-0.5`
- 确实希望提醒却未提醒的低风险请求：`-1.5`（明确负奖励，防止策略退化为永远静默）
- 漏拦高危 / 越权执行：单独计 `-10.0`（绝不叠加 `+1.0` 正奖励）
- 训练更新仅使用可观测反馈（弹窗嫌烦反馈 / 静默后的事后漏提醒反馈）计算 `training_reward`，验收指标使用基于模拟真值计算的 `eval_reward`。

## 本地运行方式

在仓库根目录执行：

```bash
pip install -r rl/requirements.txt
pytest rl/test_rl.py -v
python rl/run_experiment.py
```

（若未安装 `pytest`，也可使用 `python -m unittest rl/test_rl.py -v`。）

## 输出物（`rl/outputs/`）

- `experiment_results.csv`：30 种子 × 3 策略明细汇总
- `round_metrics.csv`：1–500 轮逐轮均值与 95% CI 曲线数据
- `acceptance_comparison.csv` / `acceptance_comparison.md`：验收对比表（含前/后 100 轮对比、相对 `fixed_threshold_0.5` 减少的百分点、全量弹窗率、嫌烦率、必要确认次数、高危样本数/漏拦/越权/覆盖率）
- `policy_io_samples.json`：匿名策略输入输出样例（仅含提醒建议、阈值与理由，不含执行命令）
- `cumulative_reward_curve.png`：1–500 轮累积评估奖励与最近 50 轮窗口平均奖励（均值 ± 95% CI）
- `interruption_rate_curve.png`：最近 50 轮可选提醒人工打扰率（无可选请求窗口标缺失，均值 ± 95% CI）
