# 私网连接与 Clash TUN 共存

## iPhone 首次连接

手机和节点需要先加入同一个 Tailscale 网络。配对地址使用数字 IP，iOS 可能在第一次请求时询问是否允许 App 联网。选择允许使用当前网络，若之前拒绝过，可从系统设置中找到 Workspace 修改无线数据权限。

设备使用独立的自签名证书。按 [Apple 关于数字 IP 的说明](https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity/nsallowslocalnetworking)，iOS 17 起需显式配置相应网段。工程的 [Transport.plist](../ios/Transport.plist) 只为 `100.64.0.0/10` 设置信任评估例外。这个地址段也可能用于运营商网络，不能凭地址判断对方身份。

手机只接受格式严格的 HTTPS 节点地址，拒绝重定向。网络层最低 TLS 1.2，证书须精确匹配单次邀请包含的 SHA-256 指纹，并由系统核验有效期和主机身份。不需要把证书安装到系统。App Store 审核需解释[这项例外](https://developer.apple.com/documentation/bundleresources/information-property-list/nsexceptionallowsinsecurehttploads)的用途。测试时要同时核对错误指纹被拒绝、正确指纹获准。

## 扫码时已有同地址的设备

iPhone 第 39 版起，手机先检查地址和端口，再发送配对请求。证书相同会提示已配对。证书不同会列出已有设备名称和指纹，暂停配对，保留已有记录。这个检查发生在使用一次性配对码之前。相同电脑上使用不同端口的服务可以分别配对。

如果之前已经保存两份同地址的配对，手机仍按各自的证书验证。离线记录会提示「同地址需核对」。先查看在线记录的设备、权限和指纹。电脑端请使用[原节点目录](desktop.md#打开原节点目录)，不要用空目录重新生成身份。需要增加权限时，在电脑端调整原手机的授权。

## 已配对的电脑离线

iPhone 第 31 版起，Workspace 在前台收到 iOS 的可用网络变化后，等待约 0.75 秒合并连续变化，再提前查询每台已配对设备。每台设备单独刷新。正在读数据的设备会在本次读取结束后再查一次。退出前台后停止监听。换网不会重新提交任务、批准操作、替换证书或自行开关 VPN。

系统网络可用并不保证某台电脑在线。若切换 Tailscale 后系统没有报告可识别的变化，App 仍按原周期检查，也可以手动重连。只有通过原配对和证书校验后，手机才会更新设备状态和已授权的会话。

从 iPhone 第 22 版起，可在「设备 → 设备详情」或「工作台」点「重新连接」。手机只会用当前配对重新查询这台设备，不会重新发出任务或授权。其他设备仍可独立接收请求。

从 iPhone 第 24 版起，在「设备 → 设备详情 → 核对原配对」查看手机保存的地址、证书指纹首尾各 12 位和手机标识末六位。这些信息离线时也能查看。电脑端第 7 版可[打开原节点目录](desktop.md#打开原节点目录)并在启动前核对指纹。第 12 版还可以[记住原目录](desktop.md#下次直接核对原目录)，在连接前核对标识末六位。如果任何一项不同，先保留现有配对，检查是否选错设备或目录。

| 手机上的提示 | 先检查什么 |
| --- | --- |
| 连不上这台设备的 Workspace 服务 | 核对「设备详情」里的地址和端口。电脑上用原数据目录启动 Workspace，若使用桌面窗口启动服务，请保留该窗口。 |
| 设备响应超时 | 检查设备是否休眠、两端是否在线，以及 Tailscale 能否互通。若电脑空闲一段时间后才断开，可在电脑端[临时阻止自动睡眠](desktop.md#临时阻止电脑自动睡眠)。 |
| 设备证书或身份不匹配 | 停止操作，在原设备上核实身份和证书变化。 |
| 授权已撤销 | 先向设备所有者确认是否需要重新授权。 |

网络暂时中断时可以保留已有配对和钥匙串凭据。离线状态下，设备详情列出上次连接时的权限，恢复连接后以设备当前授权为准。

## 直接连接

在同一 Tailscale 网络中，设备服务默认只监听本机的 Tailscale IPv4 地址。手机按单次邀请码中的地址和证书指纹配对，日常通信不需要通过 MagicDNS 解析设备名称。

当现有的 TUN 服务负责公网流量、DNS 和代理出口时，可以仅在运行 Tailscale 的本机关闭「使用 Tailscale DNS」和「使用 Tailscale 子网路由」。先记下原值。以下命令适用于不依赖其他设备发布的子网和内部域名的机器。使用子网路由、企业 DNS 或出口节点时，请先确认实际依赖。

```sh
tailscale set --accept-dns=false --accept-routes=false
```

不要改变已有代理、Wi-Fi DNS 或路由表。分别检查普通网络、代理和 Tailscale 的私网连接。macOS 上的接口编号可能因机器或重启而不同。

```sh
scutil --dns
route -n get 1.1.1.1
route -n get "$HOST_TAILSCALE_IP"
tailscale ping --c=1 "$HOST_TAILSCALE_IP"
```

- 先记录原有公网路由与 DNS，再比较两种服务同时运行时的结果。检查常用网站和代理的本地监听端口。
- 访问设备的 Tailscale IP 应通过 Tailscale 自己的接口。存在中继时仍可以通过真实 API 认证和读取状态来验证是否可用。
- 出现异常时可执行 `tailscale down` 断开本机 Tailscale，保留原有 TUN。恢复偏好时按之前记录的值设置对应选项。

参考 [Tailscale CLI](https://tailscale.com/docs/reference/tailscale-cli/up) 和 [Tailscale 与其他 VPN 共存](https://tailscale.com/docs/reference/faq/other-vpns)。

## 可选的私网转发

工作电脑也可只监听回环地址，由已加入 tailnet 的受信任 VPS 转发固定端口。VPS 上必须禁止 SSH 转发端口监听公网。本示例要求 SSH 服务的 `GatewayPorts` 为 `no`，且后面的两个端口空闲。先确认 VPS 上的防火墙与 tailnet 访问控制仅允许受信任的设备。

在工作电脑初始化一个新节点。首次只启用会话目录，按需要再配置项目和权限。

```sh
python -m device init --role primary --name workstation --via-host "$HOST_TAILSCALE_IP" --port 17444 --project "$PROJECT_DIR"
python -m device serve
```

在另一终端通过已有的 SSH 身份连接 VPS，保持该会话打开。

```sh
ssh -o ExitOnForwardFailure=yes -R 127.0.0.1:27444:127.0.0.1:17444 "$VPS" \
  'tailscale serve --tcp=17444 tcp://127.0.0.1:27444'
```

这条链路使用 [Tailscale Serve 的 TCP 转发](https://tailscale.com/docs/reference/tailscale-cli/serve)，只发布到私网，TLS 仍在工作电脑终止。不要开启 Funnel。确认 VPS 的 27444 端口仅绑定回环接口后，再在电脑上运行 `python -m device invite --grants sessions`，用手机核对指纹并配对。停止使用时退出该会话、核实转发端口已关闭并停止本机测试节点。
