# Clash 线路与时区套装

在助手顶部选择 Codex 或 Codex1，再选择“Clash 线路”，可使用两个候选：`ea-果冻 · 美国` 使用 VLESS，`高级专线美国 02` 使用 YToo 的 AnyTLS 节点。两个实例分别沿用 `.codex`、`.codex1` 中的账号、聊天记录及应用资料，并保存线路、出口 IP 和 IANA 时区。另一线路来源见 [365VPN 独立代理](../vpn365/README.md)。

## 选择与启动

打开启动页时直接显示保存的线路与时区，切换线路只保存选择。点击“检测套装”可核对出口并更新“配套时区”；也可直接启动所选实例，由启动过程检测出口，将代理与时区一并应用到模型后台和 Node 工具。检测失败时，状态区显示具体问题。

时区以实际出口为准。美国节点会按检测结果匹配洛杉矶、纽约等时区，保存的关联在启动前重新核验。切换套装在下次启动时生效，正在运行的实例保持本次启动所用的线路。

## 配置来源与独立代理

`presets.json` 定义两个候选的节点名称、配置名称和协议。`catalog.py` 从 Clash Verge 的当前配置及已保存本地配置中只读定位节点，并将公开的线路与时区关联保存在各实例的 `clash-runtime\environments.json`。默认 Codex1 对应 `%USERPROFILE%\.codex1\clash-runtime`。

`proxy/runtime.py` 统一管理各来源的代理会话。本目录的 `runtime.py` 和 `suites.ps1` 保留原调用入口。助手根据 Clash Verge 的内核设置选择正式版或 Alpha，为所选线路运行独立的 Mihomo 进程。内核只监听随机分配的 `127.0.0.1` 端口，按助手的 [统一分流规则](../proxy/README.md) 选择直连或所选节点，TUN 和控制接口关闭。

节点认证参数经标准输入传给内核，命令行、生成配置文件和日志中均不保存这些参数。Mihomo 的标准输入配置入口见 [官方启动代码](https://github.com/MetaCubeX/mihomo/blob/Meta/main.go)。

准备阶段由启动脚本持有代理会话，启动成功后转交给所选实例的窗口进程。窗口退出、准备失败或显式取消时，监督进程关闭其 Windows Job，停止本次生成的代理进程并清理会话目录。其他实例、Clash 的全局选择及系统时区沿用原配置。

## 依赖与验证

本机助手使用 Python 3.12.10。`Get-CodexAssistantPython` 从 `strict-network/.venv/pyvenv.cfg` 的 `executable` 字段读取专用环境路径。独立安装模块依赖时，在项目根目录用目标 Python 环境运行 `python -m pip install -r clash/requirements.txt`。该清单安装 PyYAML、psutil 和 Windows 所需的时区数据，具体版本沿用 [助手的 Python 依赖清单](../maintenance/python-requirements.txt)。

选择正式版时，助手优先使用 `%LOCALAPPDATA%\SeerCodexAssistant\mihomo\mihomo.exe`，文件缺失时使用 Clash Verge 安装目录中的正式版。选择 Alpha 时使用 Clash Verge 安装目录中的 Alpha。内核选择在创建代理会话时生效。

```powershell
. .\launcher-core.ps1
$python = Get-CodexAssistantPython
& $python -X utf8 -B -m unittest discover -s clash -p test_runtime.py
powershell.exe -NoProfile -NonInteractive -STA -ExecutionPolicy Bypass -File test-launcher-ui.ps1
.\start-codex1.ps1 -EnvironmentId ea-us
.\start-codex1.ps1 -EnvironmentId ytoo-us-02
```

模块测试检查节点匹配、时区关联、独立端口、认证参数边界和进程归属，界面测试检查启动页交互。最后两条命令检测真实线路并验证应用启动参数，完成后关闭检测用代理。加上 `-Start` 可打开默认 Codex1 窗口。其他实例可用 `-ProfileDir <资料目录>` 指定。
