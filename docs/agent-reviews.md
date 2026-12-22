# iPhone 上的授权与提问

在「助手」顶部或「动态 → 待处理」查看哪台设备上的哪个项目正在等你。先核对设备、项目、工具和具体操作。只批准这一次，或选择拒绝。单选、多选和文字问题只有在每一项都回答后才可以发送。手机前台每隔约三秒刷新一次请求，网络延迟会增加等待时间。

- 辅助模式下的「任务开始前确认」决定是否启动这项任务。任务开始后，工具仍然可以再要求批准某个操作。自主模式也保留这层人工判断。
- 手机接续的任务向发起配对单独提问，需要该设备原有的 `sessions,resume`。正在使用的外部会话只读，Workspace 不发送模拟键盘按键。
- 电脑直接启动的 Agent 可以通过本地回调单独接入。它需要管理员指定一个拥有 `review` 权限的配对。仅开启「发现会话」的设备无法看到这些请求。
- 请求默认等待五分钟。任务取消、超过时限、配对撤销或回调退出后，旧页面不再有权批准。超时不会自动同意。回调不支持的内容交回原工具。手机接续的工具对不支持的权限请求默认拒绝。
- 「等待电脑读取」表示服务器收到决定，「已允许本次请求」表示本地适配器已取走决定。实际操作是否成功应以任务状态为准。设备保留最近 30 天的处理元数据，读取或失效后清空请求和回答字段。任务结果与工具自己的会话记录另行保存。

## 交互边界

| 工具 | Workspace 发起的接续 | 独立运行的电脑会话 |
| --- | --- | --- |
| Codex App、Codex CLI | 通过本地 [App Server](https://learn.chatgpt.com/docs/app-server) 打开原线程，处理单次命令、文件变更和结构化提问 | [PermissionRequest 回调](https://learn.chatgpt.com/docs/hooks) 仅处理工具实际发出的授权事件。已在桌面显示的问题不能靠读取日志接管 |
| Claude Code | 结构化控制消息和 AskUserQuestion | [PermissionRequest 及 PreToolUse](https://code.claude.com/docs/en/hooks) 中的 AskUserQuestion |
| OMP | RPC 确认、单次工具批准、选项、文本和结构化问答 | 独立交互窗口需要在原终端处理 |
| DeepSeek Harness | ACP 恢复原会话，按工具调用 ID 对应单次允许和拒绝 | 独立窗口需要在原工具处理 |

权限范围覆盖整轮或后续会话时，不能用单次按钮代为授予。密码类问题、原始 HTML 表单、过长或缺少具体内容的操作不转交手机。请勿在回答中填写账号口令或令牌。内容过滤仅用于减少误传，不能识别所有敏感数据。使用可信电脑和手机。

## 自测

`python -m unittest discover -s device -v` 使用无凭据的临时项目验证五个来源、会话状态、等候中的撤权、重复回答、超时和任务取消。实机或模拟器联调时不得给真实项目发送测试批准。

模拟器可额外运行 `WorkspaceTests/ReviewTests`。对一个专用回环节点配置示例项目并启动服务，随后运行下面的脚本，再在 Xcode 启动测试。脚本只创建合成请求，不执行卡片上的命令。

```sh
CACHE="$(xcrun simctl get_app_container booted app.personalagent.workspace data)/Library/Caches"
python -m checks.review_fixture --home /path/to/test-node --cache "$CACHE"
```

隔离联调参考版本为 Codex CLI 0.174.0、Claude Code 2.1.326、OMP 19.4.0 和 DeepSeek Harness 0.3.0-rc.4。测试使用真实本地进程和回环模型响应，验证续写、问题回传或拒绝。Codex App 的验收只覆盖应用服务器协议，桌面窗口自身的实时更新另需确认。
