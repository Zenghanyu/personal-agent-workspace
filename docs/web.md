# 授权项目的网页预览

在电脑端显式选定服务或项目，并给目标 iPhone 单独授予 `preview`。手机在「工作台 → 网页预览」选择服务，无需在公网暴露开发端口。

```sh
# 固定目标为本机回环地址的 HTTP 服务
python -m device web add Dashboard 5173
# 也可以只对一处已经登记的项目开启开发服务发现
python -m device web discover MyProject
python -m device web list
# 重启 Workspace 节点应用配置，再为目标手机授权
python -m device invite --grants preview
```

已有配对可使用 `set-grants`，请在完整原权限列表中补上 `preview`。取消单个服务或项目用 `python -m device web remove NAME` 后重启节点。紧急情况先移除配对的 `preview` 权限。

自动发现只读取当前系统用户在选定目录运行的已知 Web 进程的监听信息，例如 Vite、Django、Rails、Uvicorn 和 Python http.server。进程重启或目录变化时原来的发现记录失效，请下拉刷新。系统限制读取进程信息时，可使用固定端口。固定端口的授权会覆盖将来占用该端口的服务，停用项目时应及时移除授权。

本功能用于预览可信项目。仅允许发往该服务的 GET 请求，忽略上游重定向、身份认证和 Cookie，每个资源最大 4 MiB。应避免授权包含敏感数据、管理接口或会通过 GET 修改状态的后台服务。WebKit 使用独立的非持久存储，默认关闭脚本。页面右上角可为当前预览启用脚本，外部资源、弹窗、表单提交和实时热重载会受限。源站应能在根路径下提供自包含资源。

模拟器测试使用名为 `web-fixture` 的临时目录，其中有独立的静态页面与样式文件。只在回环节点产生 `WorkspaceWebTest.json` 邀请。检查加载、样式、脚本开关与站内跳转，并核对源站日志未收到外部地址的资源请求。
