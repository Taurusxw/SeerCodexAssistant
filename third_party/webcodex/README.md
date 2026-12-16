# WebCodex Windows 运行组件

本目录使用 yyjeqhc/webcodex v0.5.1 的 Windows x64 发布包，源码提交为 `026413dce8a7166a3ba27d8df19e321a46782532`。[官方发行说明](https://github.com/yyjeqhc/webcodex/releases/tag/v0.5.1)

- 发布包 `webcodex-v0.5.1-win32-x64.tar.gz`（41,019,768 字节）
- SHA-256 `9416a60fcbdb55fbad0e9a7ff7a8f97356a2ebef4cf826dc01879d22b917079c`

`chat-bridge/install.py` 校验发布包和三项程序的版本后更新 `runtime`。`runtime/release.json` 记录当前版本与程序哈希。升级时原 v0.5.0 运行目录保存在 `.install-backup-0.5.0`。如果目录切换失败，安装脚本恢复原运行目录。上游许可证原文保存在 `LICENSE`。

本地适配和界面由 `chat-bridge` 模块负责，上游二进制保持发布原样。
