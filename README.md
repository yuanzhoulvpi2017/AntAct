# AntAct

**Anticipatory Action · 预判式行动**

> Don't wait for the period.
>
> 不用等到句号。

本分支提供 [AntAct Voice](experiments/flash_voice/README.md) 的持续对话和浏览器操作。Mac 负责本机听写与增量字幕，默认不开麦。AgentScope 助手支持 [DeepSeek、Moonshot、智谱 GLM 和 OpenAI](experiments/flash_voice/README.md#模型与密钥) 的流式回答，支持暂停、继续和改口。助手可以调用计算器和时钟，也可以用 [Chrome 专用窗口](experiments/flash_voice/README.md#在新窗口里沿用-chrome-登录) 沿用网站登录，或使用 Playwright 的临时窗口。主助手还能委派[桌面子助手](experiments/flash_voice/README.md#用鼠标和键盘操作-mac)查看目标 Mac 窗口截图、按需放大细节、移动鼠标、连续点击和输入文字。

**[macOS 本机安装版](experiments/flash_voice/macos/README.md)** 将助手与运行环境打包到 AntAct.app。安装后选择模型并填入对应的 API Key 即可，无需 Ubuntu。默认构建使用 Apple Development 证书，以便升级后继续识别钥匙串权限。没有证书时可加 `--ad-hoc` 构建临时测试版。

```bash
python3 experiments/flash_voice/macos/package.py
```

也可以从仓库直接启动。脚本会按需从当前源码构建同一个本机版，复用构建缓存，保留已安装的应用。

```bash
bash experiments/flash_voice/run.sh
# 可选的 Ubuntu 开发后端
bash experiments/flash_voice/run.sh --ssh
```

[交互设计和验收目标](experiments/flash_voice/DESIGN.md) · [部署与测试记录](experiments/flash_voice/README.md) · [旧版 Pilot](experiments/skyfall/README.md)

## 早期研究目标

「帮我用浏览器打开 B 站，搜一下周杰伦的……等一下，换成林俊杰的演唱会。」

如果浏览器启动要花两秒，能不能把这两秒用在用户还在讲话的时候？如果用户临时换了歌手，能不能留着已经打开的页面，只改搜索词？如果他说「别搜了」，已经排队的回车键还会不会落下？

**AntAct 研究的是，指令尚未完整时，哪些动作已经可以开始，哪些必须等，以及新信息到来后如何只撤掉失效的部分。**

早期研究包含 [vLLM 原生 StreamingInput 实验](experiments/streaming_input/README.md)，用于验证多模态输入与文本输出能否重叠。下面的时间线是早期目标。当前 AntAct Voice 只在本机听写定稿后提交语音请求。

## 第一个场景

假设用户已允许在专用浏览器里打开指定网站。系统按语义和当前页面状态决定何时行动，时间线展示一种可能的顺序。

```text
用户    用浏览器 ── 打开 B 站 ── 搜一下周杰伦的 ── 等一下 ── 换成林俊杰的演唱会
语音    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
浏览器      启动 ━━━━━ 加载页面 ━━━━━ 定位搜索框
意图                         暂存候选词 ───── 暂停 ─── 更新关键词
提交                                                      核对后搜索
```

用户说到「浏览器」的时候就有机会启动浏览器。这里的依据是「帮我用浏览器」已经表达了动作。「不用浏览器」「浏览器是什么」「如果我让你打开浏览器」也包含同一个词，却不该启动应用。

在这个例子里，最有价值的提前动作是启动应用和等待页面加载。最容易犯的错误是把半句话里的搜索词发给网站。即使还没按回车，网页也可能在输入时请求搜索建议。因此第一版设想把未确认的词留在本地草稿里。

## AntAct 与 ReAct

[ReAct](https://arxiv.org/abs/2210.03629) 研究模型如何交替推理与行动，并根据观察更新计划。AntAct 关注的是另一项决定，**一项建议动作在什么时刻仍有依据、获得许可，并且值得执行？** 两者可以组合。一个采用 ReAct 的规划器，也可以把候选动作交给 AntAct 调度。

已有研究已经在用户说完前执行函数、并发处理工具和语音、校验推测结果。AntAct 希望进一步验证，在会发生真实界面变化的任务里，把动作依赖、环境检查和用户接管放在一起，能否同时减少等待和误操作。

## 阅读路线

| 文档 | 主要问题 |
| --- | --- |
| [01 · 设计理念与 ReAct 对照](docs/01-design.md) | 同一句话在两种执行方式下如何展开？何时应当等待？ |
| [02 · 运行时架构](docs/02-architecture.md) | 增量输入、动作依赖、提交检查、取消与恢复怎样配合？ |
| [03 · AntAct-Bench 评测提案](docs/03-evaluation.md) | 怎样判断提前行动有用，怎样发现被速度掩盖的错误？ |
| [04 · 命名与研究定位](docs/04-naming.md) | 为什么选 AntAct？与 PreAct、ReFlex、ForeAct 有什么区别？ |

建议先读 01 和 02，再对照 03 中的实验设计评估方案。

## 早期研究范围

先用可控网页和可回放的中文指令研究提前执行、临时改口和停止。开放网页、真实账号、跨应用控制、原生音视频模型都留作后续研究。本文档没有承诺与 Skydive 相同的速度或能力。
