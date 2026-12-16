# 实例模型检测

在雪花 Codex 助手顶部选择已启动的实例，进入“模型检测”。助手通过 `model/list` 读取运行实例可用的模型和推理强度。切换实例后，检测使用该实例的账号、线路和资料目录。“刷新结果”只读取模型目录和已保存的报告。实例离线时可以查看缓存，启动实例后再刷新即可检测。

## 推理对照

当模型同时提供 Persistent 和 Max 时，助手默认选择“推理对照”。点击“开始检测”会用两个单独的临时对话解同一道余数题。助手在本机计算正确答案，分别核对两次回答、客户端选用的模型与推理强度、服务端参数拒绝及当前轮次的模型改派通知。两次回答都使用所选账号的推理额度。

[Persistent 模式](https://learn.chatgpt.com/docs/long-running-work)在客户端显示为 `persistent`。本机验证的 Codex CLI 0.177.4 向 Responses 接口发送 `reasoning.effort="disabled"`，Max 发送 `"max"`。[对应版本的官方实现](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/protocol/src/openai_models/reasoning_effort.rs#L33-L36)

看到 `disabled` 本身属于正常的参数转换。只有服务端明确拒绝该值时，助手才会标出参数不支持。两个模式都答对且未收到参数拒绝或模型改派通知，说明这次对照未发现相应异常。单题表现无法确认底层模型身份。

## 模型指纹

选择“模型指纹”后，助手通过一次临时对话采集数字样本，在本机使用 ModelTrace v6 评分。采样优先使用 `medium`，模型不提供此档时使用目录给出的可用档位。

页面分别显示检测请求、服务端回报和指纹推断。服务端回报取自对应请求的官方响应头或本轮明确的模型改派通知，缺少时显示“未记录”。[ModelTrace 指纹库](https://github.com/xqy2006/ModelTrace/tree/09a0ae5009d943aa6cb5dd3c914b83b7e70826ac) 2026 年 11 月 25 日版收录 22 个候选，包含 GPT‑6.2 Astra 和 GPT‑6.2 Sol，尚未收录 GPT‑6.3 Astra。模型在库外时会提前提示，采样后不显示指纹归因。样本未达到归因阈值时，页面显示“指纹证据不足，无法归因”，并保留候选排序供参考。

## 取消与报告

每个实例同一时间只能执行一次检测。单次回答最多等待 180 秒。点击“取消检测”或退出助手会结束本次检测，收起到托盘时继续运行。取消或未取得可报告的结果时，之前的报告保留。

“打开报告”按当前检测方式读取实例目录下 `assistant-instance/modeltrace/` 中的文件。推理对照写入 `comparison.json`，记录题目、正确答案、各模式结果和改派信息。模型指纹沿用 `latest.json`，记录请求模型、可用的服务端回报、指纹库版本、候选排序和采样回答。旧版指纹报告仍可打开。

## 本地验证

`runner.py` 负责实例匹配、Codex App Server 通信、采样和本地评分；`ui.ps1` 负责 WPF 页面交互。使用助手现有 Python 3.12 运行环境，以及已有的 NumPy 和 psutil。

本地验证命令：

```powershell
python -X utf8 -B .\modeltrace\test_runner.py -v
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\modeltrace\test-ui.ps1
```

将 `MODELTRACE_TEST_CLI` 设置为助手所用 `codex.exe` 的绝对路径后，第一条命令还会通过本机模拟接口验证指纹请求以及 Persistent、Max 两种请求的实际参数。模拟测试使用虚拟凭据和合成回答，不调用真实模型。
