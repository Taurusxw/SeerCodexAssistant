# 雪花 Codex 助手依赖与兼容记录

## 2026 年 12 月 16 日 Windows 版兼容性

本机 Codex 桌面包为 `26.1212.4238.0`，内置 CLI 为 `0.178.0-alpha.5`。独立 CLI 为 `0.178.0`。助手按 Windows 注册包识别桌面入口、内置 CLI 和 Owl 资料目录。当前安装包中的两处共享缓存加载规则指向相同的四个 CLI 文件。

[Cockpit Tools 1.6.2](https://github.com/jlcodes99/cockpit-tools/releases/tag/v1.6.2) 保留包启动接口，在 Windows 激活前增加了对 Visual C++ 运行库的处理。雪花助手 `2026.12.16.1` 的包启动程序已静态链接运行库。发布程序的导入表已无 `VCRUNTIME140.dll`。账号组件和启动组件共用同一份上游版本记录。构建账号组件时一并提取新版引用的超时处理和 VS Code 路径、注入模块源码。

**实例和线路。** 主 Codex 与 Codex1 经 365VPN 美国线路通过无窗口启动预检，均选择官方后台。本机主实例的 [`model/list`](https://learn.chatgpt.com/docs/app-server#list-models) 返回 9 个可选模型。美国线路首次预检出现过出口查询失败，重测时当前线路和新建线路的 HTTP 可达性与 WebSocket 握手均通过。现在查询超时或结果不完整时，在原有 8 秒预算内使用同一代理端口再查一次。出口国家与所选地区不符时立即停止。

**账号。** 本机读取 Cockpit 的 SQLite 活动索引，列表显示脱敏账号。模拟测试覆盖旧 JSON、SQLite 优先级、损坏索引、过期授权及多实例隔离。同一用户的两个工作区仅提供 `chatgpt_account_id` 时，旧逻辑会因原授权较新而跳过切换。新逻辑同时核对用户与工作区，冲突时停止写入。测试使用临时资料目录，并由本机内置 CLI 读取写入结果。

## 2026.11.26.7 的多开与账号管理

本机 Cockpit Tools 1.5.1 于 19:20 创建了默认 Codex 进程。桌面日志记录 `ERR_PROXY_CONNECTION_FAILED`，同时出现模型列表请求超时和工作区路由获取失败。Windows 系统代理仍指向 `127.0.0.1:7897`，但该端口未监听。Clash Verge 日志显示，服务模式因检测到残留内核而拒绝启动。雪花助手使用各实例自己的代理，因此它的线路仍可连接。

从 Clash Verge 的界面选择“继续使用 Sidecar”后，原端口恢复监听。经该端口请求官方 Codex 端点收到 HTTP 405 响应，说明代理能到达服务端。随后使用已安装的 Cockpit 包启动组件创建两个隔离窗口，复查日志时未出现代理连接失败。真实账号登录和工作区读取以各自账号进入客户端后的结果为准。

雪花助手顶栏支持新增实例。在“启动与运行”页选择 Cockpit 账号后，助手调用基于 Cockpit Tools 1.5.1 构建的本地组件，将有效授权写入所选实例的 Codex 凭据文件。列表显示脱敏邮箱和套餐。Cockpit 的外部切号命令作用于默认实例。雪花助手复用 Cockpit 的账号存储和凭据序列化，通过实例锁限定写入范围。[实例与账号操作](../README.md)

主 Codex 默认使用当前注册桌面包内的官方 CLI。桌面包更新后，在“启动与运行”页照常启动即可。Codex1 的独立 Windows 沙盒按 CLI 版本和资料目录匹配。点击启动时，助手会自动准备必需的后台；同版本正在构建时会等待，完成后继续本次启动。自动准备失败时，界面保留具体原因及“前往修复”入口。

| 组件 | 本机采用的版本与选择 | 已验证的使用场景 |
|---|---|---|
| [Codex 桌面与 CLI](https://developers.openai.com/codex/changelog/) | 桌面包 `26.1120.6357.0`，内置 CLI `0.171.0-alpha.13.2` | 主实例通过 Clash 美国线路完成基础启动预检，启动器从注册包解析 CLI。 |
| [Cockpit Tools 包启动模块](https://github.com/jlcodes99/cockpit-tools/releases/tag/v1.5.1) | 从 1.3.75 同步到 1.5.1。独立启动前清理父进程遗留的 `CODEX_CLI_PATH`，增强启动可显式指定 CLI。 | 已启用新版包启动器，实际 Windows 包身份和旧版代理端口配置读取通过。 |
| [365VPN](https://www.365vpn.com/download) | 本机客户端和内核均为 26.11.23，与核验时下载源提供的版本一致。 | 临时独立会话连通美国洛杉矶，出口时区为 `America/Los_Angeles`；退出时临时代理已清理。 |
| [Clash Verge Rev](https://github.com/clash-verge-rev/clash-verge-rev/releases/tag/v2.5.10) 与 [Mihomo](https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.34) | 客户端 2.5.10。助手稳定版内核从 v1.19.33 升至 v1.19.34。选 Alpha 时沿用客户端的 Alpha。| 新内核的 HTTP、SOCKS、内网直连及代理失败处理通过实测。新建代理会话时加载。 |
| [Country.mmdb](https://github.com/MetaCubeX/meta-rules-dat/releases/tag/latest) | 助手默认读取独立维护的 11 月 19 日构建版本；自定义数据目录使用自己的数据库。 | 已验证文件完整性、真实配置加载、会话副本和缺文件时回退。线路列表会检查所需内核及数据库。 |
| [WebCodex](https://github.com/yyjeqhc/webcodex/releases/tag/v0.5.1) | CLI、Server、Runner 一并更新至 0.5.1，保留 0.5.0 本地备份。 | 在回环服务中复用旧版项目登记，创建新会话并读取文件。此次验证未连接正式 ChatGPT 隧道。 |
| [ModelTrace](https://github.com/xqy2006/ModelTrace/commit/09a0ae5009d943aa6cb5dd3c914b83b7e70826ac) | 11 月 25 日指纹库与 v6 评分器，收录 22 个候选。 | 已验证回环采样、库外模型、证据不足和旧报告显示。此次未发起付费模型采样。 |

## 本地工具运行环境

增强模式的 Node 代理使用固定版本的公开接口。Windows 本机专用环境与便携构建清单同步采用 PyYAML 6.0.4 和 tzdata 2026.6。测试覆盖代理失败、YAML 合并键和哈瓦那时区的新偏移。严格网络候选继续使用与本地 Windows 转发组件匹配的依赖版本。部署与回退分别见[包启动与 Node 工具](../standalone-helper/README.md)、[本机 Python 依赖](../maintenance/python-requirements.txt)和[第三方组件与许可](../distribution/第三方组件与许可.md)。

## 本机线路

11 月 26 日，助手实测 Clash 的“ea-果冻 · 美国”可用，出口位于洛杉矶，时区为 `America/Los_Angeles`。两个同名 YToo 订阅提供同一组 17 个美国节点。从本机逐个连接，这些节点的接入端口均超时，因此保留现有线路选择。

## Codex1 启动与修复

2026 年 11 月 26 日，在助手中选择 Codex1、365VPN 美国线路并点击一次“启动”。启动任务等待同版本独立沙盒发布，随后打开窗口并加载 `.codex1\adapters\0.171.0-alpha.13.2-p1aa51c725176\bin\codex.exe`。启动回执与实际进程核对一致。只读文件写入测试及 IPv4、IPv6 回环隔离测试均通过，主实例继续使用原线路。

旧版编译失败的原因是时区补丁与新版 Codex 的 UTC 日期分支不匹配。修订后的补丁保留上游 UTC 模式。修复页现在能识别 Windows 长路径，仍要求会话路径属于所选实例。Codex1 运行时执行“仅检查”，独立沙盒后台、会话路径和基础模式的本地 HTTP 代理均通过。
