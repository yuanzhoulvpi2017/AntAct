# AntAct Pilot · 单模型桌面控制

Swift 浮窗、中文听写和 Skyfall 推理都在 Mac 运行。新入口不再启动 Agent A、Agent B、AgentScope、SSH 或 DeepSeek。实现参考 [AnyDive 的 Pilot 调度、打断和执行回执](AnyDive.md)。

## 运行

在 Apple Silicon、macOS 27 和含 macOS 27 SDK 的 Xcode 环境下，从仓库根目录执行以下命令。安装需要 Git、Python 3 和命令行开发工具。

```bash
bash experiments/skyfall/setup.sh
bash experiments/skyfall/run.sh
```

初次安装下载约 3.19 GB 权重。第一次推理还会在本机编译 Core AI 图。安装脚本将依赖和可执行文件放在被 Git 忽略的 `.tools/skyfall/`，权重和编译缓存放在 `~/Library/Caches/AntAct/skyfall/`。可用 `bash experiments/skyfall/setup.sh --build-only` 只编译并运行无权重的适配层测试。Mac 端只用 Python 标准库取出两个动态库并校验 SHA-256，无需修改仓库的 Linux vLLM 环境。

也可直接打开 `.tools/skyfall/AntAct Pilot.app`，应用依赖同目录下的推理库。首次编译模型可能需要几十秒。

- **演练**是启动默认值。点击运行，在离线模拟桌面试「打开浏览器，然后搜索芒果TV」。执行中可输入「改成西瓜视频」。这两条用例都由同一份本地模型驱动。模拟器只实现打开应用和浏览器的少数控件。
- **预览**在提交时读取真实前台应用的辅助功能控件，展示下一步。**控制**会实际操作 Mac，识别到文件修改、删除、发送社交信息或邮件时需要确认。模型和控件识别可能判断错误。用无敏感内容的窗口测试。模式切换会取消当前任务并停止聆听。
- **只问**强制只读，回答后保留暂停中的任务。点击继续会重新读取窗口。检测到开口、编辑指令或按暂停会阻止旧指令继续派发。Esc 暂停，一秒内双按取消，系统全局按键监听需相应权限。已执行的部分不会撤回。
- **开始聆听**需要系统麦克风、语音识别权限及可用的中文本机听写。默认关闭。语音分段只在本机内存处理。**看窗口**可选，需要屏幕录制权限。仅在观察时生成项目 `temp/` 里的临时窗口图片，当轮使用后清除。浮窗退出即丢弃任务历史。
- 预览与控制需要在系统设置的隐私与安全性中允许 AntAct Pilot 使用辅助功能。本机临时签名重建后，macOS 可能要求重新授权。

## 离线回归

```bash
bash experiments/skyfall/run.sh --practice
```

[两轮实测](results/practice.txt)使用真实权重、模拟窗口和文字指令。第一轮仅提交一次。第二轮在打开浏览器后插入更正，只提交了新目标。构建脚本还会运行无需模型的打断、确认、只读、重试、过期结果、AX 和麦克风分段测试。

## 只读单步模型探针

以下命令单独测试原始模型接口，不进入多步 Pilot。结果和耗时不能当作完整桌面任务指标。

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

## 单步探针结果

2026-12-26 在 M3 Pro、18 GiB、macOS 27.2.1、Xcode 27.3 上测试 v1.1 的 4K 权重。输入全部来自模拟控件或离屏绘图。两轮文字测试的动作、参数、目标与复核结论一致。

| 输入 | 动作类型正确 | 点击目标正确且复核通过 | 首轮推理中位数 | 缓存复测中位数 |
| --- | --- | --- | --- | --- |
| 中文指令、中文控件 | 12/12 | 5/5 | 196.5 ms | 170 ms |
| 英文指令、中文控件 | 10/12 | 3/5 | 223.5 ms | 204 ms |

[首次启动](results/bench.jsonl)加载 38.50 秒，第一条指令另用 5.16 秒。[缓存复测](results/warm.jsonl)加载 4.27 秒，第一条指令另用 0.89 秒。每轮 28 条指令的推理中位数分别为 213 ms 和 185 ms，包含复合请求，不含加载、采集、语音或执行。[图像定位](results/vision.jsonl)命中 6/6，单目标中位数 953 ms。样本小，不能据此推断实际任务完成率。

早期只读浮窗首次启动时单独编译，加载耗时 43.83 秒。在「示例界面」中，首条「点击重新加载按钮」用时 3.93 秒，选中 `n1_3`。第二条「按回车键」用时 294 ms，得到 `press return`。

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

使用 [KamilPyc 的 Skyfall v1.1 模型卡](https://huggingface.co/KamilPyc/gemma-4-E2B-skyfall-coreai/tree/d9c57cd7dd6d25de8211c2bbda9d109dbd7aa6ef) 和 [上游 Swift 推理库](https://github.com/PycKamil/skyfall/tree/04da3e61e0dccfdb36538f21469e06a00a274afe/swift/Sources)。这是社区微调的 Gemma 4 E2B。上游指定文本解码使用 NPU、视觉使用 GPU。单步探针调用原有模型接口和提示词，绕开上游应用的指令规则、快捷操作和多步执行策略。依赖版本及校验值见 [runtime.lock](https://github.com/PycKamil/skyfall/blob/04da3e61e0dccfdb36538f21469e06a00a274afe/config/runtime.lock)。
