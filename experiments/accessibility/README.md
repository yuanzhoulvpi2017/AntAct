# AntAct 双栏控制台

在 Mac 仓库根目录启动。Mac 和 Ubuntu 需要使用同一版工具协议。关闭浮窗即结束两个 SSH 会话，不注册常驻服务。

```bash
bash experiments/accessibility/demo.sh
```

等「指令记录」显示「已就绪」、「执行计划」显示「已连接」后，输入「打开天气软件」，接着说「然后看看北京的天气怎么样」。顶部时钟和左侧记录使用 Mac 本地时间。左栏保留指令、下发结果和异常提示，观测和听写状态只在栏头显示。右边依次显示本轮、上一轮、历史任务和每一步的状态。两栏可分别滚动。

- 点击收音后，等「启动麦克风」变为「观测中」再说话。Mac 根据环境底噪和近期人声响度调整断句门槛，停顿约 800 ms 算一句。「说一句」在句末自动停麦，勾选「连续聆听」后继续听下一句。勾选「带屏幕」才会采集主屏，最多每 100 ms 更新一帧，只随句末音频发送最新一帧。
- 检测到人声但听写为空或含有模型内部标记时，A 用原录音重试一次。如果仍无法转写，浮窗会提示重说，不会下发残句。
- 长句边录边听写。每包最多 10 秒，达到上限时优先在第 7 至 8.5 秒间音量较低处切分。Mac 按顺序拼接听写，句末才交给 A 判断一次意图。某段听写失败、超时或整句超过 1024 字时，整句不执行，连续聆听保持开启。诊断记录中的 `utterance` 关联同一句的音频包，`partial` 标出中间段。
- 点击「中断」会立即停止后续派发、关闭麦克风并丢弃尚未处理的输入。语音打断需要先等分句、听写和语义判定。单独停止聆听会让 B 继续执行。已经发出的系统操作无法撤回。
- 启动应用和操作控件需要 Mac 辅助功能权限。麦克风和屏幕录制权限按需申请。

## Ubuntu 环境

A 使用仓库根目录的 [MiniCPM-o 4.5 与 vLLM 环境](../streaming_input/README.md) 和 GPU 0。B 在独立的 uv 环境使用 AgentScope 2.0.13 和 deepseek-flash，关闭 thinking。首次安装或更换密钥时在 Ubuntu 执行以下命令。

```bash
cd ~/project/AntAct/experiments/accessibility/agent_b
uv sync --locked --python ~/project/AntAct/.venv/bin/python
bash set-key.sh
```

密钥输入不回显，保存在项目外的 `~/.config/antact/deepseek.env`，权限 600。`run.sh` 优先从这个文件读取，文件不存在时使用已有的 `DEEPSEEK_API_KEY` 环境变量。更换后重启浮窗。

## A 如何把指令交给 B

[observer.py](../screen_caption/observer.py) 对语音先做 VAD 和听写，再与文字输入共用 MiniCPM 的语义分类。vLLM 限定输出标签，A 只决定如何传递用户原话。勾选屏幕时，A 对需要下发的语音补充一条界面摘要。[AXDialogue.swift](AXDialogue.swift) 保存原话和轮次，不以正则或关键词决定意图。

若听写生成 `<|SOA|>…<|EOA|>` 之类的标记，A 会用同一段音频重新听写一次，诊断中记录 `retry_reason=audio_marker`。重听仍含标记或为空时，整句不下发，保留正在执行的任务。正常听写不增加推理次数。

| A 的决定 | B 的行为 |
|---|---|
| `WAIT` | 不下发。旧 B 的工具调用、待确认动作和超时计时保持不变。 |
| `NEW` | 撤销旧轮次，保留共享历史。B 根据原话、上下文和实际进度判断是否续接。 |
| `APPEND` | 默认关联上一轮。B 可以修订剩余步骤和接手来源。 |
| `STOP` | 仅取消当前轮次，清空续接目标，保留历史记录和连续聆听。 |

初判为 `STOP` 时，A 再判断本句是否包含新操作。“关掉窗口”或“取消吧，再关闭地图”会作为电脑操作下发完整原话，由新任务接管。单独说“取消当前任务”才只中断。

[AXSession.swift](AXSession.swift) 通过 [两条独立的 SSH 管道](AXTransport.swift) 连接 A 和 B。A 听写期间 B 继续执行，A 确认新指令后，Mac 立即使旧确认和后续按键失效。每个工具请求和回执都带轮次号与调用号，迟到回执不能完成新任务。默认 A 单次等待 30 秒，B 两次工具活动间最长等待 45 秒，等待手动确认期间暂停 B 计时。

## AgentScope 工具与共享计划

[B 的实现](agent_b/main.py) 每轮新建一个 AgentScope `Agent`，每个 `AgentState` 绑定同一个会话的 `TaskContext`。每个计划版本是一条 `Task`，元数据包含 `plan_id`、接手来源、步骤、状态和部分按键回执。所有 B 都能查看本次会话的完整计划，不按 plan_id 隔离。首条提示和浮窗显示最近 12 轮，更早记录通过工具分页读取。A 仍接收最近 3 轮。重启后不会自动恢复。Mac 和 B 使用协议 6，A 仍使用协议 2。

| 注册到 Toolkit 的工具 | 实际行为 |
|---|---|
| `read_plan` | 读取跨任务的共享历史、步骤、回执与回答。用 before 指定向前翻页的轮次号。 |
| `revise_plan` | 调整剩余步骤，保留实际回执。B 自主选择 continue_from，0 表示独立任务。 |
| `finish_plan` | 汇报实际结果、是否完成或仍缺少的信息。未收到成功回执、仍有待办时不能标为完成。 |
| `open_app` | 在可见的 Spotlight 中搜索并打开本机应用。 |
| `close_app` | 按名称匹配唯一的运行中应用，请求正常退出并核实结果。 |
| `ax_snapshot` | 读取前台控件编号、角色、名称、可用动作、静态文字及选择状态。 |
| `ax_press` | 按编号或唯一名称按下按钮。同屏最多 48 键一次提交，保留重复按键。Mac 每次按下前重新核对目标，允许中途打断。 |
| `ax_move` | 用当前快照编号与方向 up 或 down，调用系统提供的向上或向下移动动作。每次移动一位，核实顺序后返回。 |
| `ax_set_value` | 向可写的输入框填写单行文本，不模拟键盘输入。 |
| `ax_select` | 选中支持写入 AXSelected 的项目。 |
| `ax_confirm` | 对最新快照中支持 `confirm` 的输入框提交。优先用原生 AXConfirm，`confirm_via=return` 表示可向指定应用发送一次回车。 |

填写和提交是两个动作。填写后，B 重新读取界面，决定是否确认输入。对于没有 AXConfirm 的可写单行文本框或组合框，Mac 仅对本会话最近 120 秒内由 AntAct 填写的控件提供回车。提交前再次检查前台进程、窗口、控件、焦点和内容。因为回车可能触发发送消息、发邮件或文件操作，它与原生确认共用同一套确认策略。回车只发往目标进程，不广播，也不自动重发。B 需要再次查看界面确认结果。

排序时，B 按同一 `move_group` 中的 `order` 查看从上到下的顺序，选择支持 `move_up` 或 `move_down` 的控件。Mac 只识别中文简体和英文的原生移动动作，按角色和横向位置分列，操作后重新读取同列，核实相邻两项交换且其余顺序不变。控件重名、缺少相邻项或顺序无法核实时返回错误。只有拖动手势的列表暂不支持。

一次工具失败后，当前轮继续运行，浮窗暂时显示「调整中」。B 会收到失败工具、调用号、具体错误、执行状态和本次已按下的按钮。`not_started` 表示操作尚未开始，`unknown` 表示可能已部分生效。Mac 清除失效的控件快照，保留原有的前台应用校验和确认要求。

共享计划保留已完成步骤和 `failures` 历史。B 可以重新观察、用 `revise_plan` 修改剩余步骤，或用 `finish_plan` 说明无法继续的原因。程序不会自动重放动作。失败后需要新的成功回执才能报完成。新指令接手、手动中断、超时和每轮 20 次 Mac 工具调用上限仍然有效。

### 本机应用启动

`open_app` 在后台通过 Spotlight 的 MDQuery 读取应用索引，同时枚举应用目录作为补充。范围限于 /Applications、/System/Applications 和 ~/Applications，排除嵌套应用包、后台辅助程序和符号链接。支持本地化名称、应用包文件名、显示名及按多词名称生成的简称。例如「VS code」「vscode」「Visual Studio Code」可以匹配同一个应用。

匹配不到或存在歧义时，Mac 最多返回五个候选应用名称给 B，不会上传完整应用清单。B 可以请求澄清，或在确定是同一应用时尝试完整名称。唯一匹配后用 ⌘ 空格显示 Spotlight，通过辅助功能在系统聚焦搜索框中填写应用名，等待选中匹配的应用类型结果。再次核对搜索框焦点、查询和选中项后，仅向 Spotlight 进程发送回车。应用需进入前台、标识与路径一致且存在可用窗口，才返回启动成功。要求启用系统默认快捷键。若当前系统的 AX 接口无法验证结果，将返回错误，不会直接打开应用或提交网页搜索。

“关闭应用”只向已运行的应用请求正常退出，不强退、不自动丢弃未保存内容。“关闭窗口”使用当前窗口的 AXCloseButton，不退出整个应用。若同屏按键已经确定，B 可以在一次 `ax_press` 中发出整段序列，避免按每个数字都重新推理。依赖新界面时再重新观察。

B 没有网页或站内搜索工具，也没有拼装 URL 的入口。模型根据界面自行选择工具和操作顺序。例如，应用提供城市输入框时，可以填写城市、重新观察、按下候选并读取预览。没有相应控件或结果时应说明限制。应用可能异步更新，系统调用成功不能证明界面已经出现目标内容。

### 执行确认

AntAct 只为修改或删除文件、发送社交消息和发送邮件弹出确认。当前轮收到新指令或被中断时，待确认的操作随之失效。应用和 macOS 自己的权限对话框不受此设置控制。

B 在每个控件操作上标注 `effect`，Mac 根据实际控件和文档上下文复核。只判断当前步骤，查询词、草稿正文不会触发本地关键词匹配。

| effect | 典型操作 | AntAct 确认 |
|---|---|---|
| `file_change` | 改写文件、重命名、覆盖、移到废纸篓 | 需要 |
| `send_message` | 发送聊天消息、私信、发布评论或帖子 | 需要 |
| `send_email` | 发出邮件 | 需要 |
| `other` | 查询、选择、填写未发送的草稿、其他操作（包括付款、安装和授权） | 无需 |

[AXCatalog.swift](AXCatalog.swift) 绑定真实窗口和控件，每次操作后需重新抓取。缺少有效分类或控件已过期时，工具返回错误给 B。模型分类和辅助功能元数据可能误判自定义按钮、隐藏的提交行为和自动保存。没有开放通用脚本、任意网址、坐标点击或通用键盘工具。快照限 120 项和 500 个遍历节点，超限时提供 truncated 标志。未开放 AX 的应用可能只能读取部分内容。

原始语音与可选截图只发给 Ubuntu 的 A。B 会将用户指令、共享计划、选用的画面摘要、前台界面中的控件描述、静态文字和回执发给 DeepSeek。快照跳过安全输入框，不读取编辑框现有值。界面上的静态文字仍可能含有隐私信息。原始 AX 快照不写入共享计划，B 的回答和操作记录可能包含读到的内容。Mac 的录音、可选截图和诊断记录保留在项目 `temp/`，只保留今天和昨天，沿用[清理规则](../screen_caption/README.md)。

## 验证

在 Ubuntu 仓库根目录执行 `bash experiments/accessibility/agent_b/run.sh --smoke --return`，用真实 DeepSeek 和模拟输入框验证一次性提交，以及下一轮补充「然后回车」的情况。不会访问实际浏览器。

在 Ubuntu 仓库根目录执行 `bash experiments/accessibility/agent_b/run.sh --smoke --desktop`，用真实 DeepSeek 和模拟桌面验证长算式批量输入、关闭多个应用和仅关当前窗口，不会操作真实桌面。使用 `bash experiments/accessibility/agent_b/run.sh --smoke --reorder` 测试 B 在模拟路线中选择方向、单次移动并报告完成。

在 Ubuntu 仓库根目录运行离线测试，B 的测试使用真实 AgentScope 和模拟的 DeepSeek HTTP 响应。

```bash
(cd experiments/screen_caption && ../../.venv/bin/python -m unittest test_observer)
(cd experiments/accessibility/agent_b && .venv/bin/python -m unittest)
```

在 Ubuntu 仓库根目录运行 `bash experiments/accessibility/agent_b/run.sh --smoke` 会调用真实 DeepSeek，连续发送两条 NEW，验证 B 能否关联上一轮并填写城市。测试在首次选择时让控件失效，检查 B 能否重新观察、使用新编号并读出结果，且没有重复填写。全部界面和天气数据均为模拟。运行 `bash experiments/accessibility/agent_b/run.sh --smoke --effects` 可单独验证六种操作的模型分类，测试在收到操作请求后即中断，不连接真实桌面。

在 Mac 上运行前三组本地测试不需要访问桌面。最后的 TestHandoff 经 SSH 调用真实 DeepSeek，模拟 Mac 回执，在 B1 读取窗口时改口，验证 B2 继续前一轮的任务、忽略旧回执、读取界面结果，并检查 B3 的计算器操作。只有追加 `--execute` 才会实际打开计算器、清空当前算式并按下 89×78。

```bash
cd experiments/accessibility
swiftc "$PWD/AXCatalog.swift" TestAXCatalog.swift -o /tmp/antact-catalog
/tmp/antact-catalog
swiftc AXTransport.swift TestAXTransport.swift -o /tmp/antact-transport
/tmp/antact-transport
swiftc "$PWD/AXCatalog.swift" AXDialogue.swift TestAXDialogue.swift -o /tmp/antact-dialogue
/tmp/antact-dialogue
swiftc "$PWD/AXCatalog.swift" AXTransport.swift TestHandoff.swift -o /tmp/antact-handoff
/tmp/antact-handoff
```

在安装了 Visual Studio Code 的 Mac 上进入 experiments/accessibility 目录，运行以下测试。默认只检查本机匹配。追加 `--execute` 后会通过 SSH 将「打开VS code.」交给 B，实际启动或激活 VS Code，核对前台应用标识，不向模型发送项目内容。

```bash
swiftc AXCatalog.swift AXTransport.swift TestAppLaunch.swift -o /tmp/antact-open
/tmp/antact-open
/tmp/antact-open --execute
```

测试真实 A 时先退出占用同一块 GPU 的浮窗，在 Mac 仓库根目录运行 `bash experiments/accessibility/smoke-observer.sh`。使用合成语音，不开麦、不控制桌面、不调用 B。脚本打印实际听写和意图，出现不匹配时返回非零状态。短句「停一下」可能被听成「听一下」，建议说「请取消当前任务」，紧急时点「中断」。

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
