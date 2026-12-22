# iPhone 开发预览与联调清单

## 当前进度

第 13 版加入[单步自动化、等待前置计划成功和等待指定会话空闲](coordination.md)。iPhone 无签名 Release 构建通过。独立模拟器与两个回环 HTTPS 节点验证了单步组合条件、重启 App 后恢复等待状态、取消前置计划时一并取消后续计划。模拟 OMP 会话明确结束当前回合后，要求确认的步骤才进入待批准状态。取消后核对执行设备的数据库，任务从未启动，两端都已清除待执行指令。节点另测前置计划失败后重试、会话忙碌时重启服务、原会话被替换、撤权及重复放行。尚未部署到日常使用的 Mac、VPS 和 iPhone。

第 12 版增加[助手和直连对话的语音草稿](link.md)。已通过无签名 iPhone Release 构建。独立模拟器上用合成文字验证了草稿合并、取消、重录、权限拒绝、切后台丢弃未确认内容以及两处键盘点空白收起。语音和录音权限只在点「开始说话」时按需请求。尚未更新日常 iPhone，真实麦克风、首次系统授权、普通话与英语的设备端识别和来电中断仍待真机验证。

[电脑端预览包](desktop-build.md)已在 Apple 芯片 Mac 上解压自检。使用临时身份验证了单次配对、重启后原身份继续访问、中文文件名断点续传、终端输入、撤权后拒绝下载。额外复测使用只包含系统工具的命令搜索路径。电脑端构建号独立于 iPhone，目前尚未用预览包替换日常运行的节点。

[Windows 预览包验证](https://github.com/Zenghanyu/personal-agent-workspace/actions/runs/51135538846)在 Windows Server 2025 x64 上通过。66 项中 65 项通过，跳过 1 项 Mac 专用检查。源码启动器连续两次启动，源码与 ZIP 解压版都通过临时节点的配对、重启续传、撤权和真实 PowerShell 运算。未发布或保留此次自动构建的 Windows ZIP。

Windows 11 普通用户桌面仍待验收。打包器扫描 `OpenConsole.exe` 时报告 `ext-ms-win-uiacore-l1-1-0.dll`、`ext-ms-win-uiacore-l1-1-1.dll` 两条依赖解析警告。实机需核对解压版的终端启动、中文输入、切换窗口、断开再接入和撤权退出。还需与 iPhone 验证屏幕授权弹窗、真实画面和文件双向传输。

第 11 版的[自动接续](search.md)已在隔离模拟器验证点名电脑和 OMP 后拿到任务文件，再同时点名两台电脑时草稿保留，没有派发第二个接续任务。已验证只有状态权限的手机从状态接口拿不到项目名，[Windows 的 54 项检查与两次启动自检](https://github.com/Zenghanyu/personal-agent-workspace/actions/runs/51123722774)通过。

第 11 版的[最近回复](session-replies.md)已在两个隔离节点和 iPhone 模拟器中验证。测试手机没有会话接续权限，可以查看、刷新和关闭 OMP 的模拟答复。五种工具的格式、权限撤销和异常记录使用合成数据验证。[Windows 的 53 项检查与两次启动自检](https://github.com/Zenghanyu/personal-agent-workspace/actions/runs/51122147729)通过。尚未在真实用户的会话或 iPhone 上启用。

第 10 版之后的开发预览加入了[电脑端配对窗口](desktop.md)和[协作计划预约](coordination.md)。桌面端通过[Windows 的 46 项检查与两次启动自检](https://github.com/Zenghanyu/personal-agent-workspace/actions/runs/51118204331)。配对测试从窗口读取二维码，使用临时身份验证权限修改和撤销。iPhone 模拟器已验证新配对说明、预约协作、重新打开 App 后找回计划以及提前取消。两个回环节点另测到时派发、重启、暂停和步骤依赖。尚未更新到日常使用的 iPhone、Mac 和 VPS。

Windows 节点已通过[原生环境的 33 项检查](https://github.com/Zenghanyu/personal-agent-workspace/actions/runs/51113099430)，包括实际 PowerShell 断线重连与撤权清理、NTFS 分段传输和目录改名保护。显示器枚举使用 Windows 接口，画面内容由测试生成。还需在用户登录的 Windows 桌面与 iPhone 之间验证弹窗、真实画面和文件双向传输。

开发中的 [Skydive 文字协助](skydive.md)已在隔离模拟器验证单次确认、接管、停止与切回前台核对退出。真实配对未开启桌面控制，日常屏幕仍只读。这个功能不在已安装的第 10 版内。

第 10 版已在 iPhone 15 使用原有个人签名覆盖安装并启动，原两台设备配对、权限和服务端的 Bark 绑定保持不变。真机 14 项检查全部通过，其中一项用原有钥匙串配对核对两端协作能力、主机偏好和近七天用量接口，并让主机从合成描述中拆出两个有先后关系的步骤。该检查只预览，没有向真实项目派发任务。其余 13 项是协作提交、偏好校验与确认规则单测。测试后已覆盖安装不含测试插件的同版本客户端。

第 10 版加入协作编排、助手偏好和用量。两台节点各通过 127 项服务端测试和 7 项 Ruby 测试。Mac 只登记原有的 VPS 协作主机，证书和标识与原手机配对一致，实际链路拒绝未登记步骤。模拟器单测本轮 49 项通过，18 项需要其他专门环境而跳过。模拟器界面测试另测协作流程，包含用助手批准 OMP 步骤和失败重试后取消计划。

第 9 版真机通过 13 项检查，无跳过。其中一项使用原配对和钥匙串，从手机生成测试文本并上传到 Mac，再由 Mac 直接转交 VPS，最后手机从 VPS 取回并校验全部 1,142,100 字节。文件可由 Quick Look 预览，测试副本和原件均已清理。其余检查覆盖搜索、确认策略、摘要隐私和暂存元数据。测试后覆盖安装不含测试插件的同版客户端并成功启动，原签名、两台配对和权限未变。两台节点各通过 106 项服务端测试，保留两个 Bark 绑定与原有的项目回调。

| 范围 | 已验证 | 仍需验证 |
| --- | --- | --- |
| 多设备协作 | 模拟器与两个回环 HTTPS 节点。OMP 测试进程和模拟对话接力，杀掉 App 后找回进度与两步结果，暂停期间批准第一步，继续后第二步才运行 | 真实跨设备接力，包括已授权项目中的真实工具和手机掉线后恢复 |
| 助手个性化 | 模拟器核对偏好、清除、模型与用量，隔离请求验证真实网关传入偏好和缓存用量 | 使用原配对真机设置，非默认模型须由主机管理员单独开放 |
| 执行规则 | 隔离模拟器重启后保留设备和项目偏好，自动完成指定测试项目，下一条单独等待确认并取消。节点任务记录与界面一致 | 真机上的自定义规则 |
| 运行状态 | 本机账号进程采样、日志隔离、采样中撤权；iPhone 15 模拟器检查合成服务、日志隐藏、取消和主动发送数字摘要 | 实际用户选择的服务、容器及日志；现有真机配对不含 monitor |
| 搜索 | 两个隔离模拟器验证文件和设备搜索、项目与会话定位、打开关联任务、草稿保留与导航按钮。单测覆盖日期、同名项目、翻页和权限收回 | 真机多设备搜索与历史翻页 |
| 配对 | iPhone 真机校验正确和错误证书指纹、使用一次性邀请、钥匙串恢复身份、撤销 | iPhone 相机扫码，蜂窝网络与 Wi-Fi 切换 |
| 对话 | 真机连接 VPS 上的 OpenClaw 工作助手，确认、取消、重新建立连接后取回结果、重复提交去重 | 真机切换前后台、长时间离线 |
| 终端 | 真机 SwiftTerm 程序输入与屏幕回显，Mac 和 Ubuntu 的 PTY、中文输入、tmux 重连、历史输出。模拟器和节点另测尺寸、Ctrl+C | 真实软键盘输入法、横竖屏、弱网重连 |
| 会话 | 真实 Codex App 元数据和五个工具的本地进程测试。隔离项目中由回环服务返回固定结果，验证前后轮衔接和 Codex App Server 重新打开线程 | 真实模型在项目工作的长任务，以及原桌面窗口同步 |
| 授权与提问 | 真机通过原配对收到了指向指定项目的合成回调，拒绝 Codex 命令并向 Claude Code 回传选择。另测跨配对隔离、撤权、过期与重复提交 | 由桌面工具在已信任的实际项目发起请求 |
| 助手通知 | 真机同时开启 Workspace 本地提醒和两台已配对设备的 Bark 提醒。Mac 与 VPS 分别送达绑定通知。两个 App 在后台时，从 Bark 消息历史进入助手，Claude Code 提问回传选项，Codex CLI 授权回传拒绝，重新打开旧提醒无法再次提交。模拟器另测通知横幅、单次批准与 APNs 注入 | 锁屏横幅、声音、真实 Apple 直推。个人签名没有 Apple 直推权限 |
| 文件 | 模拟器验证分段、断点续传、去重、接续任务交付、从通知打开结果、保存到相册和离线重启预览。真机向 Mac 上传后读回，再转发至 VPS 和回读，324,300 字节逐字节相同，Quick Look 识别可预览 | 真机的任务交付、结果通知、文件选择器、手动预览、系统分享与弱网 |
| 屏幕 | 模拟器连续接收合成画面，真机通过 WSS 获取 Mac 真实桌面首帧，节省流量模式一次测得 1.13 秒，停止后采集进程退出 | 持续帧率、锁屏和多显示器 |
| 网页 | 模拟器自动发现测试项目的 HTTP 服务，验证样式、脚本开关、站内跳转和外部资源拦截 | 在真机预览实际业务项目 |
| 构建 | iPhone 15 安装和启动。0.1.0 (2) 八项检查与 (4) 六项检查均无跳过。更新到 (7) 后核对两台设备原配对及权限不变。模拟器另测两个聊天页点空白收键盘并保留草稿 | 长时间离线、后台和网络环境变化 |

第 8 版沿用原有个人签名，在真机覆盖安装后核对了两台配对记录和原权限。两台节点各通过 87 项服务端测试，更新后确认原 Bark 绑定、项目路由和受保护的 HTTPS 接口仍有效。结果提醒独立设置，保持默认关闭。安装时手机锁定，未启动新版本验证钥匙串和实际对话。模拟器内的成品来自代替 OMP 的固定测试子进程，结果推送使用本机夹具，真实工具是否能写入交付目录取决于其权限和沙盒。

第 7 版的提醒测试在专注模式下进行，使用 Bark 的 Message History 中的链接回到 Workspace。由测试程序向已安装的项目回调传入格式与桌面工具一致的两条测试事件，未运行请求中展示的命令。手机能看到来源电脑、项目、工具及原问题或操作。提问从发起到回调取走答案耗时 32 秒，授权到回调取走拒绝耗时 30 秒，两项都计入了人工操作时间。回调取走后，服务端的请求与回复正文已清空。实际日常使用中还需在桌面工具里信任该项目的回调。

真机在 Wi-Fi 下通过 Tailscale 直访节点的私网地址，使用过中继，未验证点对点直连。数据线用于安装和向沙盒传递短时邀请码。实测曾遇到系统限制联网、证书信任失败和中继超时。修正证书配置、允许联网且中继恢复后，整轮八项均通过。换网与弱网仍应单独测试。

## 复现 iPhone 与 VPS 联调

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

### 保留配对并修改授权

在目标电脑上运行 `python -m device clients`，核对手机标识和原有授权。使用 `set-grants` 提交**完整权限列表**，省略的权限会被移除。原密钥继续有效，手机在下一次刷新后看到变化。以下示例仅适用于已授权项目、终端和屏幕采集的主工作电脑。

```sh
python -m device set-grants CLIENT_ID --grants sessions,resume,terminal,files,upload,screen
```

`files` 可读专用交付目录，`upload` 允许向该目录写入文件。`screen` 允许观看整个显示器。移除终端权限会结束这个配对名下的终端，包括已断开连接的会话。仅保留设备状态可传入 `--grants none`。手机遗失时直接用 `revoke` 撤销配对。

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

## 可选真机专项测试

仅在测试设备有合法配对且所有者同意后运行。FieldTests 需要通过开发工具放入单次测试标记，每个标记仅在五分钟内有效。文件名为 WorkspaceFieldScreen.json、WorkspaceFieldFiles.json 或 WorkspaceFieldReview.json，内容是包含随机 UUID 字符串 nonce 和当前 Unix 秒数 issued 的 JSON 对象。缺少标记时会跳过。

- 屏幕检查只在内存解码一帧，结束时释放图像，节点采集器随连接关闭。
- 文件检查生成带随机编号的文本，在两端专用交付目录内各保存一份。测试后核对随机编号和内容再清理。
- 直传检查使用同一格式的 `WorkspaceFieldRelay.json` 和预先核验的[目标设备](vps-cache.md)。测试只向源设备上传随机编号样本，按名称、长度及哈希核对后发起跨设备暂存，回读并移除对应副本。源设备上的样本需核对内容后再清理。
- 回调检查要求本地测试工具提供包含同一个编号的合成请求。仅拒绝匹配的命令请求、回答匹配的问题，不批准命令。测试前确认没有待处理的真实请求。
