# 只读运行状态

节点和配对均需明确开启 `monitor`。已有配对、默认邀请码和普通终端权限都不会自动增加这项能力。打开「设备 → 选择设备 → 运行状态」或「工作台 → 运行状态」。

## 电脑端配置

以下命令使用默认服务目录。自定义目录时，在子命令前添加 `--home <节点目录>`。

```sh
python -m device monitor enable
python -m device monitor service 网站 nginx
python -m device monitor user-service 用户服务 example.service
python -m device monitor container 任务队列 workspace-worker
python -m device monitor log 工作摘要 worker.log
python -m device monitor list
```

按需选用各个来源。第二个参数是手机显示的名称，最后一个参数由节点所有者在本机指定。

- Linux 的 service 和 user-service 分别使用系统与当前账号的 systemd 状态。macOS 可用 user-service 查看当前账号的 launchd 标签。
- Docker 仅查询本机 Unix 套接字。缺少 CLI、未运行、权限不足或未匹配到名字时显示「未获取状态」。不会为查询申请额外系统权限。
- log 只接受当前账号拥有的 `monitor-logs` 目录里的独立 .log 普通文件。目录权限 0700，文件权限 0600。拒绝符号链接、硬链接和管道。请只导出专为手机整理的日志。节点截去超长行，并隐藏一部分常见密钥、网址和认证行，无法保证隐藏所有敏感信息。

修改配置后重启此节点。在本机为指定手机签发含 monitor 的邀请，或先用 `python -m device clients` 核对原配对，使用 `set-grants` 在其完整权限清单中追加 monitor。`set-grants` 会替换该配对的完整清单。移除该项立刻停止此配对的后续读取。使用 `monitor remove 工作摘要` 删除一个来源，或用 `monitor disable` 清除全部来源并停用监测，再重启生效。日志文件会保留在电脑端。

## 在手机上使用

- 只采样运行 Workspace 的系统账号下可读的进程。只显示 CPU 与驻留内存各自排名前 20 的进程，回复不包含命令参数、环境变量或可执行文件路径。
- 打开页面后约每 15 秒采样，支持下拉刷新。节点在 3 秒内复用同一份采样。日志只在点开或手动刷新时读取，每次至多取最后 32 KiB、80 行、每行 320 个字符。
- 当已配对的智能体主机在线时，可点「请助手分析」预览。只有点「发送摘要」才会向助手发起一段新对话，只含固定的诊断问题和资源统计数字。日志、进程名、设备名、项目及服务标签不会进入请求。助手处理的数字摘要和回答会像普通对话一样保存在主机的任务历史中。
- 监测接口无停止进程、运行命令或重启服务的操作。处理问题需通过另行授权的能力发起。
