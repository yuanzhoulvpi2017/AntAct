# AnyDive 桌面端调研与 AntAct 实现

调研基线为京东开源的 [AnyDive 桌面端 a28feb8](https://github.com/jd-opensource/AnyDive/tree/a28feb8ffe4f69cf31aec119ef94d5955e03fdb5/anydive)。这里关注的是 macOS 上的 Pilot，未引入 Electron 或上游运行时。以下设计由 AntAct 使用 Swift 独立实现。

## 读源码得到的设计

- [Pilot 会话](https://github.com/jd-opensource/AnyDive/blob/a28feb8ffe4f69cf31aec119ef94d5955e03fdb5/anydive/app/pilot/session.js) 的 `candidate` 会短暂延后输入。`pause` 终止正在进行的推理，`captureInterrupted` 保留已派发的部分。`ask` 持有目标、回执、时间预算和当前请求身份。问题可以保留未完成的任务。恢复时重新取图，不恢复可执行的队列。
- [视觉协议](https://github.com/jd-opensource/AnyDive/blob/a28feb8ffe4f69cf31aec119ef94d5955e03fdb5/anydive/docs/vision_zh.md) 和 [解析器](https://github.com/jd-opensource/AnyDive/blob/a28feb8ffe4f69cf31aec119ef94d5955e03fdb5/anydive/app/pilot/dsl.js) 将模型的文本输出限制在一组可验证动作中。官方视觉路径可按图上坐标操作，支持批次和部分流式前缀。另有[本地语音和短语命令](https://github.com/jd-opensource/AnyDive/blob/a28feb8ffe4f69cf31aec119ef94d5955e03fdb5/anydive/docs/commands_zh.md)路径。
- [动作派发](https://github.com/jd-opensource/AnyDive/blob/a28feb8ffe4f69cf31aec119ef94d5955e03fdb5/anydive/app/pilot/execute.js) 在等待和输入期间检查中止与接管，并记录实际进度。[视觉会话](https://github.com/jd-opensource/AnyDive/blob/a28feb8ffe4f69cf31aec119ef94d5955e03fdb5/anydive/app/pilot/visual-session.js) 结合新帧、回执、重复动作判断进展。发出输入只说明输入已派发。
- [恢复策略](https://github.com/jd-opensource/AnyDive/blob/a28feb8ffe4f69cf31aec119ef94d5955e03fdb5/anydive/app/pilot/recovery.js) 区分尚未执行的请求和已经执行的前缀。中断期间的副作用不能靠简单重试恢复。

## 此分支的取舍

一份 `Pilot` 持有当前目标、最近回执、候选确认和版本号。文字、语音都进入此实例。单个 `PilotEngine` 串行使用同一份 Skyfall 权重，按需判断用户输入、选择下一步、评估动作影响和复核结果。没有外部任务转发、独立规划进程、搜索工具或用户指令正则表。

1. [Voice.swift](Voice.swift) 复用本机 VAD。连续两个 100 ms 音量块达标就暂停，约 800 ms 静音后结束一句。只使用 macOS 本机中文听写。说话、编辑输入框、切换模式、暂停、取消都会使旧动作失效。正在进行的原生模型调用可能仍要跑完，新请求会等待，过期结果不进入执行器。
2. [Pilot.swift](Pilot.swift) 按模型输出的有限动作语法解析，校验目标是否唯一以及动作是否受支持。一次派发一个动作，可在同一快照用箭头分隔一串按钮。中断后保留已按下的部分。只问路径不解析任何动作。对控制命令的理解仍依赖模型，紧急情况下使用暂停、取消或 Esc。
3. [Desktop.swift](Desktop.swift) 默认读取前台 AX 结构，用户勾选看窗口后，额外临时截取该应用的单个窗口供模型描述。动作仍须落到 AX 控件，支持打开、关闭、按下、填写、确认、选择、原生上移和下移。重名控件会被过滤。保留原有 Spotlight 显式启动和前台检查。不能操作只有像素没有 AX 控件的区域，未实现 AnyDive 的通用坐标拖放、流式动作前缀或所有接管手势。
4. 重新读取失败或输出格式不合规时，将错误反馈给模型再选一次。重复操作、部分执行或提交结果不确定时暂停。一次运行最多 16 次观察，预算 120 秒。在模型调用返回时检查预算，不能硬中止底层推理。已按回车、填写后点击或用户确认后只读复查。若仍有后续目标，需用户再次明确指令。
5. 图像与 AX 标签可能含私人内容或诱导指令。模型的风险判断和本地控件校验均有局限，先用演练或预览。控制模式只适合受监督的测试。会话与回执在内存中，重启不自动恢复。

## 实验发现

直接让小模型生成控件序号曾选错对象，故改用唯一名称映射到当前快照编号。首次多步模拟中，已经回车并看到结果页后，模型还想再次点击搜索。现在提交后独立复核，执行层也拒绝在同一轮继续提交。用 `bash experiments/skyfall/run.sh --practice` 可以复测正常任务和中途改口。该测试使用真实权重和虚拟桌面，输入为文字，未测真实网站或语音听写准确率。
