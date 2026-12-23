# 助手通知

## iPhone 使用

1. 在「助手」右上角点铃铛，开启「授权与提问提醒」，在 iOS 弹窗点「允许」。之前拒绝过可以从这里前往 iPhone 的设置。
2. 点通知或助手里的请求卡片。手机从原设备重新读取当前请求，显示设备、项目、Agent、具体操作和剩余时间。多个请求可用右上角列表切换。
3. 授权只对本次请求有效。拒绝、回答、批准均要在 App 内完成。确认后回到原对话，聊天草稿保留。「动态 → 待处理」可核对电脑是否已取走回复。
4. 在通知设置中可分别选择本地通知是否显示来源、任务完成或失败、设备连续离线，以及离开 App 后对已知请求再提醒一次。默认不显示来源。关闭通知仍能在助手里处理请求。

通知不携带命令、问题正文、回答、配对密钥或模型密钥。通知点开后不执行任何操作。离线、过期、已被处理或已撤销的请求无法再次授权。通知可能因为系统专注模式、网络状况或投递延迟而晚到，实际状态以原设备为准。

第 33 版起，同一台设备的通知核验和定期刷新重叠时，手机保留较新请求已经确认的状态。较早的响应晚到不会重新显示已撤回的接续权限，也不会用过时的连接错误覆盖在线状态。每个配对独立判断。

## 多台设备同时在线

从 iPhone 第 22 版起，前台会分别查询各台设备的待办。上一轮查询结束约 3 秒后，手机再向同一台设备查询。设备状态和任务记录按各自的进度刷新，有活动任务时约 4 秒一次，空闲时约 15 秒一次。慢设备不会让另一台电脑停等。

如果某台电脑只使用前台转发，超过 15 秒没有收到手机查询时，它会把尚未回答的请求交回本机。回到 App 时会重新核对原请求，已经交回的请求不能再批准。配置后台投递时的处理见下文。

## 后台提醒可选 Bark

使用个人签名也可以通过 [Bark · 给你的手机发推送](https://apps.apple.com/cn/app/id1403753865) 收到后台通知。支持官方默认服务器。只在你信任的节点上启用。它会知道这台手机的 Bark 推送 Key，获得 Key 的人可以向这台手机发通知。

1. 在需要提醒的电脑或 VPS 上执行 `python -m device bark enable`，然后重启对应的 Workspace 节点。使用自定义数据目录时，将 `--home NODE_DIRECTORY` 放在 `bark` 之前。已安装旧版项目回调的用户需要[更新该项目的回调并按工具要求重新审阅](agent-reviews.md)。
2. 在 iPhone 打开 Bark，点 Enable 并允许通知。选择默认服务器 api.day.app，点 GET 示例下方的 Copy。如果仍显示 YOUR_KEY，先到「设置 → 通知 → Bark」检查是否允许通知，并在 Bark 中确认注册成功。复制的内容包含手机的私密 Key，请勿分享或截图。Workspace 可以直接提取完整地址或 GET 示例中的 Key，不会执行命令。
3. 进入 Workspace「助手 → 铃铛 → Bark 后台提醒」，选择一台设备，粘贴地址，点「发送绑定测试」。只会向该设备发送解析后的 Key。点收到的验证通知返回，或者手动填写六位验证码。五分钟内验证有效，五次错误后失效。若要另一台设备也能通知，请单独为它绑定。
4. 看到「已验证并开启」后，按主屏幕手势离开 Workspace。遇到授权或提问，点 Bark 通知并选择打开 Workspace。确认 iPhone 仍能通过 Tailscale 连接原设备。

### 后台任务结果

支持对话或接续的节点在绑定后显示「任务结果」。每台设备单独设置，默认关闭。重新绑定或调整配对权限会清除此选项，不会补发此前的任务。选「仅成品和异常」可接收有交付文件、交付受限、执行失败或中断的任务。选「全部任务结果」也会提醒普通对话完成。用户主动取消的任务不提醒。此选项不改变授权、提问和待确认任务的提醒。

结果只发送“任务有新结果”和定位结果所需的标识。点开后助手会重新连接原设备，核对任务状态及权限，显示回复、错误信息或已登记的成品。提醒本身没有批准或执行功能。任务结束后节点等待 8 秒，给前台 App 留出确认已收到结果的时间。已在前台同步的结果会尝试抑制重复推送。结果通知窗口为 5 分钟，错过后可以在「动态」查找。任务以外的手动文件投递仍用独立的本地文件提醒。

专注模式可能让横幅静音。可以打开 Bark 的 Message History 查找 Workspace 分组。验证消息最多保存 5 分钟，普通请求仅保留发送时的剩余有效期，最长 5 分钟。支持[消息有效期](https://github.com/Finb/Bark/blob/master/docs/params.md#ttl)的 Bark 客户端负责清除历史，旧版可能保留更久。验证码只能成功使用一次。到期或已处理的请求即使仍留在通知列表也无法再次提交。

绑定仅对当前配对有效，默认有效期 30 天。可在原页面更新绑定或停用。节点操作员可执行 `python -m device bark disable` 并重启节点，清除此节点的 Bark 登记。撤销配对会清理该配对的活动登记和验证码。密钥通过已校验证书的节点连接传递，在节点上以加密形式保存。请保护节点目录内的本地加密密钥和数据库。

向 [Bark 官方接口](https://github.com/Finb/Bark/blob/master/docs/tutorial.md) 发送的普通提醒只包含推送 Key、通用提示、通知分组和随机请求编号等路由信息。项目名、设备名、命令、问题、答案和登录凭据都不会发给 Bark。点击回到 App 后重新验证设备与请求。链接不具有批准、执行或回答权限。服务提交成功不代表终端收到了通知，失效或已处理的请求不允许再次作答。前台已收到的请求会尝试抑制重复提醒。

### 协作计划提醒

在「助手 → 铃铛 → Bark 后台提醒」中选择已绑定的协作主机，找到「协作计划」。主机需要支持这项功能，手机需要保留该主机的对话权限。这个开关与各台设备的「任务结果」分开设置。

| 设置 | 何时提醒 |
| --- | --- |
| 关闭（默认） | 不发送计划提醒，原有授权、提问和任务提醒保持原设置。 |
| 仅受阻和到期 | 步骤出错导致整个计划无法继续，或已登记的计划到期。即使尚未启动任何实际任务也能提醒。 |
| 受阻、到期和完成 | 额外在全部步骤成功后提醒一次。 |

点提醒会在「动态 → 协作」打开原主机上的最新进度。可以核对失败步骤和受影响的后续工作，再决定是否重试。点通知本身不会批准、重试或取消。主机暂时离线时需要等它恢复连接。只有等待会话空闲、等待预约时间或等待用户确认时，不会触发受阻通知。

主机只发送通用状态和定位计划所需的标识。默认等待 8 秒，手机前台已打开该次变化的详情时会尝试消除重复提醒。重试后再次受阻会重新提醒。发送窗口为 5 分钟，离线太久请直接查看协作列表。取消不会发送计划提醒。重新绑定或更改配对权限后，计划提醒恢复关闭。

## 投递条件

| 条件 | 能力 |
| --- | --- |
| 仅 Workspace 本地提醒 | 前台发现新请求并发送 iOS 本地通知。App 挂起后无法发现新请求。可为已收到的请求预先安排一次提醒。 |
| 已绑定 Bark，含个人开发签名 | 可接收新授权、提问和任务开始前确认，可选任务结果与协作计划提醒。通知由 Bark 投递。无需团队 Apple 推送密钥。 |
| 带推送权限的安装包和启用 APNs 的节点 | 对单独启用的节点，后台可收到新授权、提问和任务开始前确认。任务结果与离线提醒仍由前台检测。 |

不需要为远程通知开放入站公网端口。每个配对同时只使用一种远程提醒方式。启用 Apple 直推的电脑需要通过 HTTPS 访问 Apple 推送服务。手机回到 App 后通过原来的加密设备连接获取内容。Apple 推送令牌仅登记到用户单独勾选的节点，七天后失效，在 App 使用过程中续期。设备离线时关闭推送需等它重连后同步，紧急情况可在 iPhone 系统设置立即停用通知，同时在节点本机撤销配对。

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

协作提醒测试使用一台名为 `Workspace Plan Alerts QA` 的空白模拟器。启动两个[回环协作节点](coordination.md#回归)，用以下命令替代默认启动命令。目录名须为 `plan-qa`，仅供本轮测试使用。

```sh
python -m checks.plan_fixture --home TEST_DIRECTORY/plan-qa --alerts SIMULATOR_UDID
```

把主机的 `chat` 邀请和执行节点的 `sessions,resume,files` 邀请放入模拟器 App 缓存目录，分别命名为 `WorkspacePlanHost.json`、`WorkspacePlanWorker.json`。先运行 `CoordinationTests/testPreparePlanFixture`，再运行 `BarkUITests/testColdPlanNotificationOpensBlockedStepsWithoutRetry`。测试服务拦截 Bark 请求，只向指定模拟器打开 App 链接。测试会验证订阅、退出 App 后受阻、冷启动定位、取消和禁止自动重试。它不验证公网推送服务或锁屏横幅。

任务结果测试沿用[接续成品测试](deliveries.md)的已配对专用模拟器。启动夹具时添加 `--result-simulator SIMULATOR_UDID`，单独运行 `TaskDeliveryUITests/testReturnFromSimulatedBarkResult`。该模式使用内存中的模拟绑定，只向这台测试模拟器打开结果链接。

`python -m unittest device.test_bark` 验证设备隔离、验证码、撤权、密钥保护和内容最小化。完成下方空白模拟器配对后，先停止专用回环服务，再运行 `python -m checks.bark_fixture --home TEST_NODE_DIRECTORY --simulator SIMULATOR_UDID` 和 `WorkspaceUITests/BarkUITests/testIsolatedBarkReturn`。本机夹具替代 Bark 外部接口，打开真实的应用链接，验证发送、绑定、主屏幕返回、输入回答和过期重放。不要用真实配对或真实密钥运行夹具。

`python -m unittest device.test_push` 使用本地生成的临时密钥验证签名、路由、授权与去重。未安装可选依赖时只运行默认关闭路径。测试不访问 Apple。

在专用空白模拟器 `Workspace Alerts QA` 上运行 `WorkspaceTests/NoticeTests`。联调前启动绑定回环地址、名为 `Workspace Alert QA`、仅包含一个名为 `Workspace` 的示例项目的测试节点。将它的单次 `review` 邀请以 JSON 保存到测试 App 缓存目录 `WorkspaceNotificationUI.json`，运行 `testPrepareDisposableNotificationUI`。然后在仓库根目录运行以下命令，紧接着启动 `WorkspaceUITests/NoticeUITests/testIsolatedNotificationRoundTrip`。

```sh
python -m checks.notification_fixture --home TEST_NODE_DIRECTORY --simulator SIMULATOR_UDID
```

这组测试检查真实系统本地横幅、点开回答、草稿保留、单次确认、模拟器主屏幕点击注入的远程提醒、从两条待办中定位指定请求以及拒绝回传。夹具不会执行卡片上显示的命令。模拟器注入未经过 Apple 的提供方服务器，真机验收需要合法的签名和开发或分发环境。

### 验证多设备刷新和重连

使用名为 `Workspace Poll QA` 的空白 iPhone 模拟器。每个场景都需要新的测试节点和空白 App 数据。只在一次性模拟器上操作，第三个场景会撤销模拟主设备的测试配对。

1. 运行 `python -m checks.poll_fixture --invites INVITES`，按下表选择可选参数。使用新的私有目录接收邀请。服务只监听本机回环地址的 17477、17478 端口，项目为空目录，两台模拟节点都只允许处理审批。
2. 等待 `Loopback pairings ready`，把目录中的 `WorkspacePollSlow.json` 和 `WorkspacePollFast.json` 移到这个模拟器的 Workspace 数据容器 `Library/Caches`。先运行 `NoticeTests/testPrepareIndependentPolls`。测试进程退出后，模拟器可能还需几秒钟写入配对。确认数据容器的 `Library/Preferences/app.personalagent.workspace.plist` 中 `workspace.pairedDevices.v1` 已包含两台测试设备，再运行下表对应的 `NoticeUITests` 方法。每次只运行选定的场景。
3. 核对测试未跳过，且服务进程成功退出。脚本用节点记录验证请求去向和处理次数。退出后会清理临时节点目录。

| 参数 | 界面测试 | 验证内容 |
| --- | --- | --- |
| 无 | `testSlowDeviceDoesNotDelayOtherApprovals` | 主设备同时卡住任务和审批查询，副设备跨过 15 秒时限仍可分别取走两条拒绝决定。 |
| `--reconnect` | `testReconnectOriginalPrimaryAfterHandlingAnotherRequest` | 停止主设备服务，先在助手处理副设备请求，再重启主设备，使用原配对处理它的新请求。 |
| `--lifecycle` | `testLeavingForegroundAndRemovingOnlyOnePoller` | 关闭后台投递，离开 App 18 秒，核对请求交回桌面。回到前台后移除主设备，验证该设备的新待办关闭、副设备仍能工作。 |

### 模拟回执丢失

任务开始前确认使用[接续成品测试](deliveries.md)的独立模拟器和回环服务。运行 `TaskDeliveryUITests` 中的 `testRecoverApprovedTaskWithoutReplay`、`testRecoverMissingDeclineFromConversation`、`testLegacyDeclineNeedsExplicitStopConsent` 和 `testLateApprovalShowsActualCancellation`。这些测试分别覆盖批准后丢失回执、拒绝未送达和丢失回执、旧节点不支持单独拒绝、批准前任务已取消。服务只对预设合成消息模拟故障。检查日志中对应的写入序列，确认没有 `Unexpected control or replay`。

工具调用授权和提问另用 `Workspace Alerts QA` 测试。

确保唯一测试项目为空目录 `TEST_NODE_DIRECTORY/Workspace`。停止原测试服务，保持原配对且关闭外部推送。运行 `python -m checks.review_recovery_fixture --home TEST_NODE_DIRECTORY`，紧接着运行 `WorkspaceUITests/NoticeUITests/testRecoverLostAnswerAndApprovalReceipts`。

测试让第一次详情查询等待，直到用户点「重新核对」。这期间不会显示任何提交按钮。随后拦下一次未抵达节点的回答，再让手机查询时两次收到 503。核对草稿后手动重试，节点保存回答但丢弃回执。下一条批准也会丢失回执。最后检查工具各取走一次决定，两个请求的正文和答案均已清除，手机重新打开处理记录时无法重复授权。
