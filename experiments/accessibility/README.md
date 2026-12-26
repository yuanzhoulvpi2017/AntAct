# AntAct 的 macOS 执行器

`bash experiments/accessibility/demo.sh` 与 `bash experiments/skyfall/run.sh` 都启动 [AntAct Pilot](../skyfall/README.md)。首次使用先执行 `bash experiments/skyfall/setup.sh`。

`AXCatalog.swift` 负责当前窗口快照、控件校验、Spotlight 和操作执行。`AXRecorder.swift` 提供音频采集。原来的双代理程序可在历史提交 `32c96b8` 查阅。目录中的计算器演示及 `smoke.sh` 是独立的早期实验，不属于 Pilot 的运行路径。
