# ChatGPT 本地项目接入

助手的“Chat 接入”页管理 WebCodex 本地服务，通过 OpenAI Secure MCP Tunnel 连接 ChatGPT。当前发行包为 WebCodex 0.5.1，登记项目为 `E:\Codex\AaSeerProject\SeerCodexAssistant`，连接时使用 Codex1 对应的 ChatGPT 账号。

## 首次连接

1. 重新打开雪花 Codex 助手，进入“Chat 接入”，启动本地服务。页面显示本地项目验证结果。
2. 在 [Platform 隧道设置](https://platform.openai.com/settings/organization/tunnels)使用 Codex1 对应账号创建隧道，并关联同一个 ChatGPT 工作区。创建隧道需要 Tunnels Read 和 Manage 权限。
3. 在 [Platform 运行密钥](https://platform.openai.com/settings/organization/api-keys)创建具有 Tunnels Read 和 Use 权限的运行密钥。在助手本地输入框填写隧道编号和密钥，点击“保存并连接”。密钥通过 Windows DPAPI 加密保存，不放入命令行参数。
4. 打开 [ChatGPT 插件](https://chatgpt.com/plugins)，添加自定义 MCP 插件，Connection 选择 Tunnel，使用同一隧道，身份验证选择 No authentication。本机隧道进程注入 WebCodex 凭据，本地服务仅监听 `127.0.0.1`。
5. 在聊天中选中插件，请它读取当前项目的连接验证文件。将返回标记与本地文件、服务端成功读取记录一起核对，确认全链路连通。已验证结果保存在本机 `chat-verification.json`，按隧道编号和项目匹配显示；“检查连接”同时显示本地工具、隧道及 ChatGPT 验证状态。

Codex1 的 ChatGPT 登录与 Platform 隧道运行密钥是两种授权。已有 Codex1 或 Cockpit 登录可帮助确认账号，创建隧道和插件仍需该账号相应的平台权限。

## 本地提示词、规则与 Skill

在 ChatGPT 网页聊天中选择 `Snowflake-Codex1` 后，按通常方式描述任务。`work_on_project` 加载当前共享全局规则和项目说明，并提供相关 Skill。此连接默认关闭自动本地检查和额外表达规则注入，Skill 按任务需要加载。

连接已记录用户对当前项目文件读写和所需命令执行的持续授权，模型可在任务范围内直接推进，避免反复询问是否继续。ChatGPT 的插件权限设置另行生效；需要免除网页批准提示时，为 `Snowflake-Codex1` 选择“允许所有操作／完整访问”。本地 MCP 的读写标记保留实际行为。

- **规则**：读取当前共享的 `.codex/AGENTS.md` 和项目祖先规则，由 WebCodex 加载项目自身的 `AGENTS.md`。源文件保持原位，Codex1 的旧全局规则快照不参与接入。
- **Skill**：复用 `.codex1/skills` 当前清单及 `.system`。本机共享目录大量使用 Junction，直接登记其父目录还会引入同名旧包，因此接入服务仅维护一份当前 `SKILL.md` 索引；开工和加载 Skill 前同步变化。参考文件和脚本始终从原 Skill 包读取。
- **提示词**：支持本模块的 `prompts`、项目 `.agents/prompts` 和 Codex1 的 `prompts` 目录。Codex1 没有独立提示词目录时可读取共享 `.codex/prompts`。提示词按名称加载。
- **脚本**：`snowflake_skill_resource` 可读取参考文件，或准备由原生 `run_process` 执行的命令。支持 Python、PowerShell、JavaScript、TypeScript 和 Shell 文件，使用本机已有的相应运行程序。执行前复核 Skill 定义版本，保留脚本原路径、包内引用及项目工作目录；任务的权限与持续运行仍由 WebCodex Runner 管理。

新增入口可通过现有 `call_runtime_tool` 调用，旧聊天的工具列表也能使用；`read_tool_manifest` 可以读取对应参数：

- `snowflake_local_context`：查看规则、提示词及完整本地 Skill 名单；上下文丢失后用 `refresh=true` 重新加载。
- `snowflake_skill_resource`：按 Skill 名称和包内路径读取资源，或用 `action=command` 获取执行命令。

开工、文件写入和任务收尾均不自动运行本地表达或成品检查，也不要求交付前调用检查工具。旧聊天若仍调用 `snowflake_review_result`，接口直接返回“已关闭”，保持当前任务继续执行。用户明确要求时，可通过 Skill 资源运行对应检查脚本；任务所需的功能验证和原生权限检查照常适用。

## 运行与维护

- `third_party/webcodex/runtime` 保存一套经过发布包 SHA-256 校验的 Windows x64 程序，使用发布成品，无需本机编译。
- 停止接入后运行 `python -X utf8 -B .\chat-bridge\install.py`，一并升级 CLI、Server 和 Runner。升级沿用本地服务数据、项目登记和凭据。`manager.py status` 从已安装的 `release.json` 读取版本。
- `%LOCALAPPDATA%\SeerCodexAssistant\chat-bridge\codex1\managed` 保存本地服务数据、项目登记、日志和加密隧道凭据；目录限当前 Windows 用户与 SYSTEM 访问。
- `manager.py` 托管 Server、Runner 和原生 OpenAI 隧道。后台持续运行，关闭助手界面后仍可供 ChatGPT 使用。需要停止时使用“停止接入”；该操作结束此接入服务及其任务。
- Chat 接入默认关闭。打开助手只读取接入状态。需要连接时点击“启动本地服务”，已保存的隧道凭据可继续使用。“官方隧道设置”默认收起，更换凭据时展开。
- 状态和设置采用写入、刷盘后替换的保存方式。状态文件损坏时仍可启动，故障内容保留一份 `status.corrupt`；隧道凭据和项目登记继续使用原配置。
- 托管使用项目现有 Windows Job 进程边界。重复启动复用原进程；停止只作用于本模块创建的进程。Codex、Codex1 的启动与任务继续由原实例模块管理。
- 官方隧道连接状态依据 WebCodex 原生 `ready`、`health`、`failure` 事件更新。更换密钥只重新连接隧道，本地 Server 与 Runner 保持运行。任务由 WebCodex 自身的持久化 Job 和结果查询管理。
- 本地 MCP 适配保留隧道原有地址和凭据绑定，原生服务在独立回环地址运行；重连沿用上游运行回执。本地规则、提示词与 Skill 资源由 `local_context.py` 管理，协议转发由 `mcp_context.py` 管理。
- 隧道按 Codex1 的 `codex1-runtime.json` 中保存的线路来源和地区建立独立代理会话，由 Chat 接入服务持有。Codex1 关闭、重启或临时端口变化时，接入线路继续运行；运行配置中的线路变更时，隧道建立新的独立会话。代理仅用于隧道出站，本地 MCP 请求保持回环直连，系统代理和剪贴板保持原样。
- `tunnel.py` 管理隧道恢复。网络中断、隧道意外退出或接入代理退出后，按 2 至 60 秒退避重连，本地 Server、Runner 和已提交任务继续运行。“检查连接”可立即重试失败的连接，正在连接时保持当前尝试。认证错误停止自动重试；原生隧道恢复围栏保留，原进程关闭未确认时等待它退出。
- 界面区分正在重连、配置错误和本地服务状态。后台恢复后自动清除临时连接错误，输入框中的配置错误保留到下一次操作。
- 当前发布版的 Windows 计划任务注册在本机失败，因此本模块采用官方支持的前台 Server、Runner、Tunnel 命令，由助手后台托管。

命令行入口：

```powershell
python -X utf8 -B .\chat-bridge\manager.py start
python -X utf8 -B .\chat-bridge\manager.py status
python -X utf8 -B .\chat-bridge\manager.py verify
python -X utf8 -B .\chat-bridge\manager.py stop
```

单元验证使用 `python -X utf8 -B -m unittest discover -s chat-bridge -p 'test_*.py'`，界面验证使用 `chat-bridge/test-ui.ps1`。`chat-bridge/test_live.py` 检查真实 MCP 读写和任务；加 `--recover-tunnel` 时，会在测试任务运行中中断 Chat 接入自己的代理，检查自动重连、本地执行进程及任务保留。真实 MCP 验证只在 `.runtime/chat-bridge/validation` 创建临时文件，不向模型发送测试消息。

本地上下文适配使用 `test_context.py` 验证协议、授权和源文件边界；`test_context_live.py` 逐项加载当前 Skill，核对规则、提示词、参考文件、脚本执行及自动检查关闭状态。

## 来源

[WebCodex v0.5.1](https://github.com/yyjeqhc/webcodex/releases/tag/v0.5.1)、[完整接入说明](https://github.com/yyjeqhc/webcodex/blob/v0.5.1/docs/PERSONAL_SETUP.md)、[MCP 接口与路由](https://github.com/yyjeqhc/webcodex/blob/v0.5.1/docs/MCP.md)、[OpenAI Secure MCP Tunnel](https://developers.openai.com/api/docs/guides/secure-mcp-tunnels)。
