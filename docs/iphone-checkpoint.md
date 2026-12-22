# iPhone 开发预览与联调清单

## 当前进度

| 范围 | 已验证 | 仍需验证 |
| --- | --- | --- |
| 配对 | Swift 客户端校验证书、一次性配对、钥匙串恢复身份、撤销 | iPhone 相机扫码，蜂窝网络与 Wi-Fi 切换 |
| 对话 | iOS 模拟器连接真实 VPS 上的 OpenClaw 工作助手，确认、取消、断开后取回结果、重复提交去重 | 真机切换前后台、长时间离线 |
| 终端 | SwiftTerm 输入与回显，Mac 和 Ubuntu 的 PTY，中文输入、调整尺寸、Ctrl+C、tmux 重连、历史输出 | 真机软键盘、横竖屏、弱网重连 |
| 会话 | 五种工具的格式样本，授权目录过滤，真实 Codex App 元数据，忙碌和歧义处理 | 逐个在专用测试项目完成真实会话接续，尤其核对桌面端同步 |
| 构建 | 开发签名、安装和启动已在 iPhone 15 上通过，0.1.0 (1) 已通过地址、钥匙串和终端尺寸三项真机检查 | 真机网络、界面和长期运行验收 |

首轮模拟器直连检查使用 Tailscale。后续完整对话和终端测试在独立的回环测试节点上完成，跨网段通过受信任的 SSH 通道转发。测试结束后关闭临时节点和转发，不依赖工作电脑接管系统 VPN。

## 下一次先验证 iPhone 与 VPS

1. 在 Xcode 打开 [Workspace.xcodeproj](../ios/Workspace.xcodeproj)，选择 Workspace 和已连接的 iPhone，在 Signing & Capabilities 中选择自己的开发团队。部署目标为 iOS 17 或更新版本。
2. 让 iPhone 和 VPS 连接同一个 tailnet。先保持工作电脑的 VPN 和 DNS 现状，手机到 VPS 的测试不依赖工作电脑加入 tailnet。
3. 在 VPS 的项目根目录，使用部署时的 Python 环境，在私密终端运行 `python -m device invite --grants chat,sessions,terminal`。配对码单次有效，5 分钟后失效。不要将配对码、令牌或密钥贴进 Issue、聊天记录或截屏。
4. 在 iPhone 点「添加第一台设备」，核对设备名、地址、证书指纹及权限后配对。终端和会话接续可使用系统账号执行命令，旧版配对码会提示先在电脑上核实。确认「设备」展示主机状态、内存、磁盘和授权能力。
5. 在「助手」要求回复一句指定文字。使用辅助模式再试一次，确认批准前任务不会执行。切换网络后回到「动态」，确认能看到同一任务和结果，且没有重复执行。
6. 在「工作台」新建终端，运行下面两行。退回列表再连接同一终端，重新打印变量。新建第二个会话确认环境独立。用 `sleep 15` 和 Ctrl+C 验证中断，最后只结束测试会话。
7. 用测试配对检查撤销。确认已撤销的身份无法获取设备状态，再生成新的配对码供后续使用。

```sh
export WORKSPACE_TEST='你好，工作台'
printf '%s\n' "$WORKSPACE_TEST"
```

## 节点运行与授权

新节点需 Python 3.11 或更高版本、Ruby 和 Tailscale。交互终端另外需要 tmux。以下命令在项目根目录执行。已初始化的节点不需要再次初始化。

```sh
python3 -m venv .venv
. .venv/bin/activate
python -m pip install -r device/requirements.txt
python -m device init --role host --name workspace-host --gateway "$HOME/.openclaw/openclaw.json" --terminal
python -m device serve
```

主机使用本机回环地址上的 [OpenClaw Chat Completions](https://docs.openclaw.ai/gateway/openai-http-api)，启用令牌认证。配置中保留原来的主助手，另设名为 `paw` 的助手，使用 `minimal` 权限并禁止网关维护。设备端从本机配置读取网关令牌，普通手机配对无需获取此令牌。已验证的 OpenClaw 版本为 2026.12.17，其智能体配置片段如下。合并时保留原有模型、账号和其他助手设置。

```json
{
  "agents": {
    "ownership": "explicit",
    "entries": {
      "main": {},
      "paw": {
        "name": "Workspace",
        "tools": {
          "profile": "minimal",
          "deny": ["gateway", "session_status"]
        }
      }
    }
  }
}
```

- 主工作电脑使用 `--role primary`，其他执行节点使用 `--role secondary`。通过可重复的 `--project` 指定工作目录。只有明确启用 `--resume` 并授予 `sessions,resume` 才可尝试接续。项目目录用于筛选会话和指定起始位置，无法限制工具进程的系统权限。
- `--terminal` 允许签发完整系统用户权限的交互式终端授权。仅用于可信设备。取消助手任务不会自动撤销已执行的操作，也不保证第三方服务会立即停止。中断后先核对远端状态。
- `python -m device clients` 列出配对，`python -m device revoke CLIENT_ID` 撤销指定身份。测试节点用 `--loopback` 仅监听本机。无需修改防火墙或开放公网端口。
- 如果已有 Clash TUN 或其他系统 VPN，请先阅读[共存与连接检查](networking.md)。

## 复现检查

```sh
python -m unittest discover -s device -v
ruby core/test_planner.rb
xcodebuild -project ios/Workspace.xcodeproj -scheme Workspace \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

Xcode 工程已提交，改动工程定义后可用 `xcodegen generate --spec ios/project.yml` 重新生成。可选联调测试从应用沙盒的 Library/Caches 读取单次邀请，消费后立刻移除。模拟器测试只接受回环地址，主机与终端的真机测试只接受 Tailscale IPv4 地址。未提供邀请时会跳过对应测试，跳过不计入联调通过。

| 测试文件名 | 临时节点及授权 |
| --- | --- |
| WorkspacePairTest.json | 回环测试节点，sessions |
| WorkspaceGrantsTest.json | 另一份回环邀请，sessions。模拟器验证权限不符时拒绝并撤销 |
| WorkspaceHostTest.json | 测试主机，chat 和 sessions，会发生一次模型请求 |
| WorkspaceMacPTY.json、WorkspaceRenderPTY.json | 两份独立的 Mac 终端邀请，terminal |
| WorkspaceLinuxPTY.json | Linux 测试节点，terminal |

单独选择 WorkspaceUI 方案运行界面检查。它会切换四个标签页、打开并关闭个人设置、输入无效配对信息并确认错误提示。测试不打开相机、不更改权限，也不需要配对密钥。

## 后续开发

优先完成跨网实机测试和 Mac 上无系统 VPN 冲突的连接方式。然后验证五种工具的真实接续，开发只读实时屏幕、成果传输与预览、Web 预览、按需 Skydive 退出核验和 Windows 节点。上述能力目前均未完成真实设备验收。
