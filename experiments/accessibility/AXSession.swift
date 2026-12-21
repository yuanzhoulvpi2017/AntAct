import AppKit

/// A fresh utterance revokes the old proposal before any network round trip.
@MainActor
final class AXSession: NSObject, NSApplicationDelegate {
  private let panel = AXPanel(), recorder = AXRecorder()
  private let a = AXTransport(.observer), b = AXTransport(.planner)
  private var aReady = false, bReady = false, listening = false
  private var observerState = "A 正在加载"
  private var revision = 0, voiceID: Int?
  private var heard = "", prior = "", scene = "", opened = ""
  private var proposal: String?
  private var snapshot: AXCatalog?
  private var tasks: [[String: Any]] = []
  private var busy = false
  private var records: Diagnostics?
  private var timeout: Task<Void, Never>?

  func applicationDidFinishLaunching(_ notification: Notification) {
    signal(SIGPIPE, SIG_IGN)
    panel.ready = false
    panel.onQuit = { NSApp.terminate(nil) }
    panel.onCancel = { [weak self] in self?.cancel() }
    panel.onConfirm = { [weak self] in self?.confirm() }
    panel.onText = { [weak self] text in self?.submit(text) }
    panel.onMic = { [weak self] in self?.toggleMic() }
    recorder.onVoiceStart = { [weak self] in self?.voiceStarted() }
    recorder.onPhrase = { [weak self] pcm, jpeg in self?.spoken(pcm, jpeg) }
    recorder.onError = { [weak self] error in self?.cancel(error) }
    panel.show()
    show("正在连接 Ubuntu", "B 就绪后可以先用文字。麦克风和屏幕默认关闭。")
    do {
      try b.start { [weak self] event in self?.fromB(event) }
      try a.start { [weak self] event in self?.fromA(event) }
    } catch { show("SSH 启动失败", error.localizedDescription) }
  }

  func applicationWillTerminate(_ notification: Notification) {
    invalidate()
    recorder.stop()
    try? records?.log("stop", ["reason": "退出"])
    a.close()
    b.close()
  }

  private func show(_ status: String, _ detail: String, working: Bool = false) {
    busy = working
    panel.update(status: status, heard: heard, detail: detail, confirmation: proposal != nil,
                 listening: listening, busy: working)
  }

  private func ready() {
    panel.ready = bReady
    if !busy && !listening && proposal == nil && heard.isEmpty {
      show(observerState + (bReady ? "  ·  B 已就绪" : "  ·  B 连接中"),
           "试试「打开计算器，然后计算八十九乘七十八等于多少」。每项操作先预览，确认后才执行。")
    }
  }

  private func log() throws -> Diagnostics {
    if let records { return records }
    let store = Diagnostics()
    try store.start()
    records = store
    return store
  }

  private func invalidate() {
    timeout?.cancel()
    if busy || proposal != nil { try? b.send(["cancel": revision]) }
    proposal = nil
    snapshot = nil
    voiceID = nil
    revision += 1
    busy = false
  }

  private func cancel(_ reason: String = "已取消，已执行的操作不会撤回") {
    try? records?.log("cancel", ["id": revision])
    invalidate()
    listening = false
    recorder.stop()
    prior = ""
    heard = ""
    show("已停止", reason)
  }

  private func replace() {
    prior = (busy || proposal != nil) ? heard : ""
    invalidate()
    opened = ""
    scene = ""
    heard = ""
  }

  private func deadline(_ label: String) {
    timeout?.cancel()
    let id = revision
    timeout = Task {
      do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
      if id == revision && busy { cancel(label + " 超时，旧结果已作废") }
    }
  }

  private func submit(_ text: String) {
    guard bReady else { return }
    replace()
    heard = text
    requestPlan()
  }

  private func toggleMic() {
    if listening { cancel("麦克风已关闭"); return }
    guard aReady else {
      if !busy && proposal == nil { show(observerState, "现在可以用文字。等 A 就绪后再点击麦克风。") }
      return
    }
    replace()
    listening = true
    let start = revision
    show("准备收音", "新语音会立即打断旧操作。", working: true)
    Task {
      do {
        try await recorder.start(excluding: panel.windowID, withScreen: panel.withScreen)
        if revision == start && listening { show("正在听", "请说出指令，停顿后会自动提交。") }
      } catch {
        if revision == start { cancel(error.localizedDescription) }
      }
    }
  }

  private func voiceStarted() {
    guard listening else { return }
    if busy || proposal != nil || !heard.isEmpty { replace() }
    else { invalidate() }
    voiceID = revision
    show("正在听", "已经暂停旧指令，等待本句结束。", working: true)
  }

  private func spoken(_ pcm: Data, _ jpeg: Data?) {
    guard listening, voiceID == revision else { return }
    voiceID = nil
    if !panel.continuous { listening = false; recorder.stop() }
    do {
      try log().request(revision, image: jpeg, pcm: pcm, metadata: ["mode": "observer"])
      var message: [String: Any] = ["id": revision, "audio": pcm.base64EncodedString()]
      message["tasks"] = Array(tasks.suffix(3))
      message["image"] = jpeg?.base64EncodedString()
      show("A · MiniCPM", "正在转写本句…", working: true)
      try a.send(message)
      deadline("A")
    } catch { cancel("录音保存或传输失败") }
  }

  private func fromA(_ event: [String: Any]) {
    if event["offline"] != nil {
      aReady = false
      observerState = "A 离线，可用文字"
      if listening || (busy && snapshot == nil) { cancel(observerState) }
      ready()
      return
    }
    if event["mode"] as? String == "observer" && event["ready"] as? Bool == true {
      aReady = true
      observerState = "A 已就绪"
      ready()
      return
    }
    guard event["id"] as? Int == revision, busy, snapshot == nil else { return }
    if let partial = event["heard"] as? String {
      heard = partial
      show("A · MiniCPM", "正在概括画面…", working: true)
      return
    }
    timeout?.cancel()
    try? records?.log("observer", event)
    guard let text = event["text"] as? String, !text.isEmpty else {
      show("未提交", event["error"] as? String ?? "未识别到完整语音，请重说或输入文字。")
      return
    }
    heard = text
    scene = event["scene"] as? String ?? ""
    requestPlan()
  }

  private func requestPlan() {
    let id = revision
    let catalog = AXCatalog()
    catalog.shouldStop = { [weak self] in self?.revision != id }
    catalog.onPressed = { [weak self] button in
      guard let self, self.revision == id else { return }
      do {
        try self.b.send(["id": id, "receipt": "step", "detail": button])
        try self.records?.log("pressed", ["id": id, "button": button])
      } catch { self.cancel("无法记录动作，停止后续操作") }
    }
    do {
      var packet = try catalog.capture(includeApps: opened.isEmpty)
      let active = packet["app"] as? String ?? ""
      if !opened.isEmpty && active != opened {
        show("已暂停", "打开后前台应用发生变化，请重新发出指令。")
        return
      }
      // Only send application names mentioned by the user, never the installed inventory.
      let names = packet["apps"] as? [String] ?? []
      packet["apps"] = names.filter { heard.localizedCaseInsensitiveContains($0) }
      let count = (packet["buttons"] as? [String])?.count ?? 0
      packet["text"] = heard
      packet["prior"] = prior
      packet["id"] = id
      packet["scene"] = opened.isEmpty ? scene : ""
      packet["after_open"] = !opened.isEmpty
      try log().log("plan_request", ["id": id, "text": heard, "app": active, "buttons": count])
      snapshot = catalog
      show("B · DeepSeek", "当前应用「" + active + "」，可选按钮 " + String(count) + " 个。正在选择…", working: true)
      try b.send(packet)
      deadline("B")
    } catch { cancel(error.localizedDescription) }
  }

  private func fromB(_ event: [String: Any]) {
    if let list = event["tasks"] as? [[String: Any]] {
      tasks = list
      panel.updateTasks(list)
      try? records?.log("task_list", ["tasks": list])
      return
    }
    if event["offline"] != nil {
      bReady = false
      panel.ready = false
      cancel("B 已离线，请检查 Ubuntu 环境与密钥配置后重启")
      return
    }
    if event["mode"] as? String == "agent_b" && event["ready"] as? Bool == true {
      bReady = true
      ready()
      return
    }
    guard let catalog = snapshot, event["id"] as? Int == revision, busy, proposal == nil else { return }
    timeout?.cancel()
    try? records?.log("planner", event)
    guard let plan = event["plan"] as? String else {
      show("B 未提交动作", event["error"] as? String ?? "无有效计划")
      return
    }
    guard plan != "WAIT" else {
      show("B · WAIT", opened.isEmpty ? "没有匹配到可执行操作。可重新说或输入指令。" : "已打开「" + opened + "」，没有后续可执行按钮。")
      return
    }
    do {
      let description = try catalog.describe(plan)
      proposal = plan
      show("待确认 · 可改口或取消", description + "\n" + plan)
    } catch {
      try? b.send(["id": revision, "receipt": "failed", "detail": error.localizedDescription])
      show("已拦截", error.localizedDescription)
    }
  }

  private func confirm() {
    guard let plan = proposal, let catalog = snapshot, !busy else { return }
    proposal = nil
    let id = revision
    show("Mac · 执行中", plan, working: true)
    Task {
      guard id == revision else { return }
      do {
        try b.send(["id": id, "receipt": "started", "detail": plan])
        let receipt = try await catalog.perform(plan)
        guard id == revision else { return }
        try b.send(["id": id, "receipt": "completed", "detail": receipt])
        try records?.log("executed", ["id": id, "plan": plan, "receipt": receipt])
        if plan.hasPrefix("OPEN ") {
          opened = String(plan.dropFirst(5))
          revision += 1
          requestPlan()
        } else {
          show("已执行 · 请核对界面", receipt)
        }
      } catch {
        if id == revision {
          try? b.send(["id": id, "receipt": "failed", "detail": error.localizedDescription])
          show("执行已停止", error.localizedDescription)
        }
      }
    }
  }
}

@main
struct AXApp {
  @MainActor static func main() {
    if CommandLine.arguments.contains("--expire") { try? Diagnostics.expire(); return }
    let app = NSApplication.shared
    let session = AXSession()
    app.setActivationPolicy(.accessory)
    app.delegate = session
    withExtendedLifetime(session) { app.run() }
  }
}
