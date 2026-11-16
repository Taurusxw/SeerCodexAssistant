# 365VPN 独立代理

助手通过本机 `C:\Program Files\365VPN\core.dll` 按地区建立独立代理。先在 365VPN 客户端登录并刷新线路，再打开助手，选择 Codex 或 Codex1，将“线路来源”设为“365VPN”，选定地区后启动所选实例。原客户端可以保持断开；账号缓存过期时需回原客户端刷新。两个实例分别保留自己的账号与会话资料。

地区来自当前登录账号的本地缓存。助手按地区调用内核，由内核选择该地区的线路；目前这台电脑可读取 38 个地区。点击检测或启动时，会检测实际出口、核对国家并匹配 IANA 时区，线路和时区分别保存在所选实例中。更换运行中实例的地区，需先关闭该实例再启动。

打开助手时直接显示上次保存的地区目录和时区，切换地区只保存选择。点击“刷新线路”重新读取完整地区目录。每次检测或启动时，由 SDK 核对所选地区和账号状态，再检查真实出口；该过程直接准备所选来源。

## 进程与资料归属

`proxy/runtime.py` 统一持有代理会话的 Windows Job。`vpn365/worker.py` 在单独进程中加载已安装的内核，使用所选实例的 `clash-runtime\sessions\<会话编号>` 作为私有资料目录，`APPDATA`、`LOCALAPPDATA`、`PROGRAMDATA` 也指向该目录内。内核以 `global` 模式连接所选地区，在随机分配的上游端口监听本机回环地址。助手要求 `127.0.0.1` 可用，也允许同一端口上的 `::1` 监听；对外地址和其他端口会被拒绝。

应用连接前方另一个独立的 Mihomo 端口，执行与 Clash 来源相同的 [统一分流规则](../proxy/README.md)。本机、内网、国内地址和指定下载直接访问目标，代理请求才进入 365VPN 上游。两个进程属于同一个 Job，随当前实例一并回收；两种来源均需要已安装 Clash Verge 的内核和国家数据库。

准备阶段由启动脚本持有会话，启动成功后交给所选实例的窗口进程。准备失败、取消或窗口退出时，监督进程结束本次 Job 并删除会话资料。每个实例使用自己的端口、进程和时区。原 365VPN 客户端、系统代理、TUN、Clash 选择和 Windows 系统时区保持原样。

原服务监测的默认端口 `57777` 及 `%PROGRAMDATA%\365VPN\port` 中的端口均排除在分配范围外。运行中若全局端口改为当前私有端口，该私有代理会停止。助手不调用原客户端的系统代理或 TUN 控制入口。

原登录缓存只读载入，经标准输入传给 worker。SDK 要求的加密缓存写入当前私有目录，并通过带 `FILE_FLAG_DELETE_ON_CLOSE` 的 Windows 文件句柄持有；worker 即使被终止，系统也会删除该输入缓存。地区查询使用单独的临时 UUID 目录并自行清理。命令行、公开候选、就绪记录和日志均不写入登录凭据。

## 内核兼容与依赖

当前使用 26.11.9 原客户端和 26.10.11 兼容内核。26.11.9 内核在原客户端默认端口 `57777` 下读取缺失的 `config.yaml`；补入测试配置后，该端口的 UDP 监听又被本机 Windows 保留范围拦截。恢复升级前内核后，原客户端“美国／智能分流”、美国实际出口和 HTTPS 访问均已通过验证。

`compatibility.json` 保留客户端版本 26.11.9，并固定已恢复 `core.dll` 的 SHA-256 和 `Connect(tag, mode, port)` 调用约定。内核变化时停止此来源，兼容验证通过后再更新记录。后续安装原客户端更新会覆盖此兼容内核，需同时验证原客户端默认连接和助手独立线路。项目直接读取已安装的 DLL，不附带分发该文件。

手动更新原客户端前，先在“Chat 接入”页点击“停止接入”，再完全退出使用此来源的 Codex、Codex1 及各自后台，最后退出 365VPN 客户端。Chat 接入有自己的独立线路，关闭助手窗口或 365VPN 主窗口后仍可能持有 DLL。

Python 使用助手专属的 `D:\Anaconda\envs\CodexAssistant` 环境，由 `strict-network/.venv/pyvenv.cfg` 统一绑定，依赖版本见 [Python 依赖](../maintenance/python-requirements.txt)。`sdk.py` 管理本机 SDK 接口、端口和缓存；`catalog.py` 仅向界面提供地区、状态及线路时区关联；`proxy/providers.py` 选择代理来源，`proxy/ui.ps1` 管理来源与地区选择。

## 验证入口

```powershell
python -X utf8 -B vpn365/test_sdk.py
python -X utf8 -B proxy/test_runtime.py
python -X utf8 -B vpn365/test_live.py
powershell.exe -NoProfile -ExecutionPolicy Bypass -File instances/test-profile-launch.ps1 -EnvironmentId 365vpn-us
```

前两项使用虚拟缓存和测试进程。`test_live.py` 使用当前登录缓存，同时建立美国、日本两个私有代理，验证出口、不同端口、归属退出及全局配置保持原样，结束后回收测试会话。最后一项以临时实例资料和实例登记文件执行已安装 Codex 的无窗口启动预检；它复用已验证代码缓存，缺少缓存时停止，不导入真实账号或打开 Codex 窗口。
