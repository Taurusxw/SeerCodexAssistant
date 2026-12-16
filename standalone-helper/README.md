# 独立包身份启动助手

本组件提取自 [Cockpit Tools v1.6.2](https://github.com/jlcodes99/cockpit-tools/releases/tag/v1.6.2) 提交 `d28f49ecc2b7bcc1d876129cc91e0962b2906c79` 的 `src-tauri/src/modules/process_codex_package_launcher.rs`，并保留本地包清单校验及严格网络候选的 Job 适配。此改写沿用 Cockpit Tools 作者的 [CC BY-NC-SA 4.0](https://creativecommons.org/licenses/by-nc-sa/4.0/) 许可，要求署名、非商业使用及相同方式共享。

上游 [许可说明](cockpit-upstream/README.upstream.md#许可证) 将企业内部商业目的列入商业使用范围，要求另行取得作者书面授权。

助手在 Windows 已注册应用包身份中运行，校验包族、清单里的 GUI 入口和程序路径，然后用请求中的实例目录、环境变量和启动参数创建挂起进程。调用方核对本次回执后，助手恢复主线程并确认交接。回执写入失败或调用方取消时，助手通过原始进程句柄回收本次创建的进程。`verify_only` 只检查启动条件，不打开客户端。

助手清除父进程继承的 `CODEX_CLI_PATH`。启动请求显式指定 CLI 时，助手使用请求中的路径，供增强实例加载适配后的后台。

它负责启动进程；账号切换、Cockpit 节点管理、代理监听、CDP 注入和窗口界面属于其他组件。上层脚本仍需要提供可用的账号目录和代理地址。

桌面入口由 `instances/instance.ps1` 管理实例资料，使用所选资料目录内的 `assistant-instance\instance.json` 和 `desktop`。`instances/registry.ps1` 管理多个实例的名称、目录及当前选择。原 Codex1 首次接入时在其关闭后复制原应用资料，通过暂存目录发布；新增实例直接创建空白独立资料。启动请求将账号目录、SQLite 目录和 Electron 目录绑定到当前实例。

`cockpit-upstream/` 保存原始启动模块与上游 README，`patches/package-launcher.patch` 记录本地接口适配，`src/cockpit_package_launcher.rs` 是应用补丁后的模块，`src/instance_launch.rs` 负责本地校验与进程约束。`src/main.rs` 只调用包启动入口。运行时不加载 Cockpit 主程序。

`start-instance.ps1` 接收账号目录、Electron 数据目录、本地 SOCKS 代理端口以及可选的 IANA 时区和 Codex 后台路径。不带 `-Start` 时只执行启动预检。上一级的 `start-codex1.ps1` 会按已安装 Codex 版本准备适配后台，再调用此助手启动对应实例。

当前包装器位于 `target/release/node-runtime-v4/codex-node-repl-zone.exe`。它从 `CODEX_HOME\codex1-runtime.json` 读取实例选择的时区和本地代理，将它们传给原版 `node_repl.exe`，并把相关变量加入该实例的环境允许列表。配置缺失、损坏、字段不完整或时区无效时，包装器会报错退出。

SOCKS 代理模块通过 [Undici 的连接器接口](https://github.com/nodejs/undici/blob/main/docs/docs/api/Connector.md) 接入 Node 原生 `fetch`，保留重定向、解压、流式读取及空响应处理。HTTP、HTTPS 和 `fetch` 均遵守 `NO_PROXY`；其他请求使用配置的代理，代理失败时请求报错。包装器使用 `CREATE_NO_WINDOW` 启动原版 REPL。

Node 代理模块使用 `socks 2.8.11`、`socks-proxy-agent 8.0.5` 和 `undici 7.30.2` 的公开接口，支持 Node 20.18.1 及以上版本。依赖版本固定在 `package-lock.json`。在本目录执行 `npm ci --ignore-scripts` 可恢复依赖，执行 `python -X utf8 test-node-runtime.py` 可运行本地回归测试。

## Cockpit 源码更新

包启动程序在 Windows x64 MSVC 下静态链接 C 运行库。账号组件的构建脚本从 `cockpit-upstream.json` 读取同一个提交，提取 `cockpit-core` 及其引用的桌面源码。同步完成后，在项目根目录运行 `py -3.12 -X utf8 -B standalone-helper/build-cockpit-accounts.py`。用 `standalone-helper/test-cockpit-accounts.py` 的 `--helper` 指定构建结果、`--codex` 指定当前内置 CLI、`--scratch` 指定项目内的临时目录。测试通过后将构建结果部署到 `standalone-helper/seer-cockpit-accounts.exe`。启动页下次展开账号列表时读取新组件。

`cockpit-upstream.json` 记录接入基线与关注的启动、实例和许可文件。以下命令在项目根目录运行，获取上游最新 HEAD 并比较变化：

```powershell
python -X utf8 -B .\standalone-helper\sync-cockpit.py
```

状态 `current` 表示关注的文件与基线一致。`needs_review` 会列出变化的文件。检查只获取 Git 对象并比较差异。加上 `--tag <发布标签>` 可选择正式发布版本，加上 `--offline` 可使用本地 `FETCH_HEAD` 或已保存的本地标签。

同步启动模块并启用新版本：

```powershell
python -X utf8 -B .\standalone-helper\sync-cockpit.py --update
```

脚本从 Git 对象读取上游原源码，在独立候选目录应用本地补丁，执行锁定依赖的 Rust 测试和构建，再验证当前 Windows 包身份、有效入口、失效包族拒绝以及无控制台窗口。通过后将启动组件、源码和预检记录保存到 `package-launchers/<提交>-<指纹>`，最后原子切换 `package-launcher-active.json`。新启动读取该指针并校验程序文件；运行中的 Codex1 继续使用原进程。

源码、许可副本或生成模块含有未纳入补丁的本地改动时，脚本会保留改动并提示核对。更新中断后，再次执行 `--update` 会恢复未完成的源码发布；恢复时发现额外改动会停下供维护时处理。后续更新保留旧二进制和 `package-launcher-previous.json`。回退时应一起恢复对应版本的调用脚本和启用指针。

本地补丁冲突时，先合并补丁。注册入口、实例管理、许可等关联文件发生变化时，先核对候选差异并完成所需适配。只准备源码更新候选时使用以下命令，可同时传入 `--tag <发布标签>`。

```powershell
python -X utf8 -B .\standalone-helper\sync-cockpit.py --prepare
```

候选保存在 `.runtime\cockpit-sync\<时间>-<提交>`，包含基线源码、目标源码、本地适配快照及 `upstream.diff`。维护时保留助手请求格式、清单路径校验、严格网络候选的 Job 支持及独立实例目录。每次同步由上述命令手动触发。

通过 `--update --review <记录路径>` 提交关联文件的核对结论。JSON 记录中的 `baseline_commit` 和 `upstream_commit` 必须对应候选提交，`reviewed_paths` 为关联文件路径到核对结论的映射，须覆盖报告中包启动模块以外的全部变动文件。脚本将记录保存到候选目录，并执行构建和包身份预检。

`test-sync-cockpit.py` 检查源码候选、补丁冲突、构建及预检失败保护、本地改动保留、启用回滚和中断恢复。项目根目录的 `instances/test-instance.ps1` 检查模拟资料迁移与失败回滚，`instances/test-launcher-independent.ps1` 检查当前线路的无窗口预检和独立目录。实际窗口启动在正常关闭现有 Codex1 后进行。

