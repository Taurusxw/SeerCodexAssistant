# 雪花Codex助手：进程代理候选版

这个入口将 `.codex1` 桌面进程及其子进程放入一个 Windows Job，通过 WinDivert 捕获该进程组的单播 TCP/UDP，再转到本次选择的 Cockpit 代理。Codex 和工具保持普通用户权限，只有数据包过滤器需要管理员权限。

候选版已通过临时配置下的兼容测试，尚未替换正在运行的 v4。当前配置为 `127.0.0.1:54770`、`America/Los_Angeles`；Python、Node 和无界面 Edge 测得的公网出口均为 `38.65.95.74`。

## 启动

保持 Cockpit 账号代理运行，先正常退出原来的 `.codex1` 窗口，再执行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File E:\Codex\AaSeerProject\SeerCodexAssistant\strict-network\start-codex1-candidate.ps1 -Start
```

省略 `-Start` 时只检查组件。启动参数沿用原启动器，支持 `-TimeZone` 和 `-ProxyAccountId`。更换 Codex 版本、代理端口或候选组件后，需要重新通过兼容检查才能启动。

“雪花Codex助手”桌面图标继续使用 v4 启动模式。恢复使用 v4 时，先退出候选窗口，再使用桌面图标。两个入口使用同一把启动锁，避免同时修改 `.codex1` 配置。

## 已实现的行为

- 桌面进程先以挂起状态创建，加入 Job、确认过滤器就绪后才恢复执行；子进程继承该 Job，禁止脱离。
- 该进程组的远程 TCP 通过指定 SOCKS5 代理转发，原始 TCP、Python、Node、Git 和浏览器均已验证。TLS 数据原样转发，无需安装解密证书。
- 该进程组直接发出的 UDP/53 查询转为代理内的 DNS over HTTPS；其他单播 UDP 被阻断。浏览器关闭 QUIC，使用 TCP。
- 本机工具之间的回环连接保留。已从 Cockpit、当前环境及 Windows 代理设置发现的其他本地代理端口，会转接到指定代理；指定端口需同时支持 HTTP 代理和 SOCKS5，当前 Cockpit 端口已验证。
- 指定代理连接失败时，请求失败，不回退直连。过滤器退出或监督进程退出时，会终止候选进程组；恢复执行前启动取消或失败时，恢复原运行配置。
- Node 时区及模型任务中的日期、时区沿用现有洛杉矶适配器。

## 当前覆盖边界

当前按 Job 内的进程归属捕获单播 TCP/UDP。普通回环通信、多播、ICMP、进程组之外的 Windows 服务代发请求，以及尚未识别的本地中转程序，仍在捕获范围之外。Windows 名称解析可能交给共享 DNS Client 服务，因此进程直接发送 DNS 的测试通过后，系统代发的 DNS 仍需单独处理。[Windows DNS 解析机制](https://learn.microsoft.com/en-us/windows-server/networking/dns/queries-lookups)

过滤器被强制结束时，监督进程收到退出事件后才终止 Job；这一路径存在事件传递间隔。现有测试验证了终止行为，尚未验证这一间隔内零数据包外泄。当前候选版还未达到“所有流量绝不直连”的完整要求。

已验证的是临时目录中的 Python、Node、Git、无界面浏览器和 Codex 本地模拟任务，以及真实 AppX 程序在挂起状态下加入 Job。现有账号的实际桌面会话尚未切换到候选版验收。涉及任意 UDP、局域网发现或系统服务代发网络请求的任务，需要按上述边界评估。

## 构建与验证

需要 Windows x64、Python 3.12、Rust/Cargo 和 MSVC 构建工具。已有 v4 版本适配器和 Cockpit 配置由原启动器读取。

```powershell
cd E:\Codex\AaSeerProject\SeerCodexAssistant\strict-network
.\build.ps1 -Python D:\Anaconda\envs\CodexAssistant\python.exe
.\.venv\Scripts\python.exe validate.py
```

`build.ps1` 使用独立的构建目录，不覆盖 v4 的运行二进制。`validate.py` 使用临时配置，不向真实模型发送测试消息；数据包测试会请求管理员权限。验证完成后，`.runtime/compatibility.json` 记录测试过的 Codex 版本、代理端口和组件指纹，启动入口核对该记录。

验证内容包括四项启动失败、取消及占用保护检查，八项数据包与故障保护检查，六项联网和任务兼容检查，以及 AppX 挂起启动检查。详细结果保存在记录引用的 `test-results` 文件中。

## 开源组件

过滤器基于 [mitmproxy_rs v0.12.15](https://github.com/mitmproxy/mitmproxy_rs/tree/v0.12.15)，固定提交 `a1ce1d9bfd35d3a593ace483015c9cbcd40ddff8`。本地修改见 `redirector.patch`，包括 Job 成员匹配、就绪通知、本地代理转接及退出处理。构建脚本会将上游源码检出到 `vendor/mitmproxy_rs` 并应用补丁。

Windows 重定向器按 LGPL-3.0-or-later 授权，使用上游随附的 WinDivert 2.2.2 驱动。运行目录保留驱动许可和上游许可；Python 依赖固定在 `requirements.txt`。本轮在这台电脑上核验了驱动的有效签名。
