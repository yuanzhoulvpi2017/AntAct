import AppKit

/// The observer has its own clock. Only a new instruction or explicit stop
/// changes the revision that authorizes B to act on the Mac.
@MainActor
final class AXSession: NSObject, NSApplicationDelegate {
  private let panel = AXPanel(), recorder = AXRecorder()
  private let a = AXTransport(.observer), b = AXTransport(.planner)
  private var aReady = false, bReady = false, listening = false
  private var observerState = "A 正在加载"
  private var speechID = 0, micGeneration = 0
  private var speechQueue: [(id: Int, pcm: Data, jpeg: Data?)] = []
  private var observing: Int? { didSet { panel.pendingSpeech = observing != nil } }
  private var speechTimeout: Task<Void, Never>?
  private var awaitingScene: Int?
  private var dialogue = AXDialogue()
  private var revision: Int { dialogue.revision }
  private var proposal: String?
  private var snapshot: AXCatalog?
  private var tasks: [[String: Any]] = []
  private var revokedThrough = 0
  private var busy = false
  private var active: Bool { busy || proposal != nil }
  private var records: Diagnostics?
  private var timeout: Task<Void, Never>?

  func applicationDidFinishLaunching(_ notification: Notification) {
    signal(SIGPIPE, SIG_IGN)
    panel.ready = false
    panel.onQuit = { NSApp.terminate(nil) }
    panel.onCancel = { [weak self] in self?.cancel(stopListening: true) }
    panel.onConfirm = { [weak self] in self?.execute(automatic: false) }
    panel.onText = { [weak self] text in self?.receive(text) }
    panel.onMic = { [weak self] in self?.toggleMic() }
    recorder.onVoiceStart = { [weak self] in self?.voiceStarted() }
    recorder.onPhrase = { [weak self] pcm, jpeg in self?.spoken(pcm, jpeg) }
    recorder.onError = { [weak self] error in self?.observerError(error) }
    panel.show()
    show("正在连接 Ubuntu", "B 就绪后可以先用文字。麦克风和屏幕默认关闭。")
    do {
      try b.start { [weak self] event in self?.fromB(event) }
      try a.start { [weak self] event in self?.fromA(event) }
    } catch { show("SSH 启动失败", error.localizedDescription) }
  }

  func applicationWillTerminate(_ notification: Notification) {
    revoke()
    stopMic()
    discardSpeech()
    try? records?.log("stop", ["reason": "退出"])
    a.close()
    b.close()
  }

  private func show(_ status: String, _ detail: String, working: Bool = false) {
    busy = working
    panel.update(status: status, heard: dialogue.goal, detail: detail, confirmation: proposal != nil,
                 listening: listening, busy: working)
  }

  private func ready() {
    panel.ready = bReady
    if !active && !listening && dialogue.goal.isEmpty && observing == nil {
      show(observerState + (bReady ? "  ·  B 已就绪" : "  ·  B 连接中"),
           "试试「在 B 站搜索编程教程」。可以接着说「改成旅行」。")
    }
  }

  private func log() throws -> Diagnostics {
    if let records { return records }
    let store = Diagnostics()
    try store.start()
    records = store
    return store
  }

  private func revoke() {
    timeout?.cancel()
    if active {
      revokedThrough = revision
      try? b.send(["cancel": revision])
      updateTasks(tasks)
    }
    proposal = nil
    snapshot = nil
    awaitingScene = nil
    busy = false
  }

  private func cancel(_ reason: String = "已取消，已执行的操作不会撤回", stopListening: Bool = false) {
    try? records?.log("cancel", ["id": revision, "reason": reason])
    revoke()
    dialogue.reset()
    if stopListening { stopMic(); discardSpeech() }
    show(listening ? "已取消 · 继续聆听" : "已停止", reason)
  }

  private func stopMic() {
    micGeneration += 1
    listening = false
    recorder.stop()
    panel.updateMic(listening: false)
  }

  private func discardSpeech() {
    speechTimeout?.cancel()
    speechQueue.removeAll()
    observing = nil
  }

  private func observerError(_ message: String) {
    stopMic()
    discardSpeech()
    try? records?.log("observer_error", ["reason": message])
    if awaitingScene != nil { cancel(message) }
    else if !active { show("A · 已停止收音", message) }
    else { panel.updateMic(listening: false, note: "A 已停止，B 继续") }
  }

  private func toggleMic() {
    if listening {
      stopMic()
      if !active && observing == nil { show("麦克风已关闭", "可继续输入文字。") }
      return
    }
    guard aReady else {
      if !active { show(observerState, "现在可以用文字。等 A 就绪后再点击麦克风。") }
      return
    }
    listening = true
    micGeneration += 1
    let start = micGeneration
    panel.updateMic(listening: true)
    if !active { show("准备收音", "说出新要求可修改计划，说「停止执行」可取消。") }
    Task {
      do {
        try await recorder.start(excluding: panel.windowID, withScreen: panel.withScreen)
        if micGeneration == start && listening && !active {
          show("正在听", "请说出指令，停顿后会自动提交。")
        }
      } catch {
        if micGeneration == start { observerError(error.localizedDescription) }
      }
    }
  }

  private func voiceStarted() {
    guard listening else { return }
    panel.updateMic(listening: true, note: "正在听…")
    if !active { show("正在听", "等待本句结束。") }
  }

  private func spoken(_ pcm: Data, _ jpeg: Data?) {
    guard listening else { return }
    if !panel.continuous { stopMic() }
    speechID += 1
    let id = speechID
    do {
      try log().request(id, image: jpeg, pcm: pcm, metadata: ["mode": "observer", "task": revision])
      guard speechQueue.count < 4 else { observerError("A 处理积压，已停止收音"); return }
      speechQueue.append((id, pcm, jpeg))
      observeNext()
    } catch { observerError("录音保存失败") }
  }

  // A processes one phrase at a time. Attach the latest goal at dispatch so
  // a quick second phrase can extend the first even while B is still working.
  private func observeNext() {
    guard observing == nil, !speechQueue.isEmpty else { return }
    let (id, pcm, jpeg) = speechQueue.removeFirst()
    observing = id
    do {
      var message: [String: Any] = ["id": id, "audio": pcm.base64EncodedString(),
                                    "goal": dialogue.goal, "tasks": Array(tasks.suffix(3))]
      message["image"] = jpeg?.base64EncodedString()
      if !active { show("A · MiniCPM", "正在转写本句…") }
      panel.updateMic(listening: listening, note: "A 正在转写")
      try a.send(message)
      speechTimeout = Task {
        do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
        guard observing == id else { return }
        observing = nil
        try? records?.log("observer_timeout", ["id": id])
        if awaitingScene == id { awaitingScene = nil; busy = false }
        if !active { show("A 超时", "本句已跳过。") }
        panel.updateMic(listening: listening)
        observeNext()
      }
    } catch { observerError("录音传输失败") }
  }

  private func fromA(_ event: [String: Any]) {
    if event["offline"] != nil {
      aReady = false
      observerState = "A 离线，可用文字"
      observerError(observerState)
      ready()
      return
    }
    if event["mode"] as? String == "observer" && event["ready"] as? Bool == true {
      aReady = true
      observerState = "A 已就绪"
      ready()
      return
    }
    guard let id = event["id"] as? Int, observing == id else { return }
    let intent = event["intent"] as? String ?? "WAIT"
    if let partial = event["heard"] as? String {
      // A already classified this instruction. Revoke B1 now, before the screen summary.
      receive(partial, intent: intent, waitingFor: id)
      return
    }
    speechTimeout?.cancel()
    observing = nil
    defer { observeNext() }
    panel.updateMic(listening: listening)
    try? records?.log("observer", event)
    if awaitingScene == id {
      awaitingScene = nil
      if let error = event["error"] as? String { show("A · 本句已跳过", error); return }
      requestPlan(scene: event["scene"] as? String ?? "")
      return
    }
    if let error = event["error"] as? String {
      if !active { show("A · 本句已跳过", error) }
      return
    }
    receive(event["text"] as? String ?? "", intent: intent)
  }

  private func receive(_ text: String, intent: String? = nil, waitingFor: Int? = nil) {
    guard bReady else { return }
    var next = dialogue
    switch next.accept(text, intent: intent) {
    case .ignore:
      if !active {
        show("A · 无新指令", text.isEmpty ? "未检测到有效语音，计划不变。" : "本句未改变计划。听到「" + text + "」")
      }
    case .stop:
      if intent == nil { discardSpeech() }
      cancel("收到停止指令，已执行的操作不会撤回")
    case .tooLong:
      cancel("目标过长，请分成更短的指令。")
    case .plan:
      // A typed instruction takes priority over older, still untranscribed speech.
      if intent == nil { discardSpeech() }
      revoke()
      dialogue = next
      if let waitingFor {
        awaitingScene = waitingFor
        show("A · MiniCPM", "正在概括画面…", working: true)
      } else {
        requestPlan()
      }
    }
  }

  private func requestPlan(scene: String = "") {
    let id = revision, goal = dialogue.goal, opened = dialogue.opened
    let catalog = AXCatalog()
    catalog.userText = goal
    catalog.shouldStop = { [weak self] in self?.revision != id }
    catalog.onLaunch = { [weak self] in
      if self?.revision == id { self?.dialogue.markProgress() }
    }
    catalog.onPressed = { [weak self] button in
      guard let self, self.revision == id else { return }
      self.dialogue.markProgress()
      do {
        try self.b.send(["id": id, "receipt": "step", "detail": button])
        try self.records?.log("pressed", ["id": id, "button": button])
      } catch { self.cancel("无法记录动作，停止后续操作") }
    }
    do {
      // Web search needs no desktop snapshot or installed application inventory.
      let target = AXCatalog.searchTarget(goal)
      let search = target != nil || AXCatalog.browserSearch(goal)
      var packet: [String: Any] = search ? ["app": "", "apps": [], "buttons": []]
        : try catalog.capture(includeApps: opened.isEmpty)
      let front = packet["app"] as? String ?? ""
      if !opened.isEmpty && !catalog.matchesOpened(opened) {
        show("已暂停", "打开后前台应用发生变化，请重新发出指令。")
        return
      }
      let names = packet["apps"] as? [String] ?? []
      packet["apps"] = names.filter { goal.localizedCaseInsensitiveContains($0) }
      let count = (packet["buttons"] as? [String])?.count ?? 0
      packet.merge(dialogue.packet()) { _, new in new }
      packet["scene"] = search ? "" : scene
      try log().log("plan_request", ["id": id, "text": goal, "app": front, "buttons": count,
        "apps": packet["apps"] ?? [], "search_site": target?.site ?? "", "supersedes": dialogue.supersedes, "update": dialogue.update])
      snapshot = catalog
      let searchLabel = target.flatMap { $0.site.isEmpty ? nil : $0.site } ?? "网页"
      show("B · DeepSeek", search ? "正在准备" + searchLabel + "搜索…" :
        "当前应用「" + front + "」，可选按钮 " + String(count) + " 个。正在选择…", working: true)
      try b.send(packet)
      dialogue.markSubmitted()
      timeout = Task {
        do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
        if id == revision && busy { cancel("B 未返回计划，旧结果已作废") }
      }
    } catch { cancel(error.localizedDescription) }
  }

  // Do not leave an expired task marked "planning" while waiting for the remote
  // acknowledgement. A late snapshot can still supply partial button receipts.
  private func updateTasks(_ list: [[String: Any]]) {
    tasks = list.map { row in
      guard let id = row["id"] as? Int, id <= revokedThrough,
            ["planning", "proposed", "running"].contains(row["state"] as? String ?? "")
      else { return row }
      var stopped = row
      stopped["state"] = "interrupted"
      return stopped
    }
    panel.updateTasks(tasks)
  }

  private func fromB(_ event: [String: Any]) {
    if let list = event["tasks"] as? [[String: Any]] {
      updateTasks(list)
      try? records?.log("task_list", ["tasks": tasks])
      return
    }
    if event["offline"] != nil {
      bReady = false
      panel.ready = false
      cancel("B 已离线，请检查 Ubuntu 环境与密钥配置后重启", stopListening: true)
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
      if AXCatalog.browserSearch(dialogue.goal) && AXCatalog.searchTarget(dialogue.goal) == nil {
        show("B · 未执行", "当前支持必应网页搜索和 B 站站内搜索。请明确站点和搜索词。")
      } else if dialogue.opened.isEmpty { show("B · 未执行", "没有匹配到可执行操作，可以继续补充。") }
      else { show("已打开「" + dialogue.opened + "」", "没有其他可执行按钮。") }
      return
    }
    do {
      let description = try catalog.describe(plan)
      proposal = plan
      if catalog.canAutoPerform(plan) { execute(automatic: true) }
      else { show("待确认 · 可改口或取消", description + "\n" + plan) }
    } catch {
      try? b.send(["id": revision, "receipt": "failed", "detail": error.localizedDescription])
      try? records?.log("blocked", ["id": revision, "plan": plan, "reason": error.localizedDescription])
      show("已拦截", error.localizedDescription)
    }
  }

  private func execute(automatic: Bool) {
    guard let plan = proposal, let catalog = snapshot, automatic || !busy else { return }
    proposal = nil
    snapshot = nil
    let id = revision
    show(automatic ? "Mac · 自动执行" : "Mac · 执行中", plan, working: true)
    Task {
      guard id == revision else { return }
      do {
        try records?.log("dispatch", ["id": id, "plan": plan, "automatic": automatic])
        try b.send(["id": id, "receipt": "started", "detail": plan])
        let receipt = try await catalog.perform(plan)
        guard id == revision else { return }
        dialogue.markProgress()
        try b.send(["id": id, "receipt": "completed", "detail": receipt])
        try records?.log("executed", ["id": id, "plan": plan, "receipt": receipt])
        if plan.hasPrefix("OPEN ") {
          let name = String(plan.dropFirst(5))
          let goal = dialogue.goal.trimmingCharacters(in: CharacterSet(charactersIn: " 。.!！"))
          if !goal.hasSuffix(name) {
            dialogue.followOpen(name)
            requestPlan()
            return
          }
        }
        show(plan.hasPrefix("SEARCH ") || plan.hasPrefix("SITE_SEARCH ") ? "已提交搜索 · 请核对浏览器" : "已执行 · 请核对界面", receipt)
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
