# 用 MiniCPM 语音指令操作 Mac 计算器

在 Mac 仓库根目录启动。依赖与[实时字幕](../screen_caption/README.md)相同，Ubuntu 需同步同一分支。执行模式还需要 Mac 辅助功能权限。建议先用计算器的基本模式，关闭历史边栏。

仅查看模型输出时运行

```bash
bash experiments/screen_caption/demo.sh --calculator
```

要让语音直接操作系统计算器，运行

```bash
bash experiments/screen_caption/demo.sh --calculator --execute
```

点击「开始」，等模型就绪、倒计时结束后再说话。执行模式会自动打开计算器，并在输入新算式前清空**当前算式**。在旁人讲话或有背景音时可能误触发。点「停止」结束会话，已按的键不会撤回。普通字幕模式不会派发动作。

| 说法 | 预期模型输出 | Mac 执行模式 |
|---|---|---|
| 打开计算器 | `OPEN` | 用固定的应用标识打开系统计算器 |
| 然后计算八十九乘七十八等于多少 | `CALC 89*78=` | 打开或激活计算器，按 8、9、乘、7、8、等于，读回 6942 |
| 打开计算器，然后计算八十九乘七十八等于多少 | `CALC 89*78=` | 同上 |
| 不要打开计算器 | `WAIT` | 无动作 |

## 接口

1. Mac 复用 100 ms 分块和 800 ms 停顿分句，通过 SSH 逐行发送 Base64 的 16 kHz 单声道 PCM16。此模式仅注册麦克风输出，沿用 ScreenCaptureKit 的权限检查，不传截图或 AX 树。项目根目录 `temp/` 按原有两天规则保存 WAV、指令和执行回执。
2. [calculator.py](../screen_caption/calculator.py) 在 Ubuntu 用 Silero VAD 过滤静音，将音频直接送入 MiniCPM-o。vLLM 使用 `StructuredOutputsParams(regex=...)` 约束指令、关闭 thinking。每段语音独立推理，分开说时第二句需要包含完整算式。模型无需改权重。
3. Mac 逐段显示 `delta`，只接受同一请求的 `done` 与完整增量一致的指令。截到 6 秒上限、已开始新的语音或已停止时跳过当前指令。输出格式正确也可能听错数字或意图。
4. [CalculatorCommand.swift](CalculatorCommand.swift) 将指令交给 [CalculatorAX.swift](CalculatorAX.swift)。仅允许两个 0–9999 的整数相加、相减、相乘或整除。应用名和操作固定，模型无法指定其他程序或命令。每次按键重新按名称查找可用按钮并核对前台窗口，调用 `AXPress`。算式及结果必须与 `AXStaticText` 读回的内容一致。关闭窗口、丢失焦点或未通过验证时不报告成功。

## 复测

在 Mac 本地使用系统 Tingting 生成八段合成普通话，经过实际分句器后在 Ubuntu 的 RTX 3090 上做一次批量推理。默认不操作界面。加 `--execute` 后，仅在全部指令与预期完全一致时执行第一条 `89*78=` 并验证读回结果。合成素材随测试临时目录清理，不使用真实麦克风。

```bash
bash experiments/accessibility/smoke.sh
bash experiments/accessibility/smoke.sh --execute
```

本机纯逻辑测试及只读控件检查可独立运行。探针只检查运行中的应用，编号仅在一次扫描内有效。

```bash
cd experiments/accessibility
swiftc CalculatorAX.swift TestCalculatorAX.swift -o /tmp/antact-calculator-test
/tmp/antact-calculator-test
swift inspect.swift com.apple.calculator
```
