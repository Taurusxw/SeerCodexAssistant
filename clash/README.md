# Clash 线路与时区套装

在助手顶部选择 Codex 或 Codex1，再选择“Clash 线路”，可使用两个候选：`ea-果冻 · 美国` 使用 VLESS，`高级专线美国 02` 使用 YToo 的 AnyTLS 节点。两个实例分别沿用 `.codex`、`.codex1` 中的账号、聊天记录及应用资料，并保存线路、出口 IP 和 IANA 时区。另一线路来源见 [365VPN 独立代理](../vpn365/README.md)。

## 选择与启动

打开启动页时直接显示保存的线路与时区，切换线路只保存选择。点击“检测套装”可核对出口并更新“配套时区”；也可直接启动所选实例，由启动过程检测出口，将代理与时区一并应用到模型后台和 Node 工具。检测失败时，状态区显示具体问题。

时区以实际出口为准。美国节点会按检测结果匹配洛杉矶、纽约等时区，保存的关联在启动前重新核验。切换套装在下次启动时生效，正在运行的实例保持本次启动所用的线路。

## 配置来源与独立代理

`presets.json` 定义两个候选的节点名称、配置名称和协议。`catalog.py` 从 Clash Verge 的当前配置及已保存本地配置中只读定位节点，并将公开的线路与时区关联保存在各实例的 `clash-runtime\environments.json`。默认 Codex1 对应 `%USERPROFILE%\.codex1\clash-runtime`。

`proxy/runtime.py` 统一管理各来源的代理会话；本目录的 `runtime.py` 和 `suites.ps1` 保留原调用入口。Clash 来源调用已安装 Clash Verge 的 `verge-mihomo.exe`，为所选节点运行单独的代理内核。内核只监听随机分配的 `127.0.0.1` 端口，按助手的 [统一分流规则](../proxy/README.md) 选择直连或所选节点，TUN 和控制接口关闭。节点变化只改变代理出口，全部线路沿用同一套规则。

节点认证参数经标准输入传给内核，命令行、生成配置文件和日志中均不保存这些参数。Mihomo 的标准输入配置入口见 [官方启动代码](https://github.com/MetaCubeX/mihomo/blob/Meta/main.go)。

准备阶段由启动脚本持有代理会话，启动成功后转交给所选实例的窗口进程。窗口退出、准备失败或显式取消时，监督进程关闭其 Windows Job，停止本次生成的代理进程并清理会话目录。其他实例、Clash 的全局选择及系统时区沿用原配置。

## 依赖与验证

Python 使用助手专属的 `D:\Anaconda\envs\CodexAssistant` 环境，由 `strict-network/.venv/pyvenv.cfg` 中的 `executable` 统一绑定。依赖版本见 [Python 依赖](../maintenance/python-requirements.txt)。Mihomo 内核从已安装 Clash Verge 的目录读取。

```powershell
python -X utf8 -B clash/test_runtime.py
powershell.exe -NoProfile -NonInteractive -STA -ExecutionPolicy Bypass -File test-launcher-ui.ps1
.\start-codex1.ps1 -EnvironmentId ea-us
.\start-codex1.ps1 -EnvironmentId ytoo-us-02
```

前两项检查节点匹配、时区关联、独立端口、认证参数边界、进程归属和界面交互。后两项检测真实线路并验证应用启动参数，完成后关闭检测用代理；加上 `-Start` 才打开默认 Codex1 窗口。其他实例使用 `-ProfileDir <资料目录>` 指定。
