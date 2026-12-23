# 构建电脑端开发预览包

已有 ZIP 时直接看[首次启动与配对](desktop.md)。本页适用于构建者。使用目标平台的 64 位 Python 3.13，在仓库根目录运行。构建需要联网下载依赖，解压后的基础配对窗口不需要用户安装 Python。请使用独立的构建环境。

## Mac

需要可用的 Swift 工具链和通过 Homebrew 安装的 tmux。脚本自动构建 WorkspaceCapture，收集 tmux 和相关动态库。目标架构跟随构建机的 Python。

```sh
python3.13 -m venv .build/packaging
.build/packaging/bin/python -m pip install --only-binary=:all: -r desktop/bundle-requirements.txt
.build/packaging/bin/python -m desktop.package --terminal
```

Apple 芯片 Mac 生成 `.build/desktop/Workspace-macOS-arm64.zip`。ZIP 内保留应用的资源、插件、辅助程序和符号链接。打包使用本机临时签名，不选择开发者团队，不申请证书或公证。

本次 Apple 芯片预览版为 0.1.0，电脑端构建号 15，与 iPhone 的构建号分别管理。构建器检查主程序、Python、Qt、tmux、录屏组件及其动态库，以最高的部署目标填写 `LSMinimumSystemVersion`。本次构建需要 macOS 27.0 或更高版本，在 macOS 27.2.1 测试。要支持更早系统，需要换用兼容的依赖并在目标系统上测试。

单独运行原生组件测试时需要完整 Xcode。若默认命令行工具找不到 `XCTest`，可以只为本次命令选择 Xcode。下面的测试使用合成画面和模拟的桌面操作，不会开启录屏和 Skydive。

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift test --package-path mac
```

## Windows

在 Windows x64 的 PowerShell 中运行。

```powershell
py -3.13 -m venv .build\packaging
.\.build\packaging\Scripts\python.exe -m pip install --only-binary=:all: -r desktop/bundle-requirements.txt
.\.build\packaging\Scripts\python.exe -m desktop.package --terminal
```

产物位于 `.build\desktop\Workspace-Windows-amd64.zip`。请使用完整目录，屏幕和 PowerShell 在独立进程中运行。程序不要求管理员权限。预览包还没有 Windows 发行签名。

终端依赖 pywinpty 提供的 `OpenConsole.exe` 和 `conpty.dll`。构建时会在解压后核对两者都在 `Workspace\_internal\winpty`，再通过手机使用的接口验证 PowerShell。已知打包警告和实机复测范围见[联调清单](iphone-checkpoint.md)。

打包版的终端工作进程在加载 ConPTY 后恢复 Windows 的动态库搜索路径，避免系统 PowerShell 继承应用私有的库目录。详见 [PyInstaller 关于启动外部程序的说明](https://pyinstaller.org/en/stable/common-issues-and-pitfalls.html#launching-external-programs-from-the-frozen-application)。

仓库维护者也可以在 [Windows node](https://github.com/Zenghanyu/personal-agent-workspace/actions/workflows/windows.yml) 选择 main 手动运行。只有手动运行且验证成功才会保留名为 `Workspace-Windows-preview` 的测试产物，期限 7 天。日常推送只做构建和验证，避免重复发布预览包。

## 如何判断打包成功

第 11 版起，包内自检确认原手机重连后能发现设备互联和续传能力，并检查电脑未点击接收时的请求返回 404。成功输出包含 `setup closed`。第 12 版还会在离屏弹窗里勾选记住测试目录，用原记录重连后忘记目录，并用原配对继续传输。通过后输出包含 `shortcut dialog`。

第 13 版的 `multiple projects` 检查在原配对仍有效时添加另一个有合成会话的目录。验证原手机刷新后能立即看到两个项目，授权不变，已撤回的接续权限仍然无效。

第 14 版在有 Ruby 的环境还会检查 `missing project withdrawal`。临时手机重新获准接续后，测试移走第二个目录，确认无法新增接续授权。收回原手机的接续权限后，用原凭据核对其余权限仍然有效。

脚本把生成的 ZIP 解压到一个带空格的临时目录，清除命令搜索路径中的开发工具后启动程序。Mac 会检查签名和内置 tmux 的实际位置。两端都应打印 `Workspace package checked`、文件名和 SHA-256 摘要。默认不会覆盖旧产物。再次构建可加 `--output .build/preview-2`。

- 测试使用临时节点、测试证书和仅监听本机的 HTTPS 服务。检查离屏窗口、图标和配对码图像、单次注册、服务重启后的身份连续性及撤权。重启前读取原目录，核对指纹和配对数，再使用同一个手机凭据访问。通过后输出包含 `original folder`。没有调用 Tailscale、模型、相机或录屏。
- 启动时跳过项目，连接后再登记首个项目。使用合成的 OMP 会话检查项目发现。能找到 Ruby 时，重启后发起辅助模式任务，在等待批准时取消，随后撤回接续权限。检查会话仍可只读查看、历史为空、旧任务查询和重复提交均返回 403。找不到 Ruby 时，检查接续授权被拒绝且会话仍可见。自检输出分别包含 `assisted session` 或 `read-only without Ruby`。
- 首次启动时检查[防止休眠](desktop.md#临时阻止电脑自动睡眠)入口保持隐藏且没有启动计时。打包自检不会实际熄屏。Windows 持续集成还会单独在临时线程上发起一次 1 秒的本机防休眠请求。
- 第 15 版用模拟的 OMP 记录检查会话步骤，确认接口只提供活动标识，未传出示例指令或工具输出。
- 测试程序模拟手机上传 `测试 1.bin`，传到一半时检查文件仍不可见。重启后从未完成清单找回原进度，续传后用旧记录尝试放弃，确认被拒绝。再交付并模拟重试，分段回读核对内容，撤权后再试一次下载应被拒绝。
- 加上 `--terminal` 会新建一条临时终端连接，通过 WebSocket 发送固定指令。Mac 验证分段组成的输出，Windows 核对 PowerShell 计算出的乘积。只回显按键不能通过。测试结束后删除临时终端。预览包的 `--check` 跳过终端，`--check-terminal` 包含终端。
- 脚本检查的是包内运行环境。首次从互联网下载后的系统拦截、真人扫码、外网连通性、实际录屏和系统授权仍需在目标电脑与手机上验证。

自托管的 OpenClaw、各 Agent 工具、Ruby、Tailscale 与用户项目不会打入 ZIP。任务规划和接续依赖外部 Ruby 与对应工具。此包不安装开机服务。只有在窗口明确确认[授权接续](desktop.md)时才会开启本机接续能力，运行中的高级节点请继续按原部署方式维护。发行前仍需完成依赖及其许可复核和平台正式签名流程。

## 用 iPhone 模拟器验证设备互联

在 Mac 上启动一台名为 `Workspace Link Setup QA` 的空白模拟器。两个终端都在仓库根目录，设置相同的 `SIM` 和 `DD`，分别指向这台模拟器的 UDID 和独立的构建目录。准备 Xcode、Ruby 和 `desktop/test-requirements.txt` 中的依赖。第一边先建立模拟器容器，再启动临时电脑窗口和服务器。

```sh
xcodebuild -project ios/Workspace.xcodeproj -scheme Workspace -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" -parallel-testing-enabled NO test -only-testing:WorkspaceTests/DeviceCopyTests/testPublicPeerExportOmitsAllPairingSecrets
python -m checks.peer_fixture --sim "$SIM"
```

看到 `Ready for link setup tests` 后，在第二边依次运行下面两项，四分钟内完成。

```sh
xcodebuild -project ios/Workspace.xcodeproj -scheme Workspace -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" -parallel-testing-enabled NO test -only-testing:WorkspaceTests/DeviceCopyTests/testPrepareLinkDevices
xcodebuild -project ios/Workspace.xcodeproj -scheme WorkspaceUI -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" -parallel-testing-enabled NO test -only-testing:WorkspaceUITests/DeviceCopyUITests/testSubmitPeerPurposesSeparately
```

测试程序只对这个离屏窗口内预先核对过的临时身份模拟确认。检查手机退出重开后可继续核对，电脑两次分别添加文件暂存和协作调度，最后第一边输出 `Temporary pairings removed`。重测时用空白模拟器，避免重复使用已撤销的配对。

## 用 iPhone 模拟器验证权限变化

在 Mac 上准备一个名为 `Workspace Access QA` 的空白模拟器并启动。两边的终端都设置 `SIM` 为这台模拟器的 UDID，`DD` 为同一个独立的构建目录。在仓库根目录使用带 Ruby、Xcode 和 `desktop/test-requirements.txt` 依赖的环境运行。

```sh
xcodebuild -project ios/Workspace.xcodeproj -scheme Workspace -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" build-for-testing -only-testing:WorkspaceTests
xcrun simctl install "$SIM" "$DD/Build/Products/Debug-iphonesimulator/Workspace.app"
python -m checks.access_fixture --simulator "$SIM"
```

等待第一边显示 `Ready for PairTests`，四分钟内在第二个终端执行测试。

```sh
xcodebuild -project ios/Workspace.xcodeproj -scheme Workspace -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" -parallel-testing-enabled NO test-without-building -only-testing:WorkspaceTests/PairTests/testDesktopPermissionChangesWithoutRepairing
```

核对测试通过且第一边打印 `Completed done`。测试使用仅监听回环地址的临时电脑端、模拟器缓存中的一次性配对码、合成会话及模拟 OMP 子进程。Python 进程在本机执行授权操作，手机没有改权接口。测试模拟重新加载配对数据，结束时解除测试配对，不接触日常服务。

在 `Completed preview` 时手机仍只看到第一个项目。`Completed add` 后，用同一配对读取两个项目，开启接续后只批准第二个项目的任务。电脑端检查模拟子进程收到的目标项目名和实际工作目录。撤回权限后手机应清空两边的会话和任务。

第 33 版起还会检查两轮交错请求。第一轮先暂缓旧状态响应，移走第二个目录并收回接续权限。手机通过通知使用的连接检查读取只读权限，再放行原响应。当前页面和重新载入的配对都应保持只读。第二轮收回发现会话权限，手机已经核验剩余文件权限时才让旧请求返回 503。此时手机应仍显示设备在线。
