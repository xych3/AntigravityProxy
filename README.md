# AntigravityProxy

AntigravityProxy 是 Windows 上的 Antigravity 前台启动器。它把 Electron 和支持代理环境变量的后台组件接到同一个本机 HTTP 代理，持续检查上游连通性，并显示流量统计和断线恢复记录。

```text
Antigravity / language_server
             │ HTTP 代理或 HTTPS CONNECT
             ▼
      127.0.0.1:18089
             │ 本机 TCP 字节转发
             ▼
      127.0.0.1:10808
             │ 用户已有的 HTTP / mixed 代理
             ▼
         外部服务
```

启动器使用 Electron 代理参数和进程级 `HTTP_PROXY`、`HTTPS_PROXY`、`ALL_PROXY`。回环地址保留给应用内部 RPC 和登录回调。中转只绑定 IPv4 回环地址，按原样转发 TCP 字节。HTTPS 证书验证由执行请求的客户端完成。

## 准备与启动

- Windows、Windows PowerShell 5.1、Microsoft Defender 防火墙，以及已安装的 Antigravity 桌面版。
- 一个可用的本地 HTTP 代理。默认端口为 `10808`。如果代理端口同时支持 HTTP 和 SOCKS，启动器使用 HTTP 接口。其他工具也可以共用这一端口。
- 当前防火墙配置允许本地应用规则。首次安装和规则修复时，Windows 会请求管理员授权。Antigravity 在启动器所属的账户下以普通权限运行。

先启动上游代理，再从仓库目录双击 [Start-AntigravityProxy.cmd](Start-AntigravityProxy.cmd)，或在 PowerShell 运行：

```powershell
.\Start-AntigravityProxy.cmd
```

保持窗口打开。`[FIREWALL]` 表示应用出站规则已通过检查，`[CONNECTED]` 表示上游端到端 HTTPS 探测成功，`[APP]` 表示应用进程已启动。正常退出 Antigravity 后，前台脚本随之停止。也可用 Ctrl+C 停止本地中转，此时仍打开的应用需要正常退出后再用脚本启动。

### 关窗与后台进程

双击启动时，如果已有 Antigravity 窗口，脚本会等你关闭它。关闭启动器打开的窗口时也会检查后台进程。只要匹配的进程已经正常结束，启动器就会继续启动或退出。若还有残留，前台会列出进程名和 PID。输入 `EXIT` 并回车，才允许结束这批进程。进程必须属于当前账户和 Windows 会话，并来自同一安装目录。确认时如果窗口已重新打开，或出现新的进程，脚本会取消该次清理。

直接回车会保留后台进程。若在启动前取消，脚本会结束本次启动。若在应用关窗后取消，脚本会维持当前代理，直到进程自然退出或你按 Ctrl+C。

命令行也可以让脚本在确认上游可用后向现有应用窗口发出正常关闭请求：

```powershell
.\Start-AntigravityProxy.cmd -RestartExisting
```

如果出现保存提示，请在应用里处理。应用有 20 秒完成退出。无主窗口的残留进程只等 2 秒。只有在应用卡死或仅剩后台进程，并确认没有要保存的工作时，才使用：

```powershell
.\Start-AntigravityProxy.cmd -ForceRestartExisting
```

此选项会先尝试正常退出，再结束当前账户、当前 Windows 会话、同一安装路径下仍在运行的 Antigravity 进程。已有启动器仍在运行时，先使用原窗口。

## 配置

[proxy.config.json](proxy.config.json) 是可提交的通用配置。将它复制为 `proxy.local.json` 后，可在本机改安装路径、端口和探测地址。启动器默认优先读取 `proxy.local.json`，否则读取通用配置。指定 `-ConfigFile` 会使用指定文件。每份配置都需要包含下表列出的全部字段。

```powershell
Copy-Item .\proxy.config.json .\proxy.local.json
.\Start-AntigravityProxy.cmd -ConfigFile .\proxy.local.json
```

| 配置 | 默认值 | 用途 |
| --- | --- | --- |
| `AppExe` | `%LOCALAPPDATA%/Programs/antigravity/Antigravity.exe` | 应用绝对路径，支持展开 Windows 环境变量。 |
| `UpstreamHost` | `127.0.0.1` | 已有 HTTP 代理的回环地址。也支持 `localhost` 和 `::1`。 |
| `UpstreamPort` | `10808` | 上游代理的 HTTP 端口。 |
| `ListenPort` | `18089` | 启动器的本机中转端口，必须和上游端口不同。 |
| `ProbeUrl` | `https://www.gstatic.com/generate_204` | 经上游访问的公开 HTTPS 地址。请使用无需登录、无查询参数的探测页。 |
| `ExpectedHttpStatus` | `204` | 判定正常所需的 HTTP 2xx 状态码。 |
| `ProbeTimeoutSeconds` | `6` | 单次探测超时。 |
| `HeartbeatIntervalSeconds` | `10` | 在线时的探测间隔。 |
| `RetryIntervalSeconds` | `5` | 探测失败后的重试间隔。 |
| `StatisticsIntervalSeconds` | `30` | 前台统计的刷新间隔。 |
| `LogMaxBytes` | `5242880` | 运行日志上限，默认 5 MiB。 |
| `OutageLogMaxBytes` | `1048576` | 断线事件日志上限，默认 1 MiB。 |

端口、状态码、时长和容量均用 JSON 整数。旧版使用 `SshProxyConfig` 时，从新模板复制一份配置，只填写已有代理的本地监听地址和端口即可。

## 连通性与日志

探测失败后，中转仍监听同一端口，并按重试间隔探测上游。上游恢复时，新连接会继续经过原来的代理地址。已失败的请求需要由应用重新发送。启动前尚未连通的等待会写运行日志。一旦成功连通，后续从检测到失联到确认恢复的区间会记录为一次事件。

运行日志与前台代理状态一致。统计包含累计接收连接数、当前活跃连接数、中转错误数、收发流量及在线时长。上传和下载分别按 1024 进制自动显示为 B、KiB、MiB 或 GiB，例如 `upload=15.8 KiB, download=2.50 MiB`。收发量按 TCP 字节累计，包含代理协议开销。探测直接经过上游，其字节数不计入应用流量。

| 位置 | 内容 |
| --- | --- |
| `logs/antigravity-proxy.log` | 启动、检查、重试、恢复和定期统计。 |
| `logs/outages.jsonl` | 每次已恢复的断线一条 UTF-8 JSON，包含 UTC 时间、持续时间、失败原因和重试次数。 |
| `%APPDATA%\Antigravity\logs\main.log` | Antigravity 自己记录的应用诊断。 |

代理日志到达上限时会淘汰最早的完整记录。脚本将 Antigravity 的已知 WSL 缺失报错合并成一次前台提示，其他应用诊断照常显示。完整 WSL 诊断可在 Antigravity 的原生日志中查看。代理运行日志只记录转发状态及统计。

如需把日志存到仓库外，请指定本机目录：

```powershell
.\Start-AntigravityProxy.cmd -LogDirectory "$env:LOCALAPPDATA\AntigravityProxy\logs"
```

仓库中的 `logs/`、`*.local.json`、常用本机环境配置和密钥文件后缀已加入 Git 忽略规则。个人安装路径放在本地配置，连接凭据保留在现有代理工具。启动器只接收回环地址和端口，无需读取 SSH 配置、账户信息或私钥。代理日志和应用原生日志应作为本机诊断文件处理。

## 防火墙与代理范围

启动器在 Windows 防火墙的 `AntigravityProxy Direct Egress` 规则组中，为安装目录里的可执行文件和应用更新器按路径阻断非回环出站。应用使用本机中转访问外部服务。组件若绕过代理尝试直连，会被对应规则阻断。规则在脚本退出后仍然生效，应用升级后的新增可执行文件会在下次脚本启动时检查和补齐。

应用自己使用的外部浏览器、系统 DNS 服务、WSL 和安装目录以外的任意程序由各自的联网配置控制。端口转发提供 HTTP 代理连接，外部 UDP 以及透明代理由上游产品或系统网络方案处理。上游代理仍使用其自身的分流和解析规则。

需要撤销时，先退出应用，再在管理员 PowerShell 中运行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Proxy.Firewall.ps1 -Mode Remove
```

此命令只移除本工具创建的防火墙规则组。再次使用启动器时会重新检查并申请安装。

## 排查

```powershell
.\Start-AntigravityProxy.cmd -Check
```

`-Check` 输出安装路径、回环中转地址、上游探测结果和防火墙状态，适用于运行前和运行中。这个检查只读，不启动应用，任何检查失败都会返回非零退出码。

| 现象 | 处理方法 |
| --- | --- |
| 持续出现 `[RETRY]` | 确认上游代理已启动、端口提供 HTTP 或 mixed 接口，并能访问配置中的 HTTPS 探测页。 |
| 中转端口绑定失败 | 确认只运行了一个启动器实例，也可在本地配置更换 `ListenPort`。Windows 可能需要等待旧 TCP 连接释放。 |
| 防火墙检查失败 | 使用正确的应用安装路径，检查本机防火墙策略并完成 UAC 授权。用 `-NoElevation` 可在缺少有效规则时直接退出。 |
| 日志提示 WSL 未安装 | Antigravity 会继续使用本机 Windows 环境。需要 WSL 的工作负载由应用的 WSL 设置单独管理。 |

## 开发与测试

启动器的 PowerShell 代码依赖 Windows 自带的 PowerShell 5.1、.NET Framework 和 NetSecurity。C# 源码由 `Add-Type` 按需编译，无需单独安装编译工具链。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Unit.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Integration.ps1
```

- `Unit.ps1` 离线检查脚本语法、C# 编译、配置校验、UTF-8 日志裁剪和应用输出。Windows CI 运行此项，无需安装 Antigravity、启动上游代理或取得管理员权限。
- `Integration.ps1` 需要已启动的本机 HTTP 代理、可访问的探测地址及 Windows 自带的 `curl.exe`。它用独立端口模拟断线并验证转发、重试及单条恢复事件。指定 `-ConfigFile` 可使用不同的本地代理配置。
