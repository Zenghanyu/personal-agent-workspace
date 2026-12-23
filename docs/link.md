# Link 的初次见面与回复操作

首次打开「助手」可以直接连接第一台设备。配对后，新对话首页会显示在线设备数、可接续的会话和最近任务。已有对话和草稿保留。

助手默认叫 Link。点「给我起名」或顶部名称可以改名，也可恢复默认。名称保存在本机，最多 16 个字符。其他手机的显示名、远端模型配置和设备配对保持原样。

## 用语音写消息

已配对手机在「助手」输入框旁点麦克风，或在「直连 OpenClaw」使用同一入口。选择普通话或英语，点「开始说话」。首次使用时按系统提示允许语音识别和麦克风。只打开面板不会录音。

1. 说话时可以看转写，点「停止录音」或等到 60 秒自动停止。
2. 检查设备名、项目名和指令，点「重录」可重新说一遍。点「取消」保留原草稿。
3. 点「加入草稿」将文字追加到输入框，原来的内容仍在。可继续修改或删除。只有点发送箭头后才会走原有的路由和确认流程。授权卡片仍需单独操作。

语音输入使用 Apple 的[设备端识别](https://developer.apple.com/documentation/speech/sfspeechrecognitionrequest/requiresondevicerecognition)，并在录音前核对[本机语言支持](https://developer.apple.com/documentation/speech/sfspeechrecognizer/supportsondevicerecognition)。Workspace 不保存录音文件，也不会把音频发给模型。设备或语言不支持时可换语言或继续打字。正在生成回复时请先结束该次任务。

录音时来电、音频设备断开或离开前台会停止录音。若最终转写未返回，可以核对已识别的部分。App 进入后台会关闭面板，尚未加入草稿的文字会丢弃。原草稿保持不变。

## 回复和过程

- 在助手或直连网关的对话页，点消息区的空白处即可收起键盘。键盘打开时，消息两侧的留白也可以用来收起键盘，避免误触旁边的「查看过程」或「重新生成」。草稿会留在输入框。
- 任务运行时可以展开或收起进度。时间线使用服务端记录的时间、公开计划和工具类别。步骤最多保留 24 条，授权内容和回答不会写入步骤。旧节点仍能显示收到请求和开始处理的时间。
- 在手机发起接续时，支持分段输出的 Codex App、Codex CLI、Claude Code、OMP 和 DeepSeek Harness 可以在生成过程中展示公开答复。节点保留当前预览的最后 8192 个字符，约每 0.7 秒合并一次更新。助手对话在任务运行时约每 1.3 秒刷新。短答复可能直接显示最终内容。内部推理、工具输入和命令输出事件不会作为答复片段展示。
- 完成后显示工具确认的最终答复，取消任务会清空未完成的文字。工具没有发送可识别片段时，等待整条消息或结果。授权、提问仍使用独立的确认流程。
- 网络短暂中断时，助手会显示「正在重连」，保留已收到的文字和输入框草稿。当前对话在前台时，手机会依次等待 1、2、4、8 秒再尝试读取，之后每次间隔 15 秒。切到其他标签页或进入后台时停止轮询，返回后重新读取。设备拒绝授权、证书不匹配或返回内容异常时，自动重试停止。
- 重连只会读取原对话和任务进度。发送、批准、拒绝和停止都不会因为读取失败而自动再执行。发送时没有收到回执，可以点「核对并重试」，沿用原任务编号确认结果。草稿仅在当前页面保留，退出 App 进程前请另存重要文字。
- 智能体主机使用 OpenClaw 的流式聊天接口。复杂问题可以带一段供用户阅读的处理思路，和答案一起生成。普通对话或指定格式的回答可以省略这段说明。服务只读取公开回复字段，忽略模型的内部推理字段。收到完整结束事件后才标为已完成。
- 排队或生成时，输入框右侧的发送箭头会原位变成停止方块。点它可取消当前任务，草稿会保留。直连网关时，方块只停止接收回复，远端任务状态需要在网关核对。
- 回答下方的复制按钮只复制答案。重新生成会将原始问题作为新请求发回原设备的同一会话，使用该会话目前的上下文。旧回答保留，输入框中的文字不会被发送。重复提交网络失败的请求沿用原任务 ID。
- 在已配对设备的回答下方点「导出答复」，可以把[完整原文保存为 TXT 或 Markdown](deliveries.md#把一条答复存成文件)，也可以确认后发到另一台已授权的电脑。
- 重新生成电脑上的接续任务会先进入待确认状态。直连网关可能调用工具，发送前也会单独确认。

## 在模拟器复测

语音输入的界面测试使用单独的 `Workspace Voice QA` 模拟器，配对数据只在测试进程内生效。设置 `SIM` 为该模拟器的 UDID，`DD` 指向独立构建目录。录音和权限结果由调试版模拟，不要求麦克风，不连接外部服务。真机版不包含该模拟来源。

```sh
xcodebuild -project ios/Workspace.xcodeproj -scheme Workspace -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" -parallel-testing-enabled NO test -only-testing:WorkspaceTests/VoiceTests
xcodebuild -project ios/Workspace.xcodeproj -scheme WorkspaceUI -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" -parallel-testing-enabled NO test -only-testing:WorkspaceUITests/VoiceInputUITests
```

实机需单独验证首次授权、拒绝、支持的语言与断网转写。录音期间接听电话或切换音频设备，离开面板后应停止采音，手动输入仍能使用。使用无敏感内容的测试短句，在点发送前检查原草稿和转写文字即可。

### 已配对的首页和工作台

在 macOS 上准备好 `tmux` 和 `mac/.build/release/WorkspaceCapture`，给名为 `Workspace Visual QA` 的新模拟器装好 App。将 `SIM` 设为该模拟器的 UDID。测试只使用两个临时回环节点，禁止访问真实终端和屏幕。

```sh
python -m checks.layout_fixture --sim "$SIM" &
fixture=$!
trap 'kill -TERM "$fixture" 2>/dev/null || true' EXIT
# 等待 Layout fixture ready 后再运行以下两项。
xcodebuild -project ios/Workspace.xcodeproj -scheme Workspace -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" -parallel-testing-enabled NO test -only-testing:WorkspaceTests/HostTests/testPrepareLayout
xcodebuild -project ios/Workspace.xcodeproj -scheme WorkspaceUI -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" -parallel-testing-enabled NO test -only-testing:WorkspaceUITests/NavigationTests/testConnectedLayout
kill -TERM "$fixture"
wait "$fixture"
trap - EXIT
```

从第二次测试的附件核对助手、通知、设置、设备、工作台和动态。可用不同尺寸、深浅外观和字体大小的独立模拟器重复运行。停止服务后删除专用模拟器。

### 重新生成与停止

使用名称为 `Workspace Reply QA` 的新模拟器。设置好 Xcode 开发目录，在安装了节点依赖的环境里，从仓库根目录执行以下命令。将 `SIM` 设为这台专用模拟器的 UDID，`DD` 设为独立的构建目录。

```sh
xcodegen generate --spec ios/project.yml
xcodebuild -project ios/Workspace.xcodeproj -scheme Workspace -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" build
xcrun simctl install "$SIM" "$DD/Build/Products/Debug-iphonesimulator/Workspace.app"
python -m checks.reply_fixture --simulator "$SIM"
```

保持本机测试服务运行。在另一个终端设置同样的环境变量，五分钟内执行配对准备测试，再执行界面测试。

```sh
xcodebuild -project ios/Workspace.xcodeproj -scheme Workspace -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" -parallel-testing-enabled NO test -only-testing:WorkspaceTests/ReplyTests
xcodebuild -project ios/Workspace.xcodeproj -scheme WorkspaceUI -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" -parallel-testing-enabled NO test -only-testing:WorkspaceUITests/ReplyUITests
```

测试服务只监听回环地址，使用临时配对和固定响应。运行一次对话测试应收到三次请求，包括首次生成、双击重新生成和最后一次主动停止的生成。测试结束后按 Control-C 停止服务，临时节点随之清除。

### 导出答复

使用同名的全新专用模拟器，在上面的测试服务命令末尾加 `--export`，再运行相同的两个测试目标。此模式多启动一台只授予文件读取和上传的回环设备。原对话主机仍然只授予对话权限。

- `testExportOneReplyToFileOnlyDevice` 验证传输前只能选择已授权的文件节点，选中 Markdown 后仍需在发送页明确确认。测试结束后用 Control-C 停止服务，检查 `Verified exported Markdown reply` 和字节数。接收端只允许出现一份与样例逐字节相同的 Markdown。
- `testSaveReplyToSimulatorFiles` 在系统选择器中核对「我的 iPhone」后保存答复，等待界面显示已存储。使用未登录云服务的空白模拟器，保留默认本地保存位置。重新运行完整流程时换用新的测试目录与模拟器。
