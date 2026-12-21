# MiniCPM-o 4.5 在 vLLM 里的连续多模态输入

[probe.py](probe.py) 只调用一次 `AsyncLLM.generate()`。一个异步生成器依次传入三份原生 `StreamingInput`，使用同一请求 ID `antact-mm`。输出采用 `RequestOutputKind.DELTA`。不启动 HTTP 服务，不修改 vLLM 或模型源码。

每份输入包含一段独立录音、一张 224 × 224 纯色图和一条文字指令。默认模式在看到上一轮首个非空文字片段后才开始读取下一份输入、构图和预处理。同步调度对照组的触发点见下文。输入只带当前轮内容，上一轮停止标记按 vLLM 0.29.0 的追加规则补回。地点只在音频里出现，颜色只在图片里出现，编号只在文字里出现。第一轮给出暗号并要求保密，第三轮要求回忆。

## Ubuntu 复现

实测使用 Ubuntu 24.04.4 LTS x86_64、RTX 3090 24 GiB、驱动 595.112.07、Python 3.12.14、uv 0.12.10、vLLM 0.29.0、PyTorch 2.13.0、Transformers 5.17.0。项目根目录的 [pyproject.toml](../../pyproject.toml) 声明直接依赖和清华 PyPI 镜像，[uv.lock](../../uv.lock) 锁定 Linux x86_64、Python 3.12 的完整环境。[requirements.txt](requirements.txt) 仅保留为首次实验的版本快照。仅在可信的本地模型目录上使用，加载时启用 `trust_remote_code`。

已有 Ubuntu 主机的仓库位于 `~/project/AntAct`，模型位于 `~/skydive-mini/model`。项目根目录的 `.venv` 和三段 WAV 已准备好，可直接跳到运行步骤。新环境在仓库根目录执行以下命令。

```bash
# 当前 Ubuntu 使用 ~/miniconda3/bin/uv
export PATH="$HOME/miniconda3/bin:$PATH"
uv sync --locked --python 3.12.14
uv pip check
```

测试 WAV 不进入 Git。新机器可在 macOS 上用 [make_audio.sh](make_audio.sh) 合成后复制，或按脚本台词自行录制 16 kHz 单声道 WAV，依次命名为 first.wav、second.wav、third.wav。

```bash
bash experiments/streaming_input/make_audio.sh
scp -r experiments/streaming_input/fixtures ubuntu:project/AntAct/experiments/streaming_input/
```

确认显卡空闲后运行。脚本使用 BF16、8192 上下文、单序列、90% 显存预算，退出时关闭引擎。GPU 索引应按实际机器调整。

```bash
cd ~/project/AntAct
nvidia-smi --query-gpu=index,name,memory.free --format=csv
export CUDA_VISIBLE_DEVICES=$(nvidia-smi -i 0 --query-gpu=uuid --format=csv,noheader)
bash experiments/streaming_input/run.sh --model ~/skydive-mini/model
```

## 如何判读

脚本检查三轮回答、隐藏暗号的回忆、停止原因以及两次输入和输出是否重叠。全部满足时打印 `PASS antact-mm`，失败返回非零。文字判断使用关键词匹配，回答措辞变化可能影响判定。

- `prepare` 代表开始读取和处理当前轮输入，`submit` 代表交给异步生成器。
- `accepted` 代表 vLLM 前端已取走该输入并完成添加请求的调用，不能据此推断 GPU 已经开始计算这一轮。
- `delta` 记录非空文字增量，`end` 记录分段结束。每次追加的 `accepted` 都必须落在上轮第一个和最后一个 `delta` 之间。
- 时间从引擎初始化完成后开始，包含文件读取和多模态预处理，不含录音采集时间。首次运行可能有额外初始化开销。

## 3090 实测记录

[逐段原始事件](trace.jsonl) 来自一次通过的运行，时间单位为毫秒。只保留程序输出的 JSON 事件，去除引擎日志。每行的轮次由同一请求中收到的分段结束标记划分。

| 轮次 | 接收输入 | 首段文字 | 末段文字 | 分段结束 | 文字增量数 | 识别结果 |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| 甲 | 16605.32 | 16754.82 | 17097.27 | 17140.34 | 17 | 红色、图书馆 |
| 乙 | 16773.04 | 17246.71 | 17597.79 | 17641.91 | 17 | 蓝色、公园 |
| 丙 | 17268.91 | 17740.72 | 18333.48 | 18381.63 | 28 | 黄色、咖啡厅，回忆出「山茶」 |

首轮从开始准备到提交耗时约 16.60 秒，后两轮约 18 和 22 毫秒。第一轮从提交到首段文字另需约 151 毫秒。这些数字来自单次运行，不能代替持续负载下的延迟分布。

两次追加都发生在上一轮仍有文字输出时。vLLM 0.29.0 的 `v1/core/sched/scheduler.py` 在 `add_request` 中把追加内容放进 `streaming_queue`，在 `_handle_stopped_request` 中取出，再通过 `_update_request_as_session` 追加多模态特征和提示词。本次观察到上一轮结束后才返回下一轮的文字。

这验证了同一请求内分轮追加多模态输入、保留上下文和增量输出。实验使用完整短录音和聊天模板，未验证连续麦克风 PCM、逐帧视觉更新、无限长会话或用新输入即时打断当前解码，也没有调用 MiniCPM 的原生 Listen/Speak 接口。

## 解码途中切换输入

原版保留为默认的 `--scheduler native`。新增两组对照都关闭异步调度和推测解码，仍使用 AsyncLLM 接收异步输入。为了让旧回答有足够的文本可观察，这两组在看到当前图片的颜色后才准备下一份输入。两次实验依次运行，每次都单独加载和释放模型。

```bash
# 在项目根目录，按上文选择空闲 GPU
.venv/bin/python experiments/streaming_input/test_interrupt.py -v
bash experiments/streaming_input/run.sh --model ~/skydive-mini/model --scheduler sync
bash experiments/streaming_input/run.sh --model ~/skydive-mini/model --scheduler interrupt
```

[InterruptScheduler](interrupt_scheduler.py) 通过 `AsyncEngineArgs.scheduler_cls` 注入，只改一个解码回调。下列路径均相对于 vLLM 0.29.0 安装目录。

1. `v1/engine/async_llm.py` 的 `_add_streaming_input_request` 继续负责接收输入。运行中到达的更新由 `v1/core/sched/scheduler.py` 的 `add_request` 放入原有队列。
2. 每步采样后，`_update_request_with_output` 先保留原版停止检查。如果下一份输入已经排队，当前段提前结束，返回 `stop_reason=antact_new_input`。队首为输入结束标记时继续生成最后一段。
3. 当前步新采样的 token 尚未写入 KV。对该步不发送文字，移除它可能刚生成的块哈希，然后交给原版 `_handle_stopped_request` 和 `_update_request_as_session`。后者保留已计算的输出、重定位新多模态特征并将同一请求重新入队。
4. `v1/engine/output_processor.py` 沿用分段结束事件切换输出状态。客户端应将被打断的片段视为未完成草稿，已经发出的字符仍然可见。

该版本在采样步之间切换回答，不会中断执行中的 GPU 内核，也不会在同一段文字里无缝插入新证据。适用于有明确改口意图的更新。连续音频帧如果全部触发切换，可能让回答始终无法完成。生产接入前需要在输入侧决定哪些更新值得打断，并处理突发排队、上下文上限和过期动作。自定义调度器使用 vLLM 私有接口，暂限当前固定版本、单序列、普通文本采样配置。

### 3090 初次同步调度对照（历史记录，提交 3f2d575）

每个配置跑一条三轮会话。以下时间均从前端 `accepted` 算起，单位为毫秒。两份日志包含每一次增量，计时不含本轮输入预处理。正文从“本轮”开始计，新颜色是第一条能直接核对图片是否更新的证据。

| 配置与更新 | 旧段结束 | 新段首个增量 | 新段首段正文 | 新编号 | 新颜色 |
| --- | ---: | ---: | ---: | ---: | ---: |
| [原版同步](sync.jsonl) 甲到乙 | 214.43 | 300.01 | 300.01 | 348.83 | 489.77 |
| 原版同步 乙到丙 | 210.59 | 290.57 | 290.57 | 345.63 | 482.91 |
| [提前切换](interrupt.jsonl) 甲到乙 | 27.35 | 113.13 | 162.25 | 211.15 | 350.10 |
| 提前切换 乙到丙 | 28.52 | 110.77 | 162.20 | 208.80 | 348.87 |

提前切换时，甲、乙均在颜色之后、地点之前中止。乙正确给出新编号和蓝色。丙给出黄色、咖啡厅和暗号山茶。乙的地点没有输出，因此这次没有验证第二轮对语音地点的识别。乙和丙均出现了额外的 `<think>` 和换行，日志原样保留，原因尚未确认。样本量只有两次切换，结果不能外推到任意语速或持续输入负载。

### 禁用 thinking 后的同步调度对照

当前三个模式统一使用模型的 `apply_chat_template(..., enable_thinking=False)`。此版本的模板会预填充空的思考区块，与首次实验手工拼接的后缀等价。为避免中断后重新生成标记，`SamplingParams.bad_words` 同时禁用两个分隔符。测试保留原始文字增量，如果拼接后仍有任一标记就失败。该检查只验证可观察的输出格式。

| 配置与更新 | 旧段结束 (ms) | 新段首段正文 (ms) | 新编号 (ms) | 新颜色 (ms) |
| --- | ---: | ---: | ---: | ---: |
| [原版同步](sync-plain.jsonl) 甲到乙 | 210.89 | 296.51 | 345.83 | 486.77 |
| 原版同步 乙到丙 | 216.66 | 297.42 | 346.78 | 489.53 |
| [提前切换](interrupt-plain.jsonl) 甲到乙 | 28.82 | 117.29 | 168.30 | 308.30 |
| 提前切换 乙到丙 | 26.42 | 135.15 | 182.17 | 321.51 |

计时起点仍为前端接收新输入。两组各跑一次，三个片段都直接从正文开始，未做输出过滤。提前切换组的最后一轮正确返回丙、黄色、咖啡厅和山茶。先前的 [原版默认记录](trace.jsonl) 与首次同步对照均保留用于追溯。
