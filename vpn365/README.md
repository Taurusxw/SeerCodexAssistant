# 365VPN 独立代理

助手使用本机 `C:\Program Files\365VPN` 下已验证的 `365vpn.dll` 或 `core.dll` 按地区建立独立代理。先在 365VPN 客户端登录并刷新线路，再打开助手，选择 Codex 或 Codex1，将“线路来源”设为“365VPN”，选定地区后启动所选实例。原客户端可以保持断开；账号缓存过期时需回原客户端刷新。两个实例分别保留自己的账号与会话资料。

地区来自当前登录账号的本地缓存。助手按地区调用内核，由内核选择该地区的线路；目前这台电脑可读取 38 个地区。点击检测或启动时，会检测实际出口、核对国家并匹配 IANA 时区，线路和时区分别保存在所选实例中。更换运行中实例的地区，需先关闭该实例再启动。

打开助手时直接显示上次保存的地区目录和时区，切换地区只保存选择。点击“刷新线路”重新读取完整地区目录。每次检测或启动时，由 SDK 核对所选地区和账号状态，再检查真实出口；该过程直接准备所选来源。

## 进程与资料归属

`proxy/runtime.py` 统一持有代理会话的 Windows Job。`vpn365/worker.py` 在单独进程中加载已安装的内核，使用所选实例的 `clash-runtime\sessions\<会话编号>` 作为私有资料目录，`APPDATA`、`LOCALAPPDATA`、`PROGRAMDATA` 也指向该目录内。内核以 `global` 模式连接所选地区，在随机分配的上游端口监听本机回环地址。助手要求 `127.0.0.1` 可用，也允许同一端口上的 `::1` 监听；对外地址和其他端口会被拒绝。

应用连接前方另一个独立的 Mihomo 端口，执行与 Clash 来源相同的 [统一分流规则](../proxy/README.md)。本机、内网、国内地址和指定下载直接访问目标，代理请求才进入 365VPN 上游。两个进程属于同一个 Job，随当前实例一并回收；两种来源均需要已安装 Clash Verge 的内核和国家数据库。

准备阶段由启动脚本持有会话，启动成功后交给所选实例的窗口进程。准备失败、取消或窗口退出时，监督进程结束本次 Job 并删除会话资料。每个实例使用自己的端口、进程和时区。原 365VPN 客户端、系统代理、TUN、Clash 选择和 Windows 系统时区保持原样。

原服务监测的默认端口 `57777` 及 `%PROGRAMDATA%\365VPN\port` 中的端口均排除在分配范围外。运行中若全局端口改为当前私有端口，该私有代理会停止。助手不调用原客户端的系统代理或 TUN 控制入口。

原登录缓存只读载入，经标准输入传给 worker。SDK 要求的加密缓存写入当前私有目录，并通过带 `FILE_FLAG_DELETE_ON_CLOSE` 的 Windows 文件句柄持有；worker 即使被终止，系统也会删除该输入缓存。地区查询使用单独的临时 UUID 目录并自行清理。命令行、公开候选、就绪记录和日志均不写入登录凭据。

## 内核兼容与依赖

2026 年 12 月 14 日使用 365VPN 26.12.14 的已签名 Windows x64 安装包，在隔离目录验证了 `365vpn.dll`。助手读到 38 个地区，美国和日本独立代理可同时运行。两条线路的出口国家、官方模型端点的 HTTP 连通性和 WebSocket 握手均通过检查。验证期间沿用原客户端的登录状态，系统代理、TUN 和原有会话保持不变。

2026 年 12 月 1 日验证了 365VPN 26.11.30。助手读取到 38 个地区。美国和日本的独立代理可同时运行，出口时区分别为 `America/Los_Angeles` 和 `Asia/Tokyo`。主 Codex 和 Codex1 的线路检测均通过官方端点的 HTTP 连通性和 WebSocket 握手检查。临时代理按会话归属回收。

2026 年 11 月 29 日验证了 365VPN 26.11.27。原客户端默认端口 `57777` 的美国出口通过了 HTTPS 检测。助手的美国和日本代理同时连通，出口时区分别为 `America/Los_Angeles` 和 `Asia/Tokyo`。临时会话按实例归属回收。主 Codex 和 Codex1 通过美国线路访问官方模型端点，HTTP 可达，WebSocket 握手通过。

`compatibility.json` 按文件名记录已验证 DLL 的 SHA-256 和 SDK 启动版本。26.11.27、26.11.30 和 26.12.14 使用 `365vpn.dll` 的 `v365_StartProxy` 启动私有代理。26.11.23 原版内核和 26.11.9 客户端搭配的 26.10.11 内核使用 `core.dll` 的 `Connect` 入口。助手会优先检查 `365vpn.dll`，检测到未验证的版本时暂停使用该线路来源。安装新版或更换 DLL 后，线路目录会重新生成。

手动更新原客户端前，先在“Chat 接入”页点击“停止接入”，再完全退出使用此来源的 Codex、Codex1 及各自后台，最后退出 365VPN 客户端。Chat 接入有自己的独立线路，关闭助手窗口或 365VPN 主窗口后仍可能持有 DLL。

`Get-CodexAssistantPython` 从 `strict-network/.venv/pyvenv.cfg` 读取本机助手的 Python 解释器。`sdk.py` 管理 SDK 接口、端口和缓存，`catalog.py` 向界面提供地区、状态及线路时区关联。`proxy/providers.py` 选择代理来源，`proxy/ui.ps1` 管理来源与地区选择。[Python 依赖](../maintenance/python-requirements.txt)

## 验证入口

```powershell
. .\launcher-core.ps1
$python = Get-CodexAssistantPython
& $python -X utf8 -B vpn365/test_sdk.py
& $python -X utf8 -B proxy/test_runtime.py
& $python -X utf8 -B vpn365/test_live.py
powershell.exe -NoProfile -ExecutionPolicy Bypass -File instances/test-profile-launch.ps1 -EnvironmentId 365vpn-us
```

前两项使用虚拟缓存和测试进程。`test_live.py` 使用当前登录缓存，同时建立美国、日本两个私有代理，验证出口、不同端口、归属退出及全局配置保持原样，结束后回收测试会话。最后一项以临时实例资料和实例登记文件执行已安装 Codex 的无窗口启动预检；它复用已验证代码缓存，缺少缓存时停止，不导入真实账号或打开 Codex 窗口。
