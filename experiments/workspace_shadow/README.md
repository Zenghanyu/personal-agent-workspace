# Workspace 应该什么时候打扰人？

课程实验把 Workspace 的任务结果与审批请求接到 LinUCB。实验通过真实应用的接口读取状态，在单独的测试程序里记录建议。手机权限、任务执行和推送策略均保持原样。原应用启动时不会导入这个模块。

## 可复现的实验

在仓库根目录执行。验证环境为 macOS、Python 3.13、NumPy 2.5.5、Ruby 和 Xcode。离线算法沿用原 `rl/` 目录。安装 Python 依赖需联网，联调过程使用本地临时数据库和进程内的 FastAPI TestClient，无需部署节点、用户凭证或模型服务。

```sh
python3.13 -m venv .venv
. .venv/bin/activate
python -m pip install -r device/requirements.txt -r rl/requirements.txt
lab=$(mktemp -d)
python -m experiments.workspace_shadow.run --out "$lab/paired.json"
python -m experiments.workspace_shadow.analyze --out "$lab"
python -m pytest -q experiments/workspace_shadow rl/test_rl.py device/test_tasks.py device/test_reviews.py
```

安装了 Xcode 和 iOS 模拟器时可再运行一次 Swift 通知验证。脚本只创建和删除自己的临时模拟器，首次解析 Swift 依赖可能需要联网。默认机型 iPhone 17 Pro，运行时 iOS 27.0。可通过 LAB_DEVICE、LAB_RUNTIME 指定本机已安装的模拟器标识。

```sh
bash experiments/workspace_shadow/replay_ios.sh "$lab/paired.json"
```

## 在哪一步接入

1. `run.py` 的对照轮和旁路轮分别创建临时 Workspace 节点、配对客户端与一条示例 OMP 会话。两轮都通过 FastAPI 和 Ruby 规划器运行任务，经过真实 SQLite 存储、事件游标、请求绑定与一次性回执。外部模型、工具和手机用户由脚本代替，所有磁盘写入发生在临时目录。
2. 一次未授权请求收到 HTTP 403。测试端发起 8 个对话和 8 个会话接续。第一次接续时，脚本依次选择 Markdown、允许新建草稿、拒绝覆盖。每条答复再次提交均返回 HTTP 409。脚本还逐个重发相同任务编号，核对每个任务只产生一条完成事件。
3. 旁路轮在收到拒绝、待答请求、已完成结果时，分别取自 `/api/tasks`、`/api/reviews` 和 `/api/events`。仅将事件类型、任务类型、模式及受控实验条件传入 `observer.py`。权限事件在回复前就经过规则，只有已完成的低风险测试任务进入策略。未知、失败和中断事件超出研究范围。模型故障只使实验记录失败。
4. 固定规则先行。算法看不到正文、路径、编号、授权令牌或当前轮答案。匿名上下文只含模式、设备角色、项目类别、动作类别、风险、密度和两个历史比例。实验统一假设主工作站、文档项目，密度为此前观测数除以 10 后截断到 1，历史比例先验为 0.5 和 0.25。风险值 0.25、0.45、0.55、0.75 与两种模式、两类任务全组合，分数是测试输入。模型仅在合成种子 60 的 500 轮上预训练，策略种子 600303。调用时冻结权重，结果没有真实用户偏好标签。
5. `NoticeTests.testWorkspaceShadowReplay` 在 iOS 模拟器中把两轮的脱敏轨迹还原成通知快照，调用实际 NoticeLedger。它验证结果提醒开关、重复快照和待答请求。此项测试不调度系统推送，也不测手机的实际打扰率。

## 怎样读数据

| 问题 | 证据 | 结论 |
|---|---|---|
| 接入是否改变了执行？ | [两轮观测](results/paired.json) | 每轮 20 条观测。1 条拒绝和 3 条需本人决定的请求均不调用算法。16 个任务各完成一次，只留下第一版草稿。 |
| 两种策略建议有何差异？ | [四档得分](results/arm_scores.csv)及 paired.json 的 rows | 固定阈值 0.5 建议 8 次，LinUCB 建议 11 次。第 9、11、12 条有分歧。固定阈值仅作为实验对照。 |
| 这个方向是否稳定？ | [训练样本敏感性](results/profiles.csv) | 固定上述 16 个输入，用种子 60 至 89 分别训练后重放。12 次较少、1 次相同、17 次较多。没有 30 位真实用户参加。 |
| 离线模拟中差异来自哪里？ | [分场景统计](results/by_action.csv) | 独立实验按种子 0 至 29 各运行 500 轮。10,545 个可选样本中净少 519 次。读日志少提醒 178 次，也多漏 7 次。 |

第 9 条观测是一项对话的完成消息。给定风险 0.45，固定门槛 0.5 建议静音。模型为 0.2 档算出 0.41769 的估计收益和 0.26368 的探索加成，总分 0.68136 居首。0.45 达到所选门槛，故建议提醒。表中 16 条结果各有 4 行，可逐条核对。

同一批准能否重放由 Workspace 决定。模型输出只供观察。模拟器中的任务结果通知开启时，两轮都产生 16 条结果和 3 条请求，关闭时均只剩 3 条请求。以上数据不能推断真实用户获益。
