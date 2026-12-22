# Mac 语音与文字控制实验

在 Mac 仓库根目录执行以下命令打开浮窗。窗口启动时通过 SSH 建立 A 和 B 两个会话，退出时断开。不注册常驻服务。

```bash
bash experiments/accessibility/demo.sh
```

- B 就绪后可输入「在 B 站搜索编程教程」或「打开时钟，切换到秒表」。明确的打开、网页和站内搜索、可核对的普通按钮会自动执行。发送、删除、付款等敏感操作及无法判断风险的按钮需要点击「确认执行」。不合法的动作会被拦截。
- A 就绪后可点「说一句」。勾选「连续聆听」再开麦，停顿约 800 ms 发送一句，单句上限 10 秒。只有勾选「带屏幕」才采集主屏，每 100 ms 最多更新一帧，随语音发送停顿时的最新一帧。
- 在连续聆听模式下可以接着说「然后搜索 B 站」「改成 C 站」。只有识别出新指令、补充或停止时才中断旧任务。A 等待分句和转写期间 B 继续执行，已经派发的动作无法撤回。要立即中断并停麦，请点击「取消」。单独关闭麦克风不会取消 B。语音可能误识别，退出会结束这次会话。
- 普通应用的启动名称取自 Mac 的本地化应用目录。指令需包含应用实际名称。控件按角色和名称读取，只有当前前台窗口中唯一、启用且支持 AXPress 的按钮类控件可选。未开放任意命令、任意输入、网页正文、菜单、列表或坐标点击。部分软件不暴露内部按钮。

## Ubuntu 部署

A 使用仓库根目录现有的 [MiniCPM-o 4.5 与 vLLM 环境](../streaming_input/README.md) 和 GPU 0。B 使用独立 uv 环境，调用 AgentScope 2.0.13 的 DeepSeekChatModel，模型为 deepseek-flash，thinking_enable=False。先在 Ubuntu 安装 B 的依赖。

```bash
cd ~/project/AntAct/experiments/accessibility/agent_b
uv sync --locked --python ~/project/AntAct/.venv/bin/python
bash set-key.sh
```

只需首次配置或轮换时执行 set-key.sh。密钥输入不回显，写入用户目录 ~/.config/antact/deepseek.env，权限 600。run.sh 在启动 B 时导出 DEEPSEEK_API_KEY。私有文件优先，其次使用进程已有变量。密钥不放入项目目录或 Git。换密钥后重新打开浮窗。

## 共享计划与执行边界

[AXSession.swift](AXSession.swift) 负责本地派发。A 使用 [observer.py](../screen_caption/observer.py) 转写原话，勾选屏幕时也根据最近任务概括界面。[B](agent_b/main.py) 在同一会话的 AgentState 中维护共享清单，通过 create_plan 给每版任务分配递增编号。每次更新推送最近 12 项到 Mac，A 可读取最近 3 项，B 每次规划读取任务状态摘要和上一条被中断任务的有效按键前缀。旧 B 的迟到回复或完成回执不会改变新任务。清单保留在当前会话，不会在重新启动后自动继续。

[AXTransport.swift](AXTransport.swift) 分开读取两条 SSH 管道。A 的语音编号与 B 的任务编号独立。A 的转写结果通过意图规则分流，[AXDialogue.swift](AXDialogue.swift) 管理当前目标与最近一次修改。

| A 的事件 | 对 B 和共享计划的影响 |
|---|---|
| `WAIT` | 静音、没听清、简单应答等不建任务，不取消 B，也不重置 B 的超时。 |
| `NEW` | 独立的新目标替换旧任务，旧结果和旧确认失效。 |
| `APPEND` | Mac 把完整目标、原目标、新补充和上版编号发给 B。B 根据已完成步骤重新规划。共享计划保留版本和接手关系。 |
| `STOP` | 明确说「停下」取消当前任务。连续聆听保持开启。 |

比如 B1 正准备打开浏览器时，听到「嗯，好的」，B1 继续。听到「然后搜索 B 站」，B2 接手。如果浏览器已经打开，B2 只处理剩余的搜索。听到「改成 C 站」，下一版目标改为搜索 C 站。补充识别依赖明确的连接词和当前目标，复杂省略句可能需要重说。每次规划创建新的异步任务，沿用同一份 AgentScope 清单和模型连接。

- `OPEN` 只能从本机应用候选里选择。「浏览器」由系统默认的 HTTPS 处理程序解析。指令包含后续操作时，打开后重新抓取前台窗口并再规划一次。
- `SEARCH` 把原话中明确的搜索词交给默认浏览器，使用必应（cn.bing.com）。不需要前台按钮，不接受模型添加的词或网址，也不会自动点击结果。对搜索请求，Mac 无需采集控件列表或向 B 传递画面摘要。
- `SITE_SEARCH` 直接打开指定站点的搜索页。Mac 与 B 共用 [search.json](search.json) 的匹配规则和站点配置。目前支持 B 站，网址由 Mac 从固定的 HTTPS 主机、路径和查询参数生成。其他站点需要在配置里登记。遇到明确但不支持的站内搜索会跳过，不自动改用必应。
- `PRESS` 最多 12 个按键，每步复核前台进程、窗口与按钮，并记录 AX 调用成功回执。Mac 仅对能与指令核对的导航、选项切换和算式等自动执行。单纯识别到某个按钮不代表允许自动点击。
- B 的 `WAIT` 表示本次规划没有可执行动作。B 的规划时限为 10.5 秒，Mac 在 15 秒未收到回复时使旧任务失效。任务完成表示动作已派发，具体应用中的最终效果仍需核对。暂未实现任意多步跨页面自动循环。

### 搜索与改口

| 指令 | B 的动作 | 浏览器收到的请求 |
|---|---|---|
| 打开浏览器，搜索 B 站 | `SEARCH B站` | 到必应搜索网站名 |
| 打开浏览器，进入 B 站，然后搜索编程教程 | `SITE_SEARCH B站\|编程教程` | 直接打开 B 站的编程教程搜索结果页 |
| 接上条说「改成旅行」 | `SITE_SEARCH B站\|旅行` | 在同一站点搜索旅行 |

A 的听写提示词要求保留步骤顺序、站名和否定词，画面只用来描述界面。人名和账号可能出现同音错字，可以输入「改成」加正确拼写。B 分别使用搜索与本机控件提示词。若提案与站点或关键词不符，B 会重试一次，Mac 在执行前独立核对。提交成功只表示系统已接收打开请求，网页加载、登录或验证码还可能影响结果。

语音和可选截图只发给 Ubuntu 的 A。B 会将指令文字、必要的上文、可选画面摘要、当前应用、匹配到的应用名、控件标签和进度信息发往 DeepSeek。自定义按钮名与画面摘要也可能包含敏感信息。自动执行搜索时浏览器会把关键词发给相应站点。录音、可选截图和诊断记录仅在 Mac 项目的 temp 下保存今天和昨天，沿用[清理规则](../screen_caption/README.md)。

## 测试

在 Ubuntu 的 agent_b 目录执行 `.venv/bin/python -m unittest`，检查请求体与取消、接手、历史进度等逻辑。在 experiments/screen_caption 目录执行 `../../.venv/bin/python -m unittest test_observer` 测试 A 的意图分流。Mac 的本地测试和真实 B 接口测试如下。带 `--live` 的两项会把合成文字发给 B，浏览器交给测试接收器模拟。TestHandoff 默认也只发合成指令。加 `--execute` 会打开计算器并重置当前算式，验证第二次按键后中断并重新发起 89×78，时钟仅预览。

```bash
cd experiments/accessibility
swiftc AXCatalog.swift TestAXCatalog.swift -o /tmp/antact-catalog
/tmp/antact-catalog
swiftc AXCatalog.swift AXTransport.swift TestAXTransport.swift -o /tmp/antact-transport
/tmp/antact-transport
/tmp/antact-transport --live
swiftc AXCatalog.swift AXDialogue.swift AXTransport.swift TestAXDialogue.swift -o /tmp/antact-dialogue
/tmp/antact-dialogue
/tmp/antact-dialogue --live
swiftc AXCatalog.swift AXTransport.swift TestHandoff.swift -o /tmp/antact-handoff
/tmp/antact-handoff
```

单独测试真实语音转写时先退出占用同一块 GPU 的浮窗，再从仓库根目录运行 `bash experiments/accessibility/smoke-observer.sh`。它发送 13 段合成语音给 A，逐句打印实际文本和意图，任何意图不匹配都会返回非零状态。它不会控制应用、录音或调用 B。短句「停一下」有被转写成「听一下」的情况，后者按 `WAIT` 处理。语音停止建议说「请取消当前任务」或「停止执行」。需要立即停止时请使用浮窗的取消按钮。

---

## 此前的计算器专用实验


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

### 接口

1. Mac 复用 100 ms 分块和 800 ms 停顿分句，通过 SSH 逐行发送 Base64 的 16 kHz 单声道 PCM16。此模式仅注册麦克风输出，沿用 ScreenCaptureKit 的权限检查，不传截图或 AX 树。项目根目录 `temp/` 按原有两天规则保存 WAV、指令和执行回执。
2. [calculator.py](../screen_caption/calculator.py) 在 Ubuntu 用 Silero VAD 过滤静音，将音频直接送入 MiniCPM-o。vLLM 使用 `StructuredOutputsParams(regex=...)` 约束指令、关闭 thinking。每段语音独立推理，分开说时第二句需要包含完整算式。模型无需改权重。
3. Mac 逐段显示 `delta`，只接受同一请求的 `done` 与完整增量一致的指令。截到 6 秒上限、已开始新的语音或已停止时跳过当前指令。输出格式正确也可能听错数字或意图。
4. [CalculatorCommand.swift](CalculatorCommand.swift) 将指令交给 [CalculatorAX.swift](CalculatorAX.swift)。仅允许两个 0–9999 的整数相加、相减、相乘或整除。应用名和操作固定，模型无法指定其他程序或命令。每次按键重新按名称查找可用按钮并核对前台窗口，调用 `AXPress`。算式及结果必须与 `AXStaticText` 读回的内容一致。关闭窗口、丢失焦点或未通过验证时不报告成功。

### 复测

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
