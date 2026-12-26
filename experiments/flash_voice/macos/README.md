# AntAct 本机版 · macOS 26 及以上

## 换一台 Mac 使用

打开「苹果菜单 → 关于本机」。看到 Apple M 系列芯片就选 `arm64`，看到 Intel 处理器就选 `x86_64`。把对应的 DMG 复制到新电脑即可，安装后不需要项目目录、Python、uv、SSH 或 Ubuntu。

1. 打开 DMG，将 **AntAct.app** 拖到「应用程序」，推出磁盘映像，从「应用程序」启动。
2. 在 DeepSeek、Moonshot、智谱 GLM 和 OpenAI 中选择[服务商与模型](../README.md#模型与密钥)，填入对应的 API Key，点击「保存并开始」。可在「模型与密钥」为主 Agent、子 Agent 和看图模型分别选择型号。每个角色实际调用时才会由对应服务商验证密钥。
3. 先试试文字输入「用计算器算 89 乘 78」。点麦克风时再允许麦克风和语音识别权限。连续听写需要系统支持本机中文识别。若当前 Mac 缺少这一能力，仍可打字。
4. 需要网页操作时另装 Google Chrome。默认临时窗口使用独立浏览器资料。若要沿用登录，在设置选「沿用登录」，点击「准备并显示扩展」，在 Chrome 的 `chrome://extensions` 打开开发者模式，选择「加载已解压的扩展程序」，载入 Finder 所选文件夹。点击 AntAct 扩展图标来新建专用窗口。移动或更新 App 后重新准备并在 Chrome 里重新加载扩展。
5. 可选的[看图补点](../README.md#看图补点)让同一个桌面子助手在专用标签内完成单击或连续操作。执行时会将操作前后的网页截图发给看图模型。沿用登录时需重新准备并加载带调试权限的扩展。关闭后再次更新并加载扩展可移除这项权限。
5. 需要[桌面子助手](../README.md#用鼠标和键盘操作-mac)时，打开「AntAct 设置 → 权限」，分别申请「辅助功能」和「屏幕录制」。没有系统弹窗时可点「前往设置」。回到权限页检查状态，如果录屏未生效，退出并重新打开 AntAct。桌面任务会自动将目标窗口截图和局部放大图发给当前看图模型的服务商。普通点击和搜索直接执行，识别到发送消息、邮件或修改文件时会请求确认。请避开敏感窗口。

<img src="../previews/setup.png" width="548" alt="首次启动时选择服务商、模型并输入 API Key">

点右上角的滑杆或按 `⌘,` 打开[设置](../README.md#选择工具与子-agent)。在「工具」和「子 Agent」里选择允许使用的能力。打开「仅对话」会暂时停用全部可选工具和桌面助手，保留当前选择。工具设置在下条消息或恢复回答时生效。

麦克风音频、临时字幕和 AgentScope 会话在 Mac 上处理。密钥保存在本机[钥匙串](https://developer.apple.com/documentation/security/keychain-services)，只通过应用的私有管道传给本机助手。安装包不含任何个人密钥。提交的文字和工具结果（可能包含网页文字）会发给所选服务商，按对应账户计费。浏览器沿用登录时，同站账号状态可能同步影响其他窗口。

本版是自用测试包，默认用 Apple Development 签名，未使用 Developer ID 签名或经 Apple 公证。其他 Mac 下载或接收后可能被系统拦截，请核对来源并参阅 [Apple 的应用打开说明](https://support.apple.com/zh-cn/102445)。受管理的 Mac 可能要求经过公证的应用。

### 钥匙串与更新

0.1.2 开始沿用同一签名身份。从临时签名升级时，macOS 可能再次要求授权。如果是你刚打开的 AntAct 正在请求对应服务商的条目（如 `com.antact.voice.local.deepseek`），可以在系统弹窗输入「登录」钥匙串密码并选「始终允许」。单次「允许」只对本次读取生效。之后保持签名身份和应用标识一致，系统就能识别更新。更换签名身份或锁定钥匙串后仍可能需要授权。参阅 [Apple 钥匙串权限](https://support.apple.com/zh-cn/guide/mac-help/kychn002/mac)和[代码签名标识](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/)。

## 从源码构建

构建机需要 macOS、Xcode、uv、Python 3.9+ 和依赖下载权限。默认从构建机钥匙串选择 Apple Development 证书。存在多张证书时，用 `--identity` 或本机环境变量 `ANTACT_SIGN_IDENTITY` 指定同一张证书的名称或指纹。找不到证书时构建会停止。仅临时试用可显式传入 `--ad-hoc`，后续更新可能重新要求钥匙串授权。

只在本机运行构建脚本，不向 GitHub 上传 DMG。使用当前芯片架构时可以省略 `--arch`。同时构建两份需要支持两种架构的 Xcode 和运行环境，例如可运行 Intel 程序的 Apple 芯片 Mac。

```bash
python3 experiments/flash_voice/macos/package.py --arch both
python3 experiments/flash_voice/macos/verify_dmg.py --chrome dist/AntAct-*.dmg
```

产物在仓库根目录的 `dist/`。构建使用 SwiftUI、AppKit 和 AVAudioEngine，保留本机浮窗及声学回声消除。编译开关 `LOCAL_AGENT` 让应用直接通过标准输入输出和包内的 Python 3.12、AgentScope 及 Playwright 通信。在仓库根目录执行 `bash experiments/flash_voice/run.sh` 会从当前源码构建并打开 `.tools/flash/AntAct.app`，与 DMG 使用同一份打包代码、应用标识和本机后端。源码、依赖锁及签名选项未变时复用本地构建。只构建不打开可加 `--build`。要使用原来的 Ubuntu 后端，运行 `bash experiments/flash_voice/run.sh --ssh`。

依赖从两份 uv 锁文件导出并校验哈希。Intel 版单独锁定具备该架构预编译包的间接依赖 `cryptography`，见 [intel.txt](intel.txt)。升级时需复核兼容性。Chrome 扩展注册的是安装后应用内解释器的绝对路径。

构建时使用空白目录、虚拟 Key 和本机模拟的 DeepSeek 响应测试浮窗、助手进程、流式回复、工具注册和扩展准备。`verify_dmg.py` 会挂载自己构建的 DMG，将应用复制到带空格和中文的临时路径，卸载镜像并重复测试。它还会离线检查四家服务商的请求地址、密钥、模型、图片输入和工具调用。`--chrome` 另用本机 Chrome 的临时无头会话和模拟网站验证操作。测试不会访问日常 Chrome 标签或调用真实模型。

以下测试在本机编译并签名两份不同的程序。第一份向随机测试条目写入虚拟值，第二份在禁止交互的状态下读取，再由第一份清理。测试不会读取应用保存的真实 Key。

```bash
python3 experiments/flash_voice/macos/test_signing.py
```
