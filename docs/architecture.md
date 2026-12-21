# 架构与开发路线

## 系统拓扑

```mermaid
graph TD
    iPhone[iPhone App] <-->|Tailscale / authenticated API| host[Personal Agent Host · VPS]
    host --> claw[OpenClaw Runtime]
    host --> workspace[项目 / 任务 / 成果索引]
    host <-->|Tailscale| main[主设备客户端]
    host <-->|Tailscale| workers[其他副设备客户端]
    main --> sessions[Codex / Claude Code / PTY]
    main --> sky[Skydive Bridge]
    workers --> jobs[终端 / Agent / 文件 / 服务]
    iPhone <-. 实时屏幕 / 文件 / Web 直连 .-> main
    iPhone <-. 终端 / 文件 / Web 直连 .-> workers
```

## 组件与技术选择

| 组件 | 职责及初期选型 |
| --- | --- |
| iOS App | SwiftUI；对话、任务与设备状态、远程终端、屏幕与 Web 预览、文件交付 |
| Personal Agent Host | 用户指定 VPS，运行 OpenClaw；支持模型 API 和长期记忆 |
| Gateway adapter | 通过 OpenClaw 的受支持 Gateway API 接入消息、会话、事件与节点；后续按需增加 Hermes 等适配器 |
| Device client | 设备发现、心跳、能力上报、执行；优先复用 OpenClaw 节点能力，针对缺失部分扩展 |
| Terminal | Unix PTY、Windows ConPTY；按终端会话管理输入、输出、尺寸和重连 |
| Screen | macOS ScreenCaptureKit、Windows 原生屏幕捕获；进行按需观看及编码传输验证 |
| Skydive bridge | 主电脑本地按需 GUI 协作与退出验证 |
| Artifacts | 成果清单、文件哈希、直传及可选 VPS 缓存、断线恢复 |
| Network | Tailscale；应用层仍执行身份认证与设备/会话权限控制 |

## 核心事件与会话

设备上线/离线、Agent 启动或等待输入、任务进度/完成/失败，以及成果就绪均可成为事件。运行时按授权更新设备、项目、任务和会话状态，选择下一步动作并报告结果。手机连接恢复后以服务端与设备状态为准重新同步。

按会话管理执行权限与输入冲突；已运行的外部 Codex/Claude Code 等会话优先使用受支持的会话目录和接续接口。不能安全接续时保留状态并提供适当的继续工作路径。

## 开发阶段（初步建议）

1. 验证 Tailscale 下 iPhone、VPS、主电脑三端连通；部署 OpenClaw 并测试节点配对及 Gateway 认证。
2. 实现原生 iOS 的 Personal Agent 对话、设备列表、事件和任务流；验证已有会话发现及接续。
3. 实现交互式终端与恢复连接；实现主电脑实时屏幕观看和 Web 应用预览。
4. 实现项目、文件与成果交付，包含离线状态、VPS 缓存、预览、下载及分享。
5. 扩展主动任务调度、三种自主权限模式、通知、自动化、长期记忆管理；验证 Skydive 的按需调用及退出。
6. 完善 Windows / Linux 节点支持、安装配对体验、资源与服务管理，以及商业发布所需的可靠性。

## 官方参考

- [OpenClaw Gateway 外部 App 接入](https://docs.openclaw.ai/gateway/external-apps)
- [OpenClaw 节点会话目录](https://docs.openclaw.ai/nodes/session-catalogs)
- [OpenClaw 与 Tailscale](https://docs.openclaw.ai/gateway/tailscale)
- [Skydive 使用说明](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows)
