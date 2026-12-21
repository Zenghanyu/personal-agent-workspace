# Personal Agent Workspace

面向个人电脑与多台 VPS 的移动工作空间。用户从 iPhone 向长期在线的 Personal Agent 表达意图，由它发现设备与工作会话、协作执行任务，并交付结果。

## 产品核心

- 一个主设备和多个副设备，指定长期在线的副设备承载 Personal Agent。
- 第一版使用 Tailscale 进行跨网络连接，使用 OpenClaw 作为智能体运行时。
- 原生 iOS App 提供对话、设备管理、实时屏幕观看、交互式终端、Web 应用预览、Agent 会话和成果交付。
- Personal Agent 默认在已授权范围内自主行动，支持辅助、自主和自定义权限模式。
- 支持按需调度主设备上的 Skydive，任务结束后必须停止并退出。

## 文档

- [产品需求](docs/product-requirements.md)
- [架构与开发路线](docs/architecture.md)

## 开发预览

当前版本包含 SwiftUI 对话客户端与独立的设备会话索引工具。首次连接面向自托管网关的所有者。设备配对、手机端会话接管、远程终端、屏幕和成果传输仍在开发计划中。

### iPhone 客户端

1. 在自己的 OpenClaw Gateway 启用 [Chat Completions](https://docs.openclaw.ai/gateway/openai-http-api) 和令牌认证，使用 [Tailscale Serve](https://docs.openclaw.ai/gateway/tailscale) 提供私网 HTTPS 入口。
2. 用 Xcode 打开 [Workspace.xcodeproj](ios/Workspace.xcodeproj)，选择 iOS 17 或更高版本的模拟器运行。真机需在 Xcode 选择签名团队。修改工程定义后可用 `xcodegen generate --spec ios/project.yml` 重新生成。
3. 在「连接网关」填写 HTTPS 根地址和 OpenClaw 的网关令牌。该令牌拥有网关所有者权限，验证通过后由本机钥匙串保管。仅在本机调试时支持 127.0.0.1 的 HTTP 隧道。
4. 对话使用当前线程标识保持服务端上下文。新对话会切换标识。客户端重启后只保留连接地址和线程标识，消息列表暂存于内存。

### 本地会话发现

在需要检查的设备运行 Python 3.9+。默认仅输出工具与条数。加上 `--sessions` 可在本机列出会话 ID、项目目录名和时间。该工具独立运行，索引留在本机。

```sh
python3 device/catalog.py
python3 -B -m unittest discover -s device -v
```

| 来源 | 识别依据 |
| --- | --- |
| Codex App、Codex CLI | Codex 会话元数据的来源与客户端标识 |
| Claude Code | 项目下的会话标识和工作目录 |
| OMP | OMP 会话头，兼容首行标题 |
| DeepSeek Harness | DSH_HOME 下的 JSONL 和 .segments/sessions.sqlite 索引 |

发现历史记录只代表存在本地会话。运行状态、写入授权和能否恢复原线程仍需由各工具的适配器确认。
