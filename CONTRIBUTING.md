# 参与开发

提交改动时，请说明影响的功能、复现方法和验证结果。Windows 版脚本应兼容 Windows PowerShell 5.1。包含中文的 PowerShell 脚本使用带 BOM 的 UTF-8。

使用临时资料目录和模拟账号测试多实例操作。请勿提交登录信息、订阅、运行日志、构建缓存或个人配置。修改第三方组件时，保留上游来源、许可与本地改动说明。

便携版的打包与测试脚本位于 [distribution](distribution/)。完成打包后，用 `test_portable.ps1` 的 `-AppRoot` 指向解压后的 `app` 目录，`-OutputRoot` 指向独立的临时目录。检查主实例、独立实例、自建实例和两种窗口宽度。
