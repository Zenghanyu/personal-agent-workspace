# Mac 只读屏幕

系统要求为 macOS 13 或更新版本。单独构建 [ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos) 采集程序。观看只使用视频帧，不采集麦克风或系统音频，手机不能通过观看通道控制鼠标和键盘。

## 本机启用

在主电脑、项目根目录中执行。请把编译好的程序保存在固定位置。首次授权只在 Mac 上操作。

```sh
swift build --package-path mac -c release
CAPTURE="$(swift build --package-path mac -c release --show-bin-path)/WorkspaceCapture"
"$CAPTURE" request
"$CAPTURE" list
```

核对系统提示中的应用身份，并在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」中确认。当前启动程序和后台服务的授权身份可能不同。使用与实际服务相同的用户和启动方式核对。没有权限时列表会返回 `permitted: false`，手机不能触发 Mac 的授权请求。

初始化新节点时附加 `--capture "$CAPTURE"`。已有节点应在服务停止后，备份其配置，仅把 `config.json` 中的 `capture` 设置为该程序的绝对路径，保留身份与其他授权设置，再启动设备服务。只信任本机自行构建、无其他用户写权限的程序。设备端会以本机账号运行它。

```sh
python -m device init --role primary --name MyMac --capture "$CAPTURE"
python -m device serve
```

另开本机终端，运行 `python -m device invite --grants screen` 签发一次性授权。默认配对不包含屏幕观看能力。需要组合权限时明确列出。请注意画面覆盖整台显示器，可能包含弹窗、聊天内容和密码，授权前请关闭敏感窗口。

## 运行方式

在手机「工作台」选择已授权的主设备，进入「实时屏幕」，点按目标显示器。双指或双击可缩放画面。观看界面底部可切换画质、进入全屏或结束观看。在后台或失去活跃状态时，App 会清除显示的帧并停止接收。回到前台需要重新点按观看。

- 手机通过 HTTPS 读取显示器编号、分辨率和主屏标记，选择显示器后通过同一份证书指纹保护的 WSS 接收 JPEG 帧。
- 节省流量、均衡、清晰三档最长边分别限制在 768、1280、1920 像素，最高分别为 3、6、8 帧每秒。实际流畅度受网络、屏幕变化和设备性能影响。
- 每个节点同时只允许一路观看。服务端不保存录屏文件，发送拥堵时只排队最新一帧。结束连接、授权撤销或采集器异常后终止子进程。
- `swift test --package-path mac` 检查合成 JPEG 编码与尺寸。Python 测试使用独立的测试进程验证权限、数据上限、断开与清理，不访问桌面。实际 Mac 系统授权、屏幕锁定、多显示器和长时间观看需要单独验收。
- `ScreenTests.testSyntheticWSSFrames` 是可选模拟器检查。仅接受名为 `ScreenTest`、地址为回环地址、只授予 `screen` 的一次性测试节点，使用 `WorkspaceScreenTest.json` 邀请。测试源的显示器编号为 42，交替输出 480 × 300 的两种纯色，不要对真实桌面运行该测试。
