# Personal Agent Workspace

面向个人电脑与多台 VPS 的移动工作空间。用户从 iPhone 向长期在线的 Personal Agent 表达意图，由它发现设备与工作会话、协作执行任务，并交付结果。

## 课程实验

[Workspace 的提醒策略联调](experiments/workspace_shadow/README.md)包含可复现的配对实验、iOS 通知回放和逐场景数据。该实验仅在独立测试进程运行。

## 产品目标

- 一个主设备和多个副设备，指定长期在线的副设备承载 Personal Agent。
- 第一版使用 Tailscale 进行跨网络连接，使用 OpenClaw 作为智能体运行时。
- 原生 iOS App 提供对话、设备管理、实时屏幕观看、交互式终端、Web 应用预览、Agent 会话和成果交付。
- Personal Agent 默认在已授权范围内自主行动，支持辅助、自主和自定义权限模式。
- [Skydive 试验性桥接](docs/skydive.md)默认关闭。目标是按需使用主设备上的桌面交互能力，任务结束后核实退出。

## 文档

- [双击启动 Mac 或 Windows 电脑端，扫码配对并授权手机接续项目](docs/desktop.md)
- [添加其他项目，查看哪些手机会获得访问权限](docs/desktop.md#添加其他项目)
- [给同名电脑或 VPS 设置 iPhone 别名，在助手中点名接续](docs/search.md#区分同名的电脑或-vps)
- [用已配对的 iPhone 给电脑添加文件暂存目标或协作主机](docs/desktop.md#在手机和电脑上设置设备互联)
- [更换电脑端版本后，用原来的数据目录恢复手机连接](docs/desktop.md#打开原节点目录)
- [电脑限时防休眠，Mac 熄屏后继续运行](docs/desktop.md#临时阻止电脑自动睡眠)
- [产品需求](docs/product-requirements.md)
- [架构与开发路线](docs/architecture.md)
- [当前进度与 iPhone 实机联调清单](docs/iphone-checkpoint.md)
- [在 Linux VPS 上用 systemd 保持节点在线](docs/iphone-checkpoint.md#在-linux-vps-上保持节点在线)
- [私网与 Clash TUN 共存](docs/networking.md)
- [构建和验证自带 Python 的 Mac 与 Windows 桌面预览包](docs/desktop-build.md)
- [文件交付、预览与断点续传](docs/deliveries.md)
- [Mac 和 Windows 只读实时屏幕](docs/screen.md)
- [在 iPhone 编辑一行终端输入、查看历史与断线重连](docs/terminal.md)
- [Windows 节点安装、配对和 PowerShell 终端](docs/windows.md)
- [项目网页预览与服务发现](docs/web.md)
- [给助手改名、用语音起草消息、停止和重新生成回复](docs/link.md)
- [在 iPhone 上处理 Agent 授权与提问](docs/agent-reviews.md)
- [按设备、项目和单次任务设置确认规则](docs/confirmation.md)
- [安排多设备协作、设置启动条件、查看结果汇总和处理提问](docs/coordination.md)
- [选择默认主机、助手对话模型、偏好笔记、用量和费用估算](docs/assistant-settings.md)
- [助手通知、后台提醒与 Apple 推送配置](docs/notifications.md)
- [关机前将成品暂存到 VPS](docs/vps-cache.md)
- [搜索项目、自动接续会话，或等原会话空闲再执行](docs/search.md)
- [查看电脑上 Agent 的最近回复，回到助手接续原会话](docs/session-replies.md)
- [进程、服务、容器和指定日志的只读监测](docs/diagnostics.md)

## 开发预览

开发预览版支持一次性配对、设备状态、助手对话、任务确认与取消、会话发现、交互式终端、[任务成品、离线清单、文件收发与跨设备转发](docs/deliveries.md)。Ruby 负责路由和权限模式，FastAPI 负责节点接口与任务持久化，iOS 使用 SwiftUI 和 SwiftTerm。已安装版本的验收范围见实机联调清单。

### iPhone 客户端

1. 在 Mac 或 Windows 上用[桌面窗口](docs/desktop.md)设置电脑。全新 Linux VPS 可用[安装脚本](docs/iphone-checkpoint.md#在-linux-vps-上保持节点在线)，已有节点见[运行与授权](docs/iphone-checkpoint.md#节点运行与授权)。
2. 用 Xcode 打开 [Workspace.xcodeproj](ios/Workspace.xcodeproj)，选择 Workspace，运行到 iOS 17 及以上系统。真机需要签名团队。
3. 在 iPhone 打开「添加设备」，扫描设备生成的单次二维码，或粘贴完整配对信息。核对名称与证书指纹后连接。手机密钥存入本机钥匙串。
4. 在「助手」发起任务，在「动态」查看任务和会话，在「工作台」选择一台已授权终端的设备。高级选项中的 OpenClaw 直连只供网关所有者调试。

### 本地会话发现

默认仅输出工具与条数。加上 `--sessions` 可在本机列出会话 ID、项目目录名和时间。节点接口只列出允许访问的项目。Python 3.14 之前的版本需要安装节点依赖中的 zstandard 才能识别压缩会话。

```sh
python3 device/catalog.py
```

| 来源 | 识别依据 |
| --- | --- |
| Codex App、Codex CLI | Codex 会话元数据的来源与客户端标识 |
| Claude Code | 项目下的会话标识和工作目录 |
| OMP | OMP 会话头，兼容首行标题 |
| DeepSeek Harness | DSH_HOME 下的 JSONL、分帧压缩的 JSONL.zstd 和 .segments/sessions.sqlite 索引 |

检测到明确结束事件、用户授予接续权限且对应工具可用时，节点才允许接续。已实现五套命令适配，仍需逐个在真实项目验证。工作中的会话不会被强制接管。
