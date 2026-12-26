# AntAct Voice

点麦克风后使用 Mac 本机中文听写，字幕边说边更新。停顿约 0.8 秒后等待最终转写，定稿才进入对话。同一窗口的语音和文字共用一份记忆。助手可以读取和操作 Chrome 专用窗口中的网页，也可以计算和查询时间。

<img src="previews/active-dark.png" width="548" alt="现代深色浮窗，麦克风与实时字幕，回答时可暂停">

上图是用固定对话离屏渲染的深色示例。[查看浅色示例](previews/chat.png)

## 阅读和复制回答

助手回答会边生成边显示 Markdown，支持标题、加粗、链接、嵌套列表、引用、表格及代码块。长代码和宽表格可横向滚动。右键点回答可选择「复制 Markdown」或「复制纯文本」，代码块右上角可以单独复制代码。你的消息保留原文。

开启朗读后，助手会读正文和链接文字，跳过围栏代码块。浮窗只允许点击 HTTP 和 HTTPS 链接，图片显示替代文字，不自动下载。

<img src="previews/markdown.png" width="548" alt="浮窗内的 Markdown 回复，包含标题、列表、表格和代码复制按钮">

## 本机安装版

参阅 [Mac 安装与打包说明](macos/README.md)。DMG 版本自带助手和运行环境，首次启动输入自己的 DeepSeek Key。浏览器扩展可直接从浮窗设置中准备。下文的 SSH 和部署步骤仅适用于开发版。

## 使用 SSH 开发版

在 Mac 仓库根目录运行以下命令。当前 Ubuntu 已经部署好，打开窗口时才通过 SSH 启动后端。

```bash
bash experiments/flash_voice/run.sh
```

- 看到「就绪」后，可以打字或点左下角麦克风。首次需要允许麦克风和语音识别，系统需支持本机中文听写。退出窗口结束会话。断线不自动重发，点重连会开始新对话。
- 点右上角的滑杆图标打开设置。外观默认跟随系统，也可指定「现代浅色」或「现代深色」，保存在 Mac 上。底色、正文和输入框参考 VS Code 的 Light Modern 与 Dark Modern。
- 输入框显示本机正在听写的内容。同步打字时，字幕移至输入框上方。定稿和打字都会显示在对话里。阅读长回答时，点双箭头展开或收起，向上滚动后可点向下箭头回到最新消息。
- 试说「写一篇约 500 字介绍彩虹形成和长城修建的文章，先问我是否按这个主题写」，等它提问后说「是的，确定」。这句话会直接进入同一个助手的上下文。生成中插话会从已有上下文重新续答，可能稍有停顿，也可能中断正在进行的浏览器操作。
- 默认不朗读。点扬声器可开启本机中文朗读。开麦时会自动启用 [macOS 声学回声消除](https://developer.apple.com/videos/play/wwdc2019/510/)，播放视频、音乐或朗读时仍可插话。在设置里可以查看实际收音模式。
- 回声消除针对这台 Mac 的外放声，无法区分房间里不同的人或另一台设备的声音。系统的[其他音频衰减](https://developer.apple.com/videos/play/wwdc2023/10235/)设为最低，外放音量仍可能略有变化。启动失败时会提示已切换到普通收音。中途切换设备导致收音停止时，请重新点麦克风。
- 试说「我的行程代号是白鹭，给我详细介绍北京的十处景点」，中间说「嗯，yes yes」，再说「先停一下」「改成杭州，只说代号和城市」。也可以手动暂停、继续或取消。语音暂停要等到断句和语义判定，想立刻截住生成时请按暂停键。
- 语音识别只使用本机，音频不上传。听写超时或失败会显示提示。本机听写的时长和识别效果受系统限制。

## 在新窗口里沿用 Chrome 登录

在浮窗设置的「浏览器」中选择「沿用登录」或「临时窗口」。没有安装本机连接组件时默认使用临时窗口。安装组件后首次启动默认沿用登录，手动选过的模式会保留。只能在没有进行中的任务时切换。

1. 首次安装或更新扩展时，从仓库根目录运行 `bash experiments/flash_voice/run.sh --install-extension`。这会在本机准备扩展目录和当前用户的 [Chrome 原生消息组件](https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging)，不修改已打开的窗口。
2. 在想沿用登录的 Chrome 用户资料中进入 `chrome://extensions/`，打开「开发者模式」，选「加载已解压的扩展程序」。按 ⇧⌘G，粘贴下面的目录并选取。更新时在扩展卡片点重新加载即可。[Chrome 安装说明](https://developer.chrome.com/docs/extensions/get-started/tutorial/hello-world#load-unpacked)

   ```text
   ~/Library/Application Support/AntAct/VoiceBridge/Extension
   ```

3. 在工具栏的扩展菜单点「AntAct · 专用窗口」。图标显示 ON 后，AntAct 会使用它新建的窗口。回到浮窗说「打开 B 站」。首次连接前已打开的标签页不会列入助手的标签列表。你手动打开的标签不会被接管，把专用标签拖出窗口也会使它失去授权。
4. 再次点击扩展图标即可断开。断开时保留标签，下一次连接另开新窗口。若提示未连接，请先点扩展，再告诉助手继续。沿用登录时不会自动退回空白的临时浏览器。

扩展需要 HTTP / HTTPS 网站访问权限和本机消息权限。Chrome 的站点授权范围比扩展实际操作的专用窗口更广，窗口限制由扩展代码执行。它不要求 Cookies、调试器或浏览历史权限。同一资料内的网站登录、退出、购物车等状态可能同步到原窗口。网站可能拒绝模拟按键、弹出单独的窗口或要求重新验证。需要隔离时选择「临时窗口」。该模式会启动单独的 Playwright Chrome，退出浮窗时关闭。

## 可以直接试的操作

- 「用浏览器打开 https://example.com ，告诉我网页标题。」然后说「点页面上的链接」「返回上一页」。
- 「在浏览器里打开必应，输入芒果 TV 并按回车。」助手通过当前网页提供的输入框和按钮操作。遇到验证码、登录要求或页面控件不可用，可能无法完成。
- 「用计算器算 1823 × 987 + 11」「查一下东京现在几点」。这两项在 Ubuntu 执行，不打开桌面应用。
- 浮窗顶部显示当前动作。工具识别到发送社交消息、发邮件、修改或删除文件时，需点击「确认执行」。点「拒绝」或 38 秒未确认会停止本轮浏览器操作。判断依赖模型申报和部分控件标签，无法覆盖任意网站的实际效果。暂停或取消不会撤销已提交的操作。

定稿、文字历史和工具结果会经 Ubuntu 发给 DeepSeek Flash，使用已有额度。网页结果包含标题、站点、可见文字和控件标签，临时窗口还返回网址路径。登录后可见的个人信息可能出现在这些文字中。工具不上传桌面截图。不要在专用窗口处理敏感信息。

## 部署和测试

需要 macOS 26+、Swift 工具链及相应 SDK、Python 3、uv 和可免交互连接的 SSH 别名 `ubuntu`。浏览器功能使用 Mac 已安装的 Google Chrome。首次构建用 uv 在 `.tools/flash/browser` 建立 Python 3.11 环境，保留它与应用的相对位置。Ubuntu 需有 uv 和 Python 3.12。密钥只在 Ubuntu 读取，支持进程环境变量 `DEEPSEEK_API_KEY` 或用户独享、权限 600 的 `~/.config/antact/deepseek.env`，单行格式为 `DEEPSEEK_API_KEY=值`。

```bash
# 从仓库根目录执行
bash experiments/flash_voice/deploy.sh
bash experiments/flash_voice/run.sh --build
bash experiments/flash_voice/run.sh --test
bash experiments/flash_voice/run.sh --check-panel
# 可选实机对照，需终端已有麦克风权限。会短时开麦并先后朗读两次「回声测试」
bash experiments/flash_voice/run.sh --check-echo
# Chrome for Testing、一次性资料目录、模拟登录状态，不连接日常 Chrome 或模型
bash experiments/flash_voice/run.sh --test-extension
# 导出各状态的示例到 .tools/flash/previews/，不开麦、不连接后端
bash experiments/flash_voice/run.sh --preview
# 以下测试调用真实 API，仅使用固定样本
bash experiments/flash_voice/deploy.sh --test
.tools/flash/test-voice --online
# 真实模型、SSH 和本机无头 Chrome，网页内容由本地测试程序提供
bash experiments/flash_voice/run.sh --test-browser
```

部署脚本将后端、测试和依赖锁复制到 Ubuntu 的 `~/project/AntAct-flash`，通过 uv 建立独立虚拟环境。不安装常驻服务。升级后关闭旧浮窗再启动，新连接才会加载新版后端。

## 本轮验证

| 验证 | 结果 |
| --- | --- |
| 合成 PCM 和输入状态 | 16、44.1、48 kHz 转换，背景噪声、预卷、长句、顺序、丢弃迟到回调通过 |
| 语音处理 | 9 声道选取、单声道、启动回退、旧输入丢弃和设备中断检查通过 |
| Mac 内建麦克风和扬声器 | 一次先后对照中，普通收音和消回声的朗读电平分别为 −26.1、−63.5 dBFS，触发开口检测分别为 1、0 次。对照只统计音量和次数，不运行听写或模型，不保存声音 |
| 真实 DeepSeek Flash | 助手追问后收到「是的，确定」并完成文章，附和后续答、暂停和改口、否定后保留行程代号、取消通过 |
| Playwright | 独立 Chrome 上的表单填写和回车、点击、标签切换和关闭、后退、滚动、拒绝确认、过期控件检查 |
| Chrome 扩展 | 在临时测试资料里加载实际扩展和本机组件，模拟登录状态跨窗口可见。原标签、手动标签和拖出的标签不受控制。断开后停止操作 |
| Mac 经 SSH 到独立环境 | 真实 AgentScope 根据离线测试页返回「湖蓝七号」，调用计算和时钟工具。导航中取消后旧任务没有继续点击，同一会话下一句能重新打开并读取网页 |
| 浮窗 | 编译、签名、现代深浅外观、同时打字和听写、简短答复、过期消息、长文本、断线状态通过离屏检查 |
| 待验证 | 视频外放与本人同时说话时的听写准确率、不同设备和环境下的误触发、朗读暂停与恢复、端到端语音延迟 |

详见[交互目标和验收方法](DESIGN.md)。
