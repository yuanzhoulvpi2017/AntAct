import AVFoundation
import AppKit

final class VoicePanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

@main @MainActor final class VoiceApp: NSObject, NSApplicationDelegate {
  private let connection = Connection()
  private let voice = Dictation()
  private let speaker = AVSpeechSynthesizer()
  private var spokenBuffer = ""
  private var reading = false
  private var dialogue = Dialogue()
  private var online = false
  private var panel: VoicePanel!
  private let state = NSTextField(labelWithString: "正在连接")
  private let draft = NSTextField(labelWithString: "")
  private let history = NSTextView()
  private let field = NSTextField()
  private let level = NSLevelIndicator()
  private var mic: NSButton!
  private var pause: NSButton!
  private var send: NSButton!
  private var review: NSButton!
  private var read: NSButton!
  private var notice = ""
  private var preview = ""
  private var connecting = false
  private var placeholder = "说点什么，或在下方输入文字。"
  static func main() {
    signal(SIGPIPE, SIG_IGN)
    let app = NSApplication.shared
    let delegate = VoiceApp()
    app.setActivationPolicy(.accessory)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let rect = NSRect(x: 0, y: 0, width: 536, height: 246)
    panel = VoicePanel(
      contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.isMovableByWindowBackground = true
    panel.hasShadow = true
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    let glass = NSGlassEffectView(frame: rect)
    glass.style = .regular
    glass.cornerRadius = 24
    let root = NSView(frame: rect)
    glass.contentView = root
    panel.contentView = glass
    func place(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
      view.frame = NSRect(x: x, y: y, width: w, height: h)
      root.addSubview(view)
    }
    func icon(_ name: String, _ title: String, _ x: CGFloat, _ y: CGFloat, _ action: Selector)
      -> NSButton
    {
      let b = NSButton(
        image: NSImage(systemSymbolName: name, accessibilityDescription: title)!, target: self,
        action: action)
      b.isBordered = false
      b.toolTip = title
      b.contentTintColor = .labelColor
      b.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
      place(b, x, y, 32, 32)
      return b
    }
    let logo = NSImageView(
      image: NSImage(systemSymbolName: "waveform", accessibilityDescription: "AntAct")!)
    logo.contentTintColor = .systemTeal
    place(logo, 16, 209, 24, 24)
    let title = NSTextField(labelWithString: "AntAct")
    title.font = .systemFont(ofSize: 15, weight: .bold)
    place(title, 45, 209, 64, 24)
    state.font = .systemFont(ofSize: 12, weight: .medium)
    state.textColor = .secondaryLabelColor
    place(state, 112, 210, 160, 20)
    review = NSButton(checkboxWithTitle: "千问复核", target: nil, action: nil)
    review.toolTip = "开启后，每句音频经 SSH 发至 Ubuntu 本机识别。默认仅发送定稿文字。"
    review.controlSize = .small
    place(review, 284, 209, 93, 24)
    read = icon("speaker.slash", "朗读回答，建议佩戴耳机", 377, 205, #selector(toggleRead))
    pause = icon("pause.circle", "暂停或继续", 414, 205, #selector(togglePause))
    _ = icon("stop.circle", "取消本轮", 451, 205, #selector(cancel))
    _ = icon("xmark", "退出", 488, 205, #selector(quit))
    let divider = NSBox()
    divider.boxType = .separator
    place(divider, 18, 199, 500, 1)
    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    place(scroll, 16, 88, 504, 102)
    history.isEditable = false
    history.isSelectable = true
    history.drawsBackground = false
    history.isVerticallyResizable = true
    history.autoresizingMask = [.width]
    history.textContainer?.widthTracksTextView = true
    history.textContainerInset = NSSize(width: 0, height: 3)
    history.frame = NSRect(origin: .zero, size: scroll.contentSize)
    history.font = .systemFont(ofSize: 15)
    history.string = placeholder
    history.textColor = .secondaryLabelColor
    scroll.documentView = history
    level.levelIndicatorStyle = .continuousCapacity
    level.minValue = 0
    level.maxValue = 1
    level.fillColor = .systemTeal
    place(level, 21, 66, 48, 9)
    draft.font = .systemFont(ofSize: 12, weight: .medium)
    draft.textColor = .secondaryLabelColor
    draft.lineBreakMode = .byTruncatingHead
    place(draft, 78, 59, 433, 21)
    mic = icon("mic", "开始或停止连续听写", 15, 14, #selector(toggleMic))
    field.placeholderString = "输入文字，按回车发送…"
    field.font = .systemFont(ofSize: 14)
    field.controlSize = .large
    field.bezelStyle = .roundedBezel
    field.target = self
    field.action = #selector(submitText)
    place(field, 55, 13, 430, 34)
    send = icon("arrow.up.circle.fill", "发送", 490, 14, #selector(submitText))
    send.contentTintColor = .systemTeal
    send.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 23, weight: .medium)
    panel.center()
    if CommandLine.arguments.contains("--check-panel") {
      paint()
      receive(["ready": true])
      receive(["seq": 1, "kind": "new", "text": "我们去哪里？"])
      receive(["seq": 1, "delta": "可以先去千岛湖，再去黄山。"])
      receive(["seq": 1, "done": true])
      panel.contentView?.layoutSubtreeIfNeeded()
      precondition(!panel.isVisible && !voice.active && history.string.contains("千岛湖"))
      precondition(history.frame.width > 450 && history.frame.height > 80)
      print("PASS hidden voice panel, text display, microphone off")
      NSApp.terminate(nil)
      return
    }
    panel.orderFrontRegardless()
    voice.level = { [weak self] v in self?.level.doubleValue = min(1, sqrt(v * 14)) }
    voice.status = { [weak self] value in
      guard let self else { return }
      self.notice = value
      self.paint()
    }
    voice.draft = { [weak self] value in
      guard let self else { return }
      self.preview = value
      self.draft.stringValue = value.isEmpty ? self.notice : value
      self.draft.textColor = value.isEmpty ? .secondaryLabelColor : .labelColor
    }
    voice.final = { [weak self] value, audio in
      guard let self, self.online else { return }
      self.notice = "听到  " + value
      self.sendRequest("say", value, audio)
    }
    connection.receive = { [weak self] in self?.receive($0) }
    connection.disconnected = { [weak self] in self?.offline() }
    connect()
  }

  private func connect() {
    connecting = true
    dialogue = Dialogue()
    history.string = placeholder
    notice = "本机听写 · 定稿文字发送至 DeepSeek"
    state.stringValue = "正在连接"
    paint()
    connection.open()
  }
  private func offline() {
    online = false
    connecting = false
    voice.stop()
    stopSpeaking()
    dialogue = Dialogue()
    dialogue.status = "连接中断"
    notice = "检查 Ubuntu 和服务部署，点右下角重新连接（新对话）"
    paint()
  }
  private func paint() {
    state.stringValue = dialogue.status
    state.toolTip = dialogue.status
    send.isEnabled = !connecting
    if preview.isEmpty { draft.stringValue = notice }
    mic.isEnabled = online
    mic.image = NSImage(
      systemSymbolName: voice.active ? "mic.fill" : "mic", accessibilityDescription: "连续听写")
    mic.contentTintColor = voice.active ? .systemTeal : .labelColor
    pause.isEnabled =
      online && (dialogue.busy || dialogue.paused || speaker.isSpeaking || speaker.isPaused)
    pause.image = NSImage(
      systemSymbolName: (dialogue.paused || speaker.isPaused) ? "play.circle" : "pause.circle",
      accessibilityDescription: "暂停或继续")
    review.isEnabled = !voice.active
    send.image = NSImage(
      systemSymbolName: online ? "arrow.up.circle.fill" : "arrow.clockwise",
      accessibilityDescription: online ? "发送" : "重新连接")
  }
  private func sendRequest(_ op: String, _ value: String = "", _ audio: Data = Data()) {
    guard online else { return }
    var request = dialogue.request(op, text: value, audio: audio)
    request["reading"] = speaker.isSpeaking
    connection.send(request)
    paint()
  }
  private func receive(_ msg: Packet) {
    if msg["ready"] as? Bool == true {
      online = true
      connecting = false
      dialogue.status = "已连接"
      paint()
      return
    }
    guard let seq = msg["seq"] as? Int, seq >= dialogue.floor else { return }
    if let info = msg["notice"] as? String { notice = info }
    let previous = dialogue.active
    let before = dialogue.transcript
    dialogue.receive(msg)
    if let kind = msg["kind"] as? String {
      switch kind {
      case "hold": speaker.pauseSpeaking(at: .immediate)
      case "play": speaker.continueSpeaking()
      case "keep", "progress": break
      default: stopSpeaking()
      }
    }
    if previous == seq, reading {
      if let delta = msg["delta"] as? String { spokenBuffer += delta }
      if msg["done"] != nil || spokenBuffer.last.map({ "。？！!?\n".contains($0) }) == true {
        let sentence = spokenBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        spokenBuffer = ""
        if !sentence.isEmpty {
          let utterance = AVSpeechUtterance(string: sentence)
          utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
          speaker.speak(utterance)
        }
      }
    }
    if before != dialogue.transcript {
      let follow = history.visibleRect.maxY >= history.bounds.maxY - 12 || msg["kind"] != nil
      history.string = dialogue.transcript
      history.textColor = .labelColor
      if follow { history.scrollToEndOfDocument(nil) }
    }
    paint()
  }
  private func stopSpeaking() {
    spokenBuffer = ""
    speaker.stopSpeaking(at: .immediate)
  }
  @objc private func toggleRead() {
    reading.toggle()
    notice = reading ? "朗读开启 · 建议使用耳机，避免回声" : "朗读已关"
    paint()
    if !reading { stopSpeaking() }
    read.image = NSImage(
      systemSymbolName: reading ? "speaker.wave.2" : "speaker.slash",
      accessibilityDescription: "朗读回答")
  }
  @objc private func toggleMic() {
    if voice.active {
      voice.stop()
      return
    }
    voice.review = review.state == .on
    Task { await voice.start() }
  }
  @objc private func submitText() {
    if connecting { return }
    if !online {
      connect()
      return
    }
    let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    field.stringValue = ""
    sendRequest("say", text)
  }
  @objc private func togglePause() {
    if dialogue.paused {
      sendRequest("resume")
    } else if speaker.isPaused {
      sendRequest("resume")
    } else if !dialogue.busy && speaker.isSpeaking {
      sendRequest("pause")
    } else {
      voice.discard()
      stopSpeaking()
      sendRequest("pause")
    }
  }
  @objc private func cancel() {
    voice.discard()
    stopSpeaking()
    sendRequest("cancel")
  }
  @objc private func quit() { NSApp.terminate(nil) }
  func applicationWillTerminate(_ notification: Notification) {
    voice.stop()
    stopSpeaking()
    connection.close()
  }
}
