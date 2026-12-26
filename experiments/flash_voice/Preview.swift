import AppKit
import SwiftUI

/// The panel is never ordered on screen. The preview session has no preferences,
/// SSH transport or live audio input. These messages exercise the production UI.
@MainActor func checkPanel(_ panel: NSPanel, host: NSHostingView<VoiceView>, session: VoiceSession)
  async
{
  let output = ProcessInfo.processInfo.environment["ANTACT_PREVIEW"]
  precondition(Connection().browserPrepared)
  func render(_ name: String, size: NSSize? = nil) async {
    precondition(!panel.isVisible)
    for _ in 0..<3 {
      panel.contentView?.layoutSubtreeIfNeeded()
      CATransaction.flush()
      await Task.yield()
    }
    let rect = host.bounds
    let standard = NSSize(
      width: PanelLayout.compact.width,
      height: session.expanded ? PanelLayout.tall : PanelLayout.compact.height)
    precondition(rect.size == (size ?? standard))
    guard let output else { return }
    let bitmap = host.bitmapImageRepForCachingDisplay(in: rect)!
    host.cacheDisplay(in: rect, to: bitmap)
    try! bitmap.representation(using: .png, properties: [:])!.write(
      to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
  }
  precondition(panel.styleMask.contains(.resizable) && panel.minSize == PanelLayout.minimum)
  precondition(panel.contentView is NSGlassEffectView && panel.alphaValue == 1)
  precondition(session.pinned && panel.level == .floating)
  session.pinned = false
  precondition(panel.level == .normal && !panel.collectionBehavior.contains(.canJoinAllSpaces))
  session.pinned = true
  precondition(panel.level == .floating && panel.collectionBehavior.contains(.canJoinAllSpaces))
  if Connection.local {
    session.beginSetup()
    session.theme = .light
    await render("setup")
    session.theme = .dark
    await render("setup-dark")
    session.configuring = false
    let agent = Connection()
    var ready = false
    var replied = false
    agent.receive = { packet in
      if packet["ready"] as? Bool == true { ready = true }
      if packet["kind"] as? String == "cancel" { replied = true }
    }
    agent.open(key: "offline-local-test")
    for _ in 0..<400 {
      if ready { break }
      try? await Task.sleep(for: .milliseconds(100))
    }
    precondition(ready, "Bundled AgentScope did not start")
    agent.send(["op": "cancel", "seq": 1])
    for _ in 0..<50 {
      if replied { break }
      try? await Task.sleep(for: .milliseconds(100))
    }
    agent.close()
    precondition(replied, "Local agent pipe did not answer")
    print("PASS local Swift to AgentScope handshake and cancel, no model request")
  }
  session.receive(["ready": true])
  session.theme = .light
  await render("welcome")
  session.theme = .dark
  await render("welcome-dark")
  session.theme = .light
  session.input = "用浏览器怎么打开 B 站？"
  session.submit()
  precondition(session.input.isEmpty && session.dialogue.turns.first?.pending == true)
  session.receive(["seq": 1, "kind": "message", "text": "用浏览器怎么打开 B 站？"])
  session.receive(["seq": 1, "delta": "在地址栏输入 bilibili.com，按回车就能打开。进入首页后，点顶部搜索框，输入想找的视频或 UP 主。"])
  session.receive(["seq": 1, "done": true])
  session.listening = true
  for x in [0.007, 0.025, 0.063, 0.04, 0.018, 0.006, 0.038, 0.014, 0.008] { session.meter.push(x) }
  await render("chat")
  session.theme = .dark
  await render("chat-dark")
  session.request("say", "我想直接搜索芒果 TV，有没有快捷键？")
  session.receive(["seq": 2, "kind": "message", "text": "我想直接搜索芒果 TV，有没有快捷键？"])
  session.receive(["seq": 2, "delta": "按 ⌘L 聚焦地址栏，输入「芒果 TV」，再按回车。"])
  session.draft = "明白了，那在手机上呢"
  await render("active-dark")
  session.input = "先只讲 Mac 上的操作"
  await render("typing")
  session.draft = ""
  session.request("say", "是的，确定。")
  session.receive(["seq": 3, "kind": "message", "text": "是的，确定。"])
  precondition(
    session.caption.isEmpty && session.dialogue.active == 3
      && session.dialogue.turns.last?.question == "是的，确定。")
  precondition(!session.input.isEmpty)
  session.togglePause()
  session.receive(["seq": 4, "kind": "pause", "state": "paused"])
  session.receive(["seq": 2, "delta": "过期回复"])
  precondition(!session.dialogue.turns.last!.answer.contains("过期回复"))
  session.input = ""
  session.theme = .light
  await render("paused")
  session.theme = .dark
  session.listening = false
  session.toggleSize()
  session.togglePause()
  session.receive(["seq": 5, "kind": "resume"])
  for i in 1...24 {
    session.receive(["seq": 5, "delta": "第 \(i) 句。你   可以在长回答中随时插话，也能向上翻看之前的消息。\n"])
    host.layoutSubtreeIfNeeded()
  }
  session.receive(["seq": 5, "delta": "这里是最后一句。"])
  session.receive(["seq": 5, "done": true])
  precondition(
    session.dialogue.turns.count == 4 && session.dialogue.turns.last!.answer.hasSuffix("最后一句。"))
  await render("expanded")
  session.toggleSize()
  session.theme = .light
  await render("long")
  session.input = String(repeating: "很长的输入文字", count: 30) + "末尾"
  session.draft = String(repeating: "另一句很长的语音草稿", count: 5)
  await render("long-input")
  session.draft = ""
  session.input = ""
  session.request("say", "发送测试消息")
  session.receive(["seq": 6, "kind": "message", "text": "发送测试消息"])
  session.receive(["seq": 6, "tool": "点击控件"])
  precondition(session.status == "点击控件")
  let confirmation: Packet = ["seq": 6, "approval": "发送消息 · travel.example", "id": 77]
  session.receive(confirmation)
  session.decide(76, allow: true)
  precondition(session.status == "待确认")
  await render("approval")
  session.cancel()
  session.receive(confirmation)
  precondition(session.dialogue.approval == nil && session.dialogue.operation == nil)
  session.link = .offline
  await render("offline")
  session.receive(["ready": true])
  session.listening = true
  let topic = "写一篇 500 字的文章，介绍彩虹的形成和长城的修建。"
  session.request("say", topic)
  session.receive(["seq": 1, "kind": "message", "text": topic])
  session.receive(["seq": 1, "delta": "先讲彩虹怎么形成，再讲长城是怎么修建的，可以吗？"])
  session.receive(["seq": 1, "done": true])
  session.request("say", "是的，确定。")
  precondition(session.dialogue.turns.last?.question == "是的，确定。")
  session.receive(["seq": 2, "kind": "message", "text": "是的，确定。"])
  session.receive(["seq": 2, "delta": "雨后的天空，常会挂起一道彩虹。它的形成，离不开阳光和水滴的配合。"])
  await render("confirmation")
  session.theme = .dark
  await render("confirmation-dark")
  session.receive(["ready": true])
  session.listening = false
  session.theme = .light
  session.toggleSize()
  session.request("say", "用 Markdown 介绍一下这个测试。")
  session.receive(["seq": 1, "kind": "message", "text": "用 Markdown 介绍一下这个测试。"])
  let markdown = """
    ## 验证本机对话
    1. 点击 **麦克风**，说一句话。
    2. 输入 `你好`，再看 [使用说明](https://example.org)。

    > 本机处理语音，定稿后再发送。

    | 功能 | 运行位置 | 状态 |
    | --- | --- | ---: |
    | 听写 | Mac | 已开启 |
    | 对话 | DeepSeek | 就绪 |

    ```python
    print("你好，世界")
    ```
    """
  for part in [String(markdown.dropLast(5)), String(markdown.suffix(5))] {
    session.receive(["seq": 1, "delta": part])
    await Task.yield()
  }
  session.receive(["seq": 1, "done": true])
  await render("markdown")
  session.theme = .dark
  await render("markdown-dark")
  session.toggleSize()
  await render("markdown-compact")
  session.transparency = 0
  await render("solid")
  session.transparency = 1
  await render("glass")
  precondition(panel.alphaValue == 1)
  session.transparency = VoiceSession.defaultTransparency
  let larger = NSSize(width: 735, height: 516)
  panel.setContentSize(larger)
  panel.delegate?.windowDidEndLiveResize?(
    Notification(name: NSWindow.didEndLiveResizeNotification, object: panel))
  precondition(session.expanded)
  await render("resized", size: larger)
  session.toggleSize()
  precondition(
    panel.frame.width == larger.width && panel.frame.height == PanelLayout.compact.height)
  session.toggleSize()
  precondition(panel.frame.size == larger)
  session.resetWindow()
  precondition(!session.expanded && panel.frame.size == PanelLayout.compact)
  print("PASS resizable glass panel, pin toggle, transparency, manual size and reset")
  print(
    "PASS hidden panel, typed and spoken input, acknowledgement, pause, resume, themes, long answers, Markdown and connection loss"
  )
}
