# Mac 主屏与麦克风实时字幕

在 Mac 上运行，点「开始」后通过 SSH 连接 Ubuntu。模型预热完毕、倒计时五秒后开始采集，点「停止」结束。没有会话时长、帧数或空闲时间上限。画面和语音可能包含敏感信息，请提前关闭不希望传输的内容，留意周围人声。

## 运行

Mac 需要 macOS 15 或更新版本、Swift 工具链、屏幕录制和麦克风权限，以及免交互的 `ssh ubuntu`。Ubuntu 需要在 `~/project/AntAct` 同步这一版代码，按[环境说明](../streaming_input/README.md)准备项目的 uv 环境和本地模型，确保 GPU 0 空闲。每次会话单独启动引擎，无需常驻 HTTP 服务。

在 Mac 仓库根目录执行以下命令。

```bash
bash experiments/screen_caption/demo.sh
```

- 默认打开主屏与麦克风模式。启动后可以问「现在屏幕上是什么应用？」或直接说一句话。模型结合当前截图简答或转述，静音时描述明显画面变化。仅输出文字，不操作电脑，不生成语音。
- 加 `--screen-only` 只观察主屏，不申请麦克风权限。
- 加 `--check` 检查显示器和字幕窗排除条件，不采集或发送内容。
- 加 `--check-mic` 在本机检查两秒麦克风采样，不上传，也不采集画面。

停止时立即禁用后续发送，丢弃本机未发送片段并关闭输入流。已发出的最后一次推理可能仍在收尾。远端读到 EOF 后关闭 vLLM 引擎。演示不写入截图、音频或字幕文件，终端只打印状态、计数和时间。

## 输入和输出

- ScreenCaptureKit 以最短 100 ms 间隔采集主屏，排除字幕窗和鼠标指针，长边 960 像素。静止时可能没有新帧，语音可以复用最近的画面。
- 只采集系统默认麦克风，不录系统播放声音。AVAudioConverter 转为 16 kHz 单声道 PCM16，每 1600 个采样点为 100 ms。连续两块 RMS 达到 0.006 时开始，保留最多 300 ms 前导。停顿 500 ms 或片段长达 6 秒就提交。长句可能被分开，环境噪音也可能触发该阈值。
- 单次只保留一个在途请求。画面只留最新帧，语音优先排队，超出四个等待片段会提示并停止。语音回复后给字幕保留两秒阅读时间。每次推理独立，未保留跨句对话历史。
- 每行发送一份 Base64 JPEG。有语音时追加空格和 Base64 编码的小端 PCM。Ubuntu 对纯画面做差分过滤，语音请求直接带当前画面与音频推理。关闭 thinking，文字通过 DELTA 流式返回。100 ms 是采集粒度，实际回应还需等待分句、传输和推理。

## 验证

Mac 在本目录运行合成音频测试，覆盖 16、44.1 和 48 kHz 的静音、短句和连续长音。

```bash
swiftc Microphone.swift TestMicrophone.swift -o /tmp/antact-audio-test
/tmp/antact-audio-test
```

Ubuntu 在项目根目录运行如下测试。需要 [first.wav 合成素材](../streaming_input/README.md)，脚本在同一蓝色画面上依次测试首次描述、语音转述和静态画面去重。

```bash
.venv/bin/python experiments/screen_caption/smoke.py
```
