# 在 Mac 上试用 Skyfall CoreAI

这是 AntAct 的本机单步决策实验。模型根据指令和可选的辅助功能控件列表提出下一步，浮窗只展示建议。它没有执行工具，不会点击、键入、提交表单或启动应用。默认也不打开麦克风、截屏、连接 Ubuntu 或调用云端模型。

## 运行

在 Apple Silicon、macOS 27 和含 macOS 27 SDK 的 Xcode 环境下，从仓库根目录执行以下命令。安装需要 Git、Python 3 和命令行开发工具。

```bash
bash experiments/skyfall/setup.sh
bash experiments/skyfall/run.sh
```

初次安装下载约 3.19 GB 权重。第一次推理还会在本机编译 Core AI 图。安装脚本将依赖和可执行文件放在被 Git 忽略的 `.tools/skyfall/`，权重和编译缓存放在 `~/Library/Caches/AntAct/skyfall/`。可用 `bash experiments/skyfall/setup.sh --build-only` 只编译并运行无权重的适配层测试。Mac 端只用 Python 标准库取出两个动态库并校验 SHA-256，无需修改仓库的 Linux vLLM 环境。

也可直接打开 `.tools/skyfall/AntAct Skyfall.app`。这个本地构建的应用依赖同目录下的推理库。浮窗有三种输入模式。

- **示例界面**使用模拟的 Chrome 控件。输入「点击重新加载按钮」观察控件编号与复核结论，或者试「输入芒果TV」「按回车键」。
- **前台控件**只在提交时调用 AntAct 的 `AXCatalog.capture`。需要 macOS 辅助功能权限。先切到目标应用，再回到非激活式浮窗输入。普通文本框的现有内容不会作为字段值加入提示，页面可见文字仍可能包含隐私。整个推理过程留在本机。
- **仅文字**不附带控件，可用于观察模型如何理解「打开计算器」等请求。

每次提交独立处理，不保留对话、任务计划或输入历史。动作得分是候选动作之间的相对分数。复核由同一个模型完成，不能证明点击后页面会发生什么。

## 命令行

```bash
bash experiments/skyfall/run.sh '打开计算器'
# 等 3 秒切到目标应用。实际读取发生在模型加载完之后。
sleep 3 && bash experiments/skyfall/run.sh --front '点击重新加载按钮'
bash experiments/skyfall/run.sh --point /path/to/window.png '保存按钮'
```

使用 JSON Lines 可让一个模型实例连续处理多个请求。

```bash
bash experiments/skyfall/run.sh --jsonl <<'EOF'
{"app":"浏览器","task":"点击刷新","controls":[{"id":"n1","role":"AXButton","label":"返回"},{"id":"n2","role":"AXButton","label":"刷新"}]}
{"app":"浏览器","task":"按回车键"}
EOF
```

`target_id` 对应传入的原始控件编号，只在该次快照有效。控件候选按原顺序保留，最多 51 项并限制描述总字节数。`limited=true` 表示列表被截断或过滤。图片位置按左上角原点、横纵各 0 到 1000 的归一化坐标输出。所有输出均为数据，禁止直接当作命令执行。

## 本机结果

2026-12-26 在 M3 Pro、18 GiB、macOS 27.2.1、Xcode 27.3 上测试 v1.1 的 4K 权重。输入全部来自模拟控件或离屏绘图。两轮文字测试的动作、参数、目标与复核结论一致。

| 输入 | 动作类型正确 | 点击目标正确且复核通过 | 首轮推理中位数 | 缓存复测中位数 |
| --- | --- | --- | --- | --- |
| 中文指令、中文控件 | 12/12 | 5/5 | 196.5 ms | 170 ms |
| 英文指令、中文控件 | 10/12 | 3/5 | 223.5 ms | 204 ms |

[首次启动](results/bench.jsonl)加载 38.50 秒，第一条指令另用 5.16 秒。[缓存复测](results/warm.jsonl)加载 4.27 秒，第一条指令另用 0.89 秒。每轮 28 条指令的推理中位数分别为 213 ms 和 185 ms，包含复合请求，不含加载、采集、语音或执行。[图像定位](results/vision.jsonl)命中 6/6，单目标中位数 953 ms。样本小，不能据此推断实际任务完成率。

独立浮窗首次启动时单独编译，加载耗时 43.83 秒。在「示例界面」中，首条「点击重新加载按钮」用时 3.93 秒，选中 `n1_3`。第二条「按回车键」用时 294 ms，得到 `press return`。

命令行中「输入芒果TV」得到 `type 芒果TV`。同一界面下，英文 `Press Return` 却选了「返回」按钮，自我复核仍通过。「打开浏览器，然后搜索芒果TV」只得到打开 Safari 的建议。「先去千岛湖再去黄山」选中了重新排序的控件，但单击无法表达拖放方向和终点。

接入 AntAct 时，建议由共享计划保存未完成的目标，每次只让 Skyfall 建议一个动作。执行层应核对当前焦点、目标和动作参数，并用新的界面状态验证结果。只有控件列表不足时再尝试图片定位。

## 复测

```bash
python3 experiments/skyfall/bench.py
python3 experiments/skyfall/vision.py
```

- 文字实验固定中文控件名，在同一组界面上切换指令语言。每种语言 12 道单步题，其中 5 道要求点击指定控件。只有动作类型、目标编号、模型复核均正确才算点选命中。另有两道复合请求只观察输出，不计入单步分数。动作类型正确不保证应用名、按键或输入内容正确。
- 图像实验离屏绘制一张带中英文按钮的窗口，要求模型分别定位六个目标。只按预测点是否落进对应矩形计分。没有真实桌面行为，不能外推到复杂网页。

## 版本与边界

使用 [KamilPyc 的 Skyfall v1.1 模型卡](https://huggingface.co/KamilPyc/gemma-4-E2B-skyfall-coreai/tree/d9c57cd7dd6d25de8211c2bbda9d109dbd7aa6ef) 和 [上游 Swift 推理库](https://github.com/PycKamil/skyfall/tree/04da3e61e0dccfdb36538f21469e06a00a274afe/swift/Sources)。这是社区微调的 Gemma 4 E2B。上游指定文本解码使用 NPU、视觉使用 GPU。实验调用原有模型接口和提示词，绕开上游应用的指令规则、快捷操作和多步执行策略。依赖版本及校验值见 [runtime.lock](https://github.com/PycKamil/skyfall/blob/04da3e61e0dccfdb36538f21469e06a00a274afe/config/runtime.lock)。

本分支从 `6678a4d` 切出。旧 A/B 启动脚本与本实验相互独立。若要继续接入语音和执行层，应先单独评价听写、动作参数与任务完成率，再让本机执行层校验目标、焦点和操作权限。
