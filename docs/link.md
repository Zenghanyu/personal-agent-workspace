# Link 的初次见面与回复操作

首次打开「助手」会看到 Link 的自我介绍。点开每一项可以读到会话、授权和文件的用法。这些内容内置在 iOS 应用里，离线可读，展开示例不会发送消息或启动任务。已有聊天记录的手机会保留原对话，并提供「认识我」入口。

点「给我起名」可以改名，点「就叫 Link」可以沿用默认名。之后轻点顶部名称可改名或恢复默认。自定义名称保存在本机，最多 16 个字符。其他手机的显示名、远端模型配置和设备配对保持原样。

## 回复和过程

- 任务运行时可以展开或收起进度。时间线使用服务端记录的时间、公开计划和工具类别。步骤最多保留 24 条，授权内容和回答不会写入步骤。旧节点仍能显示收到请求和开始处理的时间。
- 智能体主机使用 OpenClaw 的流式聊天接口。复杂问题可以带一段供用户阅读的处理思路，和答案一起生成。普通对话或指定格式的回答可以省略这段说明。服务只读取公开回复字段，忽略模型的内部推理字段。收到完整结束事件后才标为已完成。
- 排队或生成时，输入框右侧的发送箭头会原位变成停止方块。点它可取消当前任务，草稿会保留。直连网关时，方块只停止接收回复，远端任务状态需要在网关核对。
- 回答下方的复制按钮只复制答案。重新生成会将原始问题作为新请求发回原设备的同一会话，使用该会话目前的上下文。旧回答保留，输入框中的文字不会被发送。重复提交网络失败的请求沿用原任务 ID。
- 重新生成电脑上的接续任务会先进入待确认状态。直连网关可能调用工具，发送前也会单独确认。

## 在模拟器复测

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
