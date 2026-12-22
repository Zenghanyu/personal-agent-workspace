# 助手通知

## iPhone 使用

1. 在「助手」右上角点铃铛，开启「授权与提问提醒」，在 iOS 弹窗点「允许」。之前拒绝过可以从这里前往 iPhone 的设置。
2. 点通知或助手里的请求卡片。手机从原设备重新读取当前请求，显示设备、项目、Agent、具体操作和剩余时间。多个请求可用右上角列表切换。
3. 授权只对本次请求有效。拒绝、回答、批准均要在 App 内完成。确认后回到原对话，聊天草稿保留。「动态 → 待处理」可核对电脑是否已取走回复。
4. 在通知设置中可分别选择本地通知是否显示来源、任务完成或失败、设备连续离线，以及离开 App 后对已知请求再提醒一次。默认不显示来源。关闭通知仍能在助手里处理请求。

通知不携带命令、问题正文、回答、配对密钥或模型密钥。通知点开后不执行任何操作。离线、过期、已被处理或已撤销的请求无法再次授权。通知可能因为系统专注模式、网络状况或投递延迟而晚到，实际状态以原设备为准。

## 两种投递条件

| 条件 | 能力 |
| --- | --- |
| 默认安装包，含个人开发签名 | 前台发现新请求并发送 iOS 本地通知。App 挂起后无法发现新请求。可为已收到的请求预先安排一次提醒。 |
| 带推送权限的安装包和启用 APNs 的节点 | 对单独启用的节点，后台可收到新授权、提问和任务开始前确认。任务结果与离线提醒仍由前台检测。 |

不需要为远程通知开放入站公网端口。启用的电脑需要通过 HTTPS 访问 Apple 推送服务。手机回到 App 后通过原来的加密设备连接获取内容。推送令牌仅登记到用户单独勾选的节点，七天后失效，在 App 使用过程中续期。设备离线时关闭推送需等它重连后同步，紧急情况可在 iPhone 系统设置立即停用通知，同时在节点本机撤销配对。

## 开发者配置

个人测试可保留默认设置。启用远程推送需要为 App ID 开通 [Push Notifications](https://developer.apple.com/documentation/usernotifications/registering-your-app-with-apns)，使用包含 [aps-environment](https://developer.apple.com/documentation/bundleresources/entitlements/aps-environment) 的签名描述文件。开发包在 Xcode 中把应用目标的 `WORKSPACE_PUSH` 设置为 `development`，分发包设置为 `production`，也可将同名设置传给 xcodebuild。默认值 `off` 不申请推送权限。签名后核对二进制中的环境与节点一致。

仅在开发团队自己控制的可信节点上配置 Apple 提供方签名密钥。使用与应用匹配的受限密钥，存放在项目和文件交付目录外。不要把团队密钥分发给终端用户，不要放进手机、网盘、仓库或屏幕截图。面向公众部署需将提供方签名集中到运营方控制的推送服务。当前实现适合自托管开发和团队内测。

```sh
python -m pip install -r device/push-requirements.txt
chmod 600 /private/location/AuthKey.p8
python -m device push enable --environment development \
  --key /private/location/AuthKey.p8 --key-id KEY_ID --team-id TEAM_ID \
  --topic app.personalagent.workspace
python -m device push status
```

使用自定义节点目录时，在 `push` 前传 `--home NODE_DIRECTORY`。重启对应的 Workspace 节点后，在手机通知设置勾选目标设备。早期安装的电脑项目回调使用固定代码副本，需要按[项目回调步骤](agent-reviews.md)移除旧版并重新安装和审阅。可用 `python -m device push disable` 并重启节点来关闭服务、删除推送登记。

服务按照 [Apple 的 HTTP/2 规范](https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns)发送通用提醒和不含凭据的随机路由标识。仅在既有配对、项目、操作权限、原请求和接收方登记均有效时投递。系统若发回失效令牌，设备端删除对应登记。重试有次数和有效期限制，任何投递结果都不能代替人的回复。

## 测试

`python -m unittest device.test_push` 使用本地生成的临时密钥验证签名、路由、授权与去重。未安装可选依赖时只运行默认关闭路径。测试不访问 Apple。

在专用空白模拟器 `Workspace Alerts QA` 上运行 `WorkspaceTests/NoticeTests`。联调前启动绑定回环地址、名为 `Workspace Alert QA`、仅包含一个名为 `Workspace` 的示例项目的测试节点。将它的单次 `review` 邀请以 JSON 保存到测试 App 缓存目录 `WorkspaceNotificationUI.json`，运行 `testPrepareDisposableNotificationUI`。然后在仓库根目录运行以下命令，紧接着启动 `WorkspaceUITests/NoticeUITests/testIsolatedNotificationRoundTrip`。

```sh
python -m checks.notification_fixture --home TEST_NODE_DIRECTORY --simulator SIMULATOR_UDID
```

这组测试检查真实系统本地横幅、点开回答、草稿保留、单次确认、模拟器主屏幕点击注入的远程提醒、从两条待办中定位指定请求以及拒绝回传。夹具不会执行卡片上显示的命令。模拟器注入未经过 Apple 的提供方服务器，真机验收需要合法的签名和开发或分发环境。
