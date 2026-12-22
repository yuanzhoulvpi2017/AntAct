import AppKit

/// The only process with AX access. Each state-changing RPC is scoped to one
/// turn and one tool call. Approval, focus and stale-call checks stay local.
@MainActor
final class AXSession: NSObject, NSApplicationDelegate {
  private let panel = AXPanel(), recorder = AXRecorder()
  private let a = AXTransport(.observer), b = AXTransport(.planner)
  private var aReady = false, bReady = false
  private var listening = false, generation = 0, seq = 0
  private struct Input {
    let id: Int
    let payload: [String: Any]
    var speech: AXSpeech?
    var partial = false
  }
  private var recording: AXSpeech?
  private var inputs: [Input] = []
  private var observing: Input?
  private var pendingScene: Int?
  private var dialogue = AXDialogue()
  private var revision: Int { dialogue.revision }
  private var active = false, lastCall = 0
  private var snapshot: AXCatalog?
  private let recentInput = AXCatalog.RecentInput()
  private var resolvingAlternative = false
  private var observedPID: pid_t?
  private var proposal: (Int, Int, AXCatalog, AXCatalog.Plan, String)?
  private var tasks: [[String: Any]] = []
  private var records: Diagnostics?
  private var observerDeadline: Task<Void, Never>?, plannerDeadline: Task<Void, Never>?

  func applicationDidFinishLaunching(_ notification: Notification) {
    signal(SIGPIPE, SIG_IGN)
    panel.onQuit = { NSApp.terminate(nil) }
    panel.onCancel = { [weak self] in self?.cancel(manual: true) }
    panel.onConfirm = { [weak self] in self?.execute(automatic: false) }
    panel.onText = { [weak self] text in self?.submit(text) }
    panel.onMic = { [weak self] in self?.toggleMic() }
    recorder.onReady = { [weak self] in
      guard let self, self.listening else { return }
      self.panel.status("观测中")
    }
    recorder.onVoiceStart = { [weak self] in
      guard let self, self.listening else { return }
      self.recording = AXSpeech(self.seq + 1)
      self.panel.status("正在听")
    }
    recorder.onAudio = { [weak self] pcm, jpeg, final in self?.spoken(pcm, jpeg, final: final) }
    recorder.onError = { [weak self] error in self?.micError(error) }
    panel.show()
    do {
      try b.start { [weak self] event in self?.fromB(event) }
      try a.start { [weak self] event in self?.fromA(event) }
    } catch { panel.status("连接失败", error.localizedDescription) }
  }

  func applicationWillTerminate(_ notification: Notification) {
    revoke()
    stopMic()
    discardInputs()
    try? records?.log("stop", ["reason": "退出"])
    a.close()
    b.close()
  }

  private func log() throws -> Diagnostics {
    if let records { return records }
    let store = Diagnostics()
    try store.start()
    records = store
    return store
  }

  private func controls() {
    panel.controls(a: aReady, b: bReady, listening: listening, active: active || observing != nil)
  }

  private func revoke() {
    plannerDeadline?.cancel()
    if active { try? b.send(["cancel": revision]) }
    proposal = nil
    snapshot = nil
    observedPID = nil
    resolvingAlternative = false
    pendingScene = nil
    active = false
    lastCall = 0
    panel.approval(nil)
  }

  private func cancel(manual: Bool, phrase: String = "") {
    recentInput.clear()
    try? records?.log("cancel", ["id": revision])
    revoke()
    dialogue.reset()
    if manual { stopMic(); discardInputs() }
    panel.status("已中断", manual ? "已取消本轮" : phrase)
    controls()
  }

  private func stopMic() {
    generation += 1
    listening = false
    recording = nil
    recorder.stop()
    controls()
  }

  private func discardInputs() {
    observerDeadline?.cancel()
    recording?.invalidate()
    inputs.removeAll()
    observing = nil
    if pendingScene != nil { revoke() }
  }

  private func micError(_ message: String) {
    stopMic()
    panel.status("收音停止", message)
    try? records?.log("observer_error", ["reason": message])
  }

  private func toggleMic() {
    if listening { stopMic(); panel.status("停止聆听"); return }
    guard aReady, bReady else { return }
    generation += 1
    let start = generation
    listening = true
    controls()
    panel.status("启动麦克风")
    Task {
      do { try await recorder.start(excluding: panel.windowID, withScreen: panel.withScreen) }
      catch { if start == generation { micError(error.localizedDescription) } }
    }
  }

  private func submit(_ text: String) {
    guard aReady, bReady, text.count <= 1024 else { panel.status("未下发", "请缩短指令"); return }
    // A later typed command takes priority over speech still awaiting transcription.
    discardInputs()
    seq += 1
    inputs.append(Input(id: seq, payload: ["text": text]))
    observeNext()
  }

  private func spoken(_ pcm: Data, _ jpeg: Data?, final: Bool) {
    guard listening, let speech = recording else { return }
    if final {
      recording = nil
      if !panel.continuous { stopMic() }
    }
    guard !speech.failed else { return }
    guard inputs.count < 4 else {
      speech.invalidate()
      panel.status("未下发", "语音积压，请稍后重试")
      return
    }
    seq += 1
    do {
      try log().request(seq, image: jpeg, pcm: pcm, metadata: [
        "mode": "observer", "task": revision, "utterance": speech.firstID, "partial": !final
      ])
      var message: [String: Any] = ["audio": pcm.base64EncodedString()]
      message["image"] = jpeg?.base64EncodedString()
      inputs.append(Input(id: seq, payload: message, speech: speech, partial: !final))
      observeNext()
    } catch { micError("录音保存失败") }
  }

  private func observeNext() {
    guard observing == nil else { controls(); return }
    inputs.removeAll { $0.speech?.failed == true }
    guard !inputs.isEmpty else { controls(); return }
    let input = inputs.removeFirst()
    let id = input.id
    observing = input
    var message = input.payload
    message["id"] = id
    if input.partial {
      message["partial"] = true
    } else if let speech = input.speech, !speech.prefix.isEmpty {
      message["prefix"] = speech.prefix
    }
    message["goal"] = dialogue.goal
    message["tasks"] = Array(tasks.suffix(3))
    controls()
    if input.partial { panel.status("正在听") }
    else { panel.status(input.speech == nil ? "理解中" : "听写中") }
    do { try a.send(message) }
    catch {
      input.speech?.invalidate()
      observing = nil
      panel.status("未下发", "语音与指令服务连接失败")
      observeNext()
      return
    }
    observerDeadline = Task {
      do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
      guard observing?.id == id else { return }
      input.speech?.invalidate()
      observing = nil
      if pendingScene == id { revoke() }
      panel.status("未下发", "指令识别超时")
      observeNext()
    }
  }

  private func fromA(_ event: [String: Any]) {
    if event["offline"] != nil {
      aReady = false
      discardInputs()
      micError("指令识别服务已离线")
      return
    }
    if event["ready"] as? Bool == true {
      aReady = event["protocol"] as? Int == 2 && event["segmented"] as? Bool == true
      controls()
      if aReady { panel.status("已就绪") }
      else { panel.status("连接失败", "请同步 Ubuntu 和 Mac 客户端") }
      return
    }
    guard let id = event["id"] as? Int, let input = observing, id == input.id else { return }
    let intent = event["intent"] as? String ?? "WAIT"
    if let heard = event["heard"] as? String {
      guard !input.partial, !AXSpeech.containsMarker(heard) else { return }
      // A has identified an instruction. Fence B1 before the optional visual summary.
      if intent == "NEW" || intent == "APPEND" {
        revoke()
        pendingScene = id
        panel.status("观察画面")
      }
      return
    }
    observerDeadline?.cancel()
    observing = nil
    pendingScene = nil
    defer { observeNext() }
    try? log().log("observer", event)
    if input.partial {
      guard input.speech?.failed == false else { return }
      if input.speech?.append(event) != true {
        panel.status("未下发", "长句有一段未听清或过长，请停顿后重说")
      }
      return
    }
    let text = event["text"] as? String ?? ""
    if input.speech != nil, AXSpeech.containsMarker(text) {
      panel.status("未下发", "这句没有听清，请重说")
      return
    }
    var next = dialogue
    switch next.accept(text, intent: intent) {
    case .ignore:
      if let error = event["error"] as? String { panel.status("未下发", error) }
      else if text.isEmpty { panel.status(listening ? "观测中" : "已就绪") }
      else { panel.status("未下发", text) }
    case .stop: cancel(manual: false, phrase: text)
    case .plan:
      guard bReady else { panel.status("未下发", "执行服务已离线"); return }
      revoke()
      var packet = next.packet()
      packet["scene"] = event["scene"] as? String ?? ""
      do {
        try log().log("plan_request", next.packet())
        try b.send(packet)
        dialogue = next
        dialogue.markSubmitted()
        active = true
        panel.status(intent == "APPEND" ? "已补充" : "已下发", text)
        watchdog()
      } catch { panel.status("未下发", error.localizedDescription) }
    }
  }

  private func watchdog() {
    plannerDeadline?.cancel()
    let id = revision
    plannerDeadline = Task {
      do { try await Task.sleep(nanoseconds: 45_000_000_000) } catch { return }
      if id == revision && active && proposal == nil {
        revoke()
        panel.status("已中断", "执行服务长时间未响应")
        controls()
      }
    }
  }

  private func fromB(_ event: [String: Any]) {
    if event["ready"] as? Bool == true {
      bReady = event["protocol"] as? Int == 6
      if !bReady { panel.status("连接失败", "请同步执行服务和 Mac 客户端") }
      controls()
      return
    }
    if event["offline"] != nil {
      bReady = false
      revoke()
      discardInputs()
      stopMic()
      panel.status("连接中断", "执行服务已离线")
      return
    }
    if let rows = event["tasks"] as? [[String: Any]] {
      if let firstID = tasks.last?["id"] as? Int, let nextID = rows.last?["id"] as? Int, nextID < firstID { return }
      tasks = rows
      panel.updateTasks(rows)
      try? records?.log("task_list", ["tasks": rows])
      if active, let last = rows.last, last["id"] as? Int == revision,
         ["completed", "interrupted", "wait", "failed"].contains(last["state"] as? String ?? "") {
        active = false
        revoke()
        controls()
      }
      return
    }
    guard active, let id = event["id"] as? Int, id == revision else { return }
    if let error = event["error"] as? String {
      revoke()
      panel.status("未执行", error)
      controls()
      return
    }
    guard let call = event["call"] as? Int, call == lastCall + 1, proposal == nil,
      let tool = event["tool"] as? String, let args = event["args"] as? [String: Any] else { return }
    lastCall = call
    try? records?.log("tool", event)
    watchdog()
    if tool == "open_app" {
      Task {
        let inventory = await Task.detached(priority: .userInitiated) { InstalledApp.discover() }.value
        guard active, id == revision, call == lastCall else { return }
        handleTool(tool, args, id, call, inventory: inventory)
      }
    } else {
      handleTool(tool, args, id, call)
    }
  }

  private func handleTool(_ tool: String, _ args: [String: Any], _ id: Int, _ call: Int,
                          inventory: [InstalledApp]? = nil) {
    do {
      if tool == "ax_snapshot" {
        let catalog = AXCatalog(recent: recentInput)
        let data = try catalog.capture(includeApps: false, expectedPID: observedPID)
        observedPID = catalog.processID
        snapshot = catalog
        try receipt("result", ["ok": true, "data": data])
        return
      }
      let plan = try AXCatalog.decode(tool, args)
      let catalog = snapshot ?? AXCatalog(recent: recentInput)
      snapshot = nil
      let effect = try AXCatalog.decodeEffect(plan, args)
      if case .open(let name) = plan {
        _ = try catalog.capture(inventory: inventory)
        if let options = catalog.alternatives(for: name), !resolvingAlternative {
          resolvingAlternative = true
          try receipt("options", ["candidates": options])
          return
        }
        resolvingAlternative = false
      }
      catalog.shouldStop = { [weak self] in
        self?.active != true || self?.revision != id || self?.lastCall != call
      }
      catalog.onPressed = { [weak self] button in
        guard let self, self.active, self.revision == id, self.lastCall == call else { return }
        do {
          try self.receipt("step", ["detail": button])
          try self.records?.log("pressed", ["id": id, "call": call, "button": button])
        } catch { self.cancel(manual: true) }
      }
      let description = try catalog.describe(plan, effect: effect)
      proposal = (id, call, catalog, plan, description)
      if catalog.canAutoPerform(plan) { execute(automatic: true) }
      else {
        plannerDeadline?.cancel()
        try receipt("proposed", ["detail": description])
        panel.approval(description)
      }
    } catch { failure(error, started: false) }
  }

  private func receipt(_ kind: String, _ fields: [String: Any] = [:]) throws {
    var event = fields
    event["id"] = revision
    event["call"] = lastCall
    event["receipt"] = kind
    try b.send(event)
  }

  private func failure(_ error: Error, started: Bool) {
    let reason = error.localizedDescription
    let execution = started ? "unknown" : "not_started"
    snapshot = nil
    try? records?.log("blocked", ["id": revision, "call": lastCall, "reason": reason, "execution": execution])
    try? receipt("result", ["ok": false, "error": reason, "execution": execution])
    proposal = nil
    panel.approval(nil)
    watchdog()
  }

  private func execute(automatic: Bool) {
    guard let (id, call, catalog, plan, description) = proposal, active, id == revision, call == lastCall else { return }
    proposal = nil
    panel.approval(nil)
    watchdog()
    Task {
      guard active, id == revision, call == lastCall else { return }
      var started = false
      do {
        try records?.log("dispatch", ["id": id, "call": call, "automatic": automatic])
        try receipt("running", ["detail": description])
        started = true
        let detail = try await catalog.perform(plan, approved: !automatic)
        guard active, id == revision, call == lastCall else { return }
        observedPID = catalog.processID
        try receipt("result", ["ok": true, "detail": detail])
        try? records?.log("executed", ["id": id, "call": call, "receipt": detail])
      } catch { if active && id == revision && call == lastCall { failure(error, started: started) } }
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
