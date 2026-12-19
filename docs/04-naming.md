# 04 · 为什么叫 AntAct

[首页](../README.md)

**Ant**icipatory **Act**ion，缩写为 **AntAct**，中文暂译「预判式行动」。项目名称取两个词的开头，保留与 ReAct 一眼可见的联系。Ant 也有蚂蚁的含义，可用作视觉设计线索。这里没有提出蚁群算法或多智能体协作机制。

> Don't wait for the period.
>
> 不用等到句号。

这句话的边界和它的速度同样重要。用户说完一个完整子任务时，可以先做那一部分。用户只提到一个名词时，通常还不知道他希望系统做什么。

## 1. 命名是怎么变化的

最初的 Realtime Agent 描述使用体验，即边听、边理解、边执行、随时可以停。希望像 ReAct 那样用一个短名称概括研究主张后，讨论转向 StreamAct。它能传达流式处理，但容易让人联想到流式输出，无法直接指出为何允许一个动作提前发生。

ReFlex 强调近似反射的低延迟，PreAct 强调说完之前行动。两者都已有直接相关的论文。最终选 AntAct，是因为它能把核心问题落到对未来意图的预判，以及当前行动的依据上。

| 曾考虑的方向 | 代表候选 | 取舍 |
| --- | --- | --- |
| 产品与运行环境 | Realtime Agent、Live Agent、Agent in Motion、Midphrase | 适合解释体验，较难单独表达控制策略 |
| 持续流动 | StreamAct、ReFlow、FluxAct、PULSE | 突出流式输入或连续推理 |
| 并发与协调 | CoAct、AsyncAct、ReSync、PACE、RACE | 强调执行方式，提前决策仍需解释 |
| 灵活纠正 | ReAim、ReCue、ReCast、ReFlex | 适合描述改口与适应 |
| 预判行动 | PreAct、ForeAct、AntAct | 最接近研究主题，最终选择 AntAct |

## 2. 容易混淆的论文与项目

### PreAct 已经有两种 Agent 含义

[PreAct: Prediction Enhances Agent’s Planning Ability，COLING 2025](https://aclanthology.org/2025.coling-main.1/) 将预测加入推理和行动。模型预测未来的观察，再把实际观察与预测相比较，以改善规划。比如预测点击登录会出现密码框，实际看到扫码页面，下一步便需要调整。这里预测的主要对象是环境反馈。AntAct 更关注用户仍在补充条件时，当前动作能否先行。

[PreAct: Computer-Using Agents that Get Faster on Repeated Tasks，2026](https://arxiv.org/abs/2606.17929) 将首次成功的操作轨迹编译为状态机程序，后续运行时检查屏幕是否满足预期，遇到偏差再交还 Agent。作者报告重复任务加速 8.5 至 13 倍，另有[官方代码](https://github.com/19PINE-AI/PreAct)。它复用的是过往任务经验。AntAct 首先研究同一段交互内哪些已完成工作在改口后仍有效。

### Reflex 覆盖快速决策、流式控制和事件驱动

[REFLEX with Jev for Efficient Selective Control in LLM Agents](https://arxiv.org/abs/2609.26532) 用快速决策层处理受限动作选择，低置信度或需要生成时再调用强模型。作者在固定的 100 项任务中报告 95% 成功率，强模型调用减少 72.7%。这项研究提示我们区分需要复杂推理的意图修订和可以由确定规则立即处理的停止事件。

[Reflex: Real-Time Vision-Language-Action Control through Streaming Inference](https://arxiv.org/abs/2607.14695) 研究机器人视觉语言动作模型的流式推理，利用感知编码与去噪计算之间的独立性更新缓存。它关注连续视觉控制的计算开销。不能从这篇论文推断 Skydive 使用了相同的缓存设计。

[alexnodeland/reflex](https://github.com/alexnodeland/reflex) 是事件驱动的实时 Agent 模板。WebSocket、HTTP 和定时器都能带来事件，持久化事件储存支持持续交互。事件基础设施与何时许可一项推测动作是两层设计。

### 其他近名

- [ForeAct](https://arxiv.org/abs/2612.12987) 用未来动作预测与计划一致性训练来改善 Agent 的前瞻规划。
- [PRAct](https://aclanthology.org/2024.conll-1.33/) 已用于 LLM Agent 的原则化推理与行动研究。
- [StreamAct](https://streamact.bugfinder.net/) 有同名视频平台。Python 的 [Reflex](https://pypi.org/project/reflex/) 和前端框架 [Preact](https://preactjs.com/) 也会导致软件包检索混淆。

## 3. 查重记录与命名边界

2026 年 12 月 19 日讨论中，围绕 AntAct、ANTACT、Ant-Act 和 Anticipatory Action 检索了 arXiv、ACL Anthology、OpenReview 的公开索引及 GitHub。检索范围内未发现明确以 AntAct 命名的同类 LLM Agent 架构。[同名游戏 ANTACT](https://kimjunseok0313.itch.io/antact) 已存在，完整短语也已有其他领域使用。

建仓前的公开查询中，PyPI 和 npm 的 antact 包名接口均返回 404。查询结果会随时间变化，没有预留包名，也不代表取得商标或品牌权利。GitHub 仓库名按账号区分，项目仓库已命名为 AntAct。包名、命令行入口和发行方式暂未确定。

## 4. 未来如何表述这项研究

工作标题可以用 **AntAct: Anticipatory Action for Real-Time Interactive Agents**。面向语音演示时，可以用更直接的 **Acting Before the User Finishes Speaking**。如果后续结果主要来自增量推理和调度，可再考虑 **Towards Real-Time Agents through Incremental Reasoning and Anticipatory Execution**。

命名查重与学术贡献需要分开判断。即使没有同名论文，提前执行和改口纠正也已有明确先例。当前适合称为架构提案。只有在[评测](03-evaluation.md)中解释清楚收益来自哪里、哪些条件下会失败，才有依据进一步主张贡献。
