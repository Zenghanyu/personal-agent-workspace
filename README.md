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

## 当前状态

产品需求已初步确认。仓库处于设计阶段，运行时集成、客户端及端到端验收仍待实现。
