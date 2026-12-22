# Windows 安装说明

已有 Windows 预览包时，完整解压后双击 `Workspace.exe`，按[电脑端图形配对](desktop.md)操作。源码版可双击项目根目录中的 `Workspace.cmd`。以下步骤适用于需要手工配置的用户。

Workspace 目前为开发预览，尚未完成 Windows 实机验收。以下步骤适用于已安装 Python 3.13 x64、Ruby、Tailscale 的 Windows 11 普通用户。请先在仓库根目录打开 PowerShell。

## 安装

```powershell
py -3.13 -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r device/requirements.txt -r device/windows-screen-requirements.txt
```

## 初始化

以下命令为主电脑开启终端和按次确认的屏幕观看能力。只在新节点执行一次。只想看屏幕时可省略 `--terminal`。

```powershell
.\.venv\Scripts\python.exe -m device init --role primary --name MyPC --terminal --windows-screen
```

## 启动服务

```powershell
.\.venv\Scripts\python.exe -m device serve
```

保留此窗口。再打开一个位于同一目录的终端执行邀请命令。

下面的配对命令只选一种。建议先用只读观看。

```powershell
.\.venv\Scripts\python.exe -m device invite --grants screen
```

如果需要操作终端，改用下面这一条命令。此权限允许手机以当前 Windows 系统用户身份执行任意命令，只授予你自己的可信手机。

```powershell
.\.venv\Scripts\python.exe -m device invite --grants screen,terminal
```

也可以只允许文件收发。要和上面的能力一起使用，请在同一条命令的权限列表里加上 `files,upload`。

```powershell
.\.venv\Scripts\python.exe -m device invite --grants files,upload
```

在 iPhone 上点「添加设备」，用 5 分钟内有效的一次性二维码配对，确认电脑名称和权限。每次观看都需在电脑端确认，最长 10 分钟。手机断开后 Windows 终端保留，结束会话或关闭服务会终止。

## 文件收发

在资源管理器地址栏输入 `%USERPROFILE%\.paw\deliveries`，把测试文件 `a.txt` 放进去。用 iPhone 在「工作台 → 成果文件」下载并核对内容，再从手机上传另一份 `b.txt`，回电脑打开核对。只需要从电脑下载时，可单独授予 `files`。

请使用本机 NTFS 上的私有目录，只放要分享的普通文件。避开共享目录、隐藏文件、链接与子目录。同名但内容不同的文件不会被覆盖。已经配对的手机不会自动获得新增权限。

## 核对与排错

在「工作台」选择这台电脑，打开「终端」并新建会话。输入下面的命令后，退回列表再进入同一个会话，输入第二行。看到 42 表示原来的 PowerShell 会话仍在运行。

```powershell
$workspaceTest = 6 * 7
Write-Output $workspaceTest
```

每个终端同时只允许一台手机输入。重连只回放最近 65,536 个字符的纯文本，无法完整恢复全屏程序的界面。撤销终端权限、结束会话或停止服务会关闭该终端和所属作业中的进程，不会撤回已完成的操作。要查看或撤销配对，在第二个窗口运行以下命令。请用要撤销的手机标识替换 CLIENT_ID。

```powershell
.\.venv\Scripts\python.exe -m device clients
.\.venv\Scripts\python.exe -m device revoke CLIENT_ID
```

确认邀请命令的 `--grants` 与手机信任级别一致。确认命令在仓库根目录执行，并使用 `.venv` 内的 `python.exe`。

若 `py` 找不到，核对已安装 Python 3.13 x64。若无法导入 `device`，确认已先完成安装且位于仓库根目录。若手机看不到设备，确认 iPhone 和 PC 使用同一 Tailscale 账号，并保持服务窗口运行。若二维码过期，重新执行 invite 命令。

不要修改 Tailscale 或 VPN 网络设置，也不要开放公网端口。
