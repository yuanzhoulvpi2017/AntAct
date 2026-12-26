# AntAct Voice

当前只做持续对话。点麦克风后使用 Mac 本机中文听写，字幕边说边更新。停顿约 0.8 秒后等待最终转写，定稿才进入对话。同一窗口的语音和文字共用一份记忆。没有桌面操作、截屏或实时天气查询能力。

<img src="previews/active-dark.png" width="548" alt="深色浮窗，蓝色麦克风与实时字幕，回答时可暂停">

上图是用固定对话离屏渲染的深色示例。[查看浅色示例](previews/chat.png)

## 使用

在 Mac 仓库根目录运行以下命令。当前 Ubuntu 已经部署好，打开窗口时才通过 SSH 启动后端。

```bash
bash experiments/flash_voice/run.sh
```

- 看到「就绪」后，可以打字或点左下角麦克风。首次需要允许麦克风和语音识别，系统需支持本机中文听写。退出窗口结束会话。断线不自动重发，点重连会开始新对话。
- 点右上角的滑杆图标打开设置。默认使用蓝色，外观跟随系统。可以切换浅色、深色或黑白配色。外观和配色会保存在 Mac 上。
- 蓝色字幕显示本机正在听写的内容。同步打字时，字幕移至输入框上方。附和不会单独占一轮。阅读长回答时，点双箭头展开或收起，向上滚动后可点向下箭头回到最新消息。
- 默认不朗读。点扬声器可开启本机中文朗读。建议戴耳机，扬声器外放可能被麦克风重新识别。本版没有说话人分离或专门的回声消除。
- 试说「我的行程代号是白鹭，给我详细介绍北京的十处景点」，中间说「嗯，yes yes」，再说「先停一下」「改成杭州，只说代号和城市」。也可以手动暂停、继续或取消。语音暂停要等到断句和语义判定，想立刻截住生成时请按暂停键。
- 可在开麦前打开「设置 → 千问复核」。该模式仍用 Mac 显示字幕，再把整句 PCM 经 SSH 给 Ubuntu 上的千问识别，优先采用它的定稿，超过 30 秒或复核失败时沿用可用的本机定稿。较长语音仍受苹果本机听写服务限制。默认不开启复核。
- 定稿和相关文字历史经 Ubuntu 传给 DeepSeek Flash，使用已有 API 额度。音频不发给 DeepSeek。程序不写入个人录音或会话日志。没有为语音增加付费服务。

## 部署和测试

需要 macOS 26+、Swift 工具链及相应 SDK、Python 3，以及可免交互连接的 SSH 别名 `ubuntu`。Ubuntu 需有 uv 和 Python 3.12。密钥只在 Ubuntu 读取，支持进程环境变量 `DEEPSEEK_API_KEY` 或用户独享、权限 600 的 `~/.config/antact/deepseek.env`，单行格式为 `DEEPSEEK_API_KEY=值`。可选复核需要本机回环端口 18082 上已有的 Qwen3-ASR 服务。

```bash
# 从仓库根目录执行
bash experiments/flash_voice/deploy.sh
bash experiments/flash_voice/run.sh --build
bash experiments/flash_voice/run.sh --test
bash experiments/flash_voice/run.sh --check-panel
# 导出各状态的示例到 .tools/flash/previews/，不开麦、不连接后端
bash experiments/flash_voice/run.sh --preview
# 以下两项调用真实 API，仅使用固定样本
bash experiments/flash_voice/deploy.sh --test
.tools/flash/test-voice --online
```

部署脚本将后端、测试和依赖锁复制到 Ubuntu 的 `~/project/AntAct-flash`，通过 uv 建立独立虚拟环境。测试部署额外生成一条固定的中文合成语音供识别验证。它不会读取用户的麦克风。没有安装常驻服务。

## 本轮验证

| 验证 | 结果 |
| --- | --- |
| 合成 PCM 和输入状态 | 16、44.1、48 kHz 转换，背景噪声、预卷、长句、顺序、丢弃迟到回调通过 |
| 千问识别 | Mac 合成「先停一下，改成杭州。」得到同一句，末次服务调用 0.22 秒，不含录音、SSH 上传及断句 |
| 真实 DeepSeek Flash | 固定文字分流 10/10，本轮单条 0.29 到 0.79 秒。附和保留回答，暂停后改口保留代号，追问正确 |
| Mac 经 SSH 到独立环境 | 启动连接到第一段文字约 2.87 秒，暂停、继续、生成中改口、保留上下文通过 |
| 浮窗 | 编译、签名、深浅外观、黑白配色、同时打字和听写、过期消息、长文本、断线状态通过离屏检查 |
| 待验证 | 本人真实听写准确率、噪声误触发、外放回声、朗读暂停与恢复、端到端语音延迟 |

详见[交互目标和验收方法](DESIGN.md)。
