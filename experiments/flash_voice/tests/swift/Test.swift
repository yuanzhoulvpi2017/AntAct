import AVFoundation

@main struct Tests {
  @MainActor static func testVoiceInput() throws {
    var requests = [VoiceInput.Mode]()
    var receivers = [VoiceInput.Receiver]()
    var stops = 0
    let input = VoiceInput { mode, receive in
      requests.append(mode)
      receivers.append(receive)
      return { stops += 1 }
    }
    var events = [String]()
    var levels = [Double]()
    var pcm = Data()
    input.onVoiceStart = { events.append("start") }
    input.onLivePCM = { chunk, _ in pcm.append(chunk) }
    input.onEnd = { events.append("end") }
    input.onLevel = { levels.append($0) }
    input.onReady = { events.append($0 == .processed ? "aec" : "raw") }
    input.onError = { _ in events.append("error") }
    func buffer(_ level: Float, channels: AVAudioChannelCount = 9) -> AVAudioPCMBuffer {
      let layout = AVAudioChannelLayout(
        layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels)!
      let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channelLayout: layout)
      let result = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
      result.frameLength = 4800
      for channel in 1..<Int(channels) {
        result.floatChannelData![channel].update(repeating: 0.25, count: 4800)
      }
      for i in 0..<4800 {
        result.floatChannelData![0][i] = level * sin(.pi * Float(i) / 60)
      }
      return result
    }
    input.start()
    precondition(requests == [.processed] && input.mode == nil)
    let feed = receivers[0]
    // Model the output of the voice processor, not the physical echo path.
    let residual = buffer(0.001)
    let speech = buffer(0.025)
    for _ in 0..<12 { feed(.success(residual)) }
    precondition(events == ["aec"] && (0.0006...0.0008).contains(levels.last!))
    for _ in 0..<5 { feed(.success(speech)) }
    precondition(events == ["aec", "start"] && levels.last! > 0.015)
    for _ in 0..<10 { feed(.success(residual)) }
    precondition(events == ["aec", "start", "end"] && pcm.count >= 13 * 3200)
    input.stop()
    let count = levels.count
    feed(.success(speech))
    feed(.failure(.deviceChanged))
    precondition(input.mode == nil && levels.count == count && stops == 1 && events.last == "end")
    input.start()
    receivers[1](.failure(.unavailable))
    precondition(requests == [.processed, .processed, .standard] && stops == 2)
    receivers[1](.success(speech))
    precondition(input.mode == nil)
    receivers[2](.success(buffer(0.001, channels: 1)))
    precondition(input.mode == .standard && events.last == "raw")
    receivers[2](.failure(.deviceChanged))
    precondition(input.mode == nil && events.last == "error" && stops == 3)
    input.start()
    receivers[3](.success(buffer(0.025, channels: 1)))
    receivers[3](.failure(.unavailable))
    precondition(input.mode == nil && requests.count == 4 && stops == 4 && events.last == "error")
    print(
      "PASS voice capture, post-processing PCM, fallback, stop, stale callbacks and device change")
  }

  static func testTurns() {
    var chat = Dialogue()
    _ = chat.request("say", text: "第一句")
    precondition(chat.turns.first?.question == "第一句" && chat.pendingStatus == "正在理解")
    _ = chat.request("say", text: "补充")
    precondition(chat.turns.count == 2 && chat.turns[0].pending)
    chat.receive(["seq": 1, "kind": "message", "text": "第一句"])
    // The next typed request can be pending while a previous answer streams.
    let answer = "第一段。\n\n你   第二段。"
    chat.receive(["seq": 1, "delta": answer])
    precondition(chat.turns.map(\.question) == ["第一句", "补充"] && chat.turns[0].answer == answer)
    chat.receive(["seq": 2, "kind": "message", "text": "补充"])
    chat.receive(["seq": 1, "delta": "迟到的文字"])
    precondition(chat.turns.count == 2 && chat.turns[0].answer == answer && !chat.turns[1].pending)
    _ = chat.request("say", text: "OK")
    precondition(chat.pendingStatus == "正在理解")
    chat.receive(["seq": 3, "kind": "message", "text": "OK"])
    chat.receive(["seq": 3, "kind": "silent", "state": "idle"])
    precondition(chat.pendingStatus == nil && chat.turns.count == 3 && chat.active == nil)
    _ = chat.request("say", text: "尚未发送的草稿")
    _ = chat.request("cancel")
    chat.receive(["seq": 4, "kind": "message", "text": "不再显示"])
    precondition(chat.turns.count == 3 && !chat.busy && !chat.paused)
    _ = chat.request("say", text: "失败时保留输入")
    chat.receive(["seq": 6, "error": "连接失败"])
    precondition(!chat.busy && chat.lastError == "连接失败" && chat.turns.last?.pending == false)
    for _ in 1...30 {
      _ = chat.request("say", text: "新话题")
      chat.receive(["seq": chat.seq, "kind": "message", "text": "新话题"])
      chat.receive(["seq": chat.seq, "delta": String(repeating: "甲", count: 600)])
      chat.receive(["seq": chat.seq, "done": true])
    }
    precondition(chat.turns.count == 19 && chat.turns.allSatisfy { $0.answer.count == 600 })
    _ = chat.request("say", text: "断线前的问题")
    chat.disconnect()
    precondition(
      !chat.busy && chat.turns.last?.pending == false && chat.turns.last?.question == "断线前的问题")
    print(
      "PASS ordered turn rendering, simultaneous speech and typing, cancellation, whole-turn trimming"
    )
  }

  static func testAgentOptions() {
    let suite = "com.antact.options.test." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    var options = AgentOptions.load(from: defaults)
    precondition(options.names.count == 11)
    let fill: Packet = ["name": "fill", "args": ["enter": false]]
    let submit: Packet = ["name": "fill", "args": ["enter": true]]
    precondition(options.permitsBrowser(submit))
    let view: Packet = ["name": "visual_view"]
    let point: Packet = ["name": "visual_click"]
    precondition(!options.permitsBrowser(view) && !options.permitsBrowser(point))
    options.visualClick = true
    precondition(options.permitsBrowser(view) && options.permitsBrowser(point))
    let wheel: Packet = ["name": "visual_scroll"]
    precondition(options.permitsBrowser(wheel))
    options.selection.remove(.scroll)
    precondition(!options.permitsBrowser(wheel) && options.permitsBrowser(point))
    options.selection.insert(.scroll)
    for tool in [AgentTool.click, .read, .computer] {
      options.selection.remove(tool)
      precondition(!options.permitsBrowser(view) && !options.permitsBrowser(point) && !options.permitsBrowser(wheel))
      options.selection.insert(tool)
    }
    options.selection.remove(.press)
    options.selection.remove(.computer)
    precondition(options.permitsBrowser(fill) && !options.permitsBrowser(submit))
    precondition(!options.permitsBrowser(["name": "unknown"]))
    options.browserEnabled = false
    precondition(options.names == ["calculate", "current_time"] && !options.permitsBrowser(fill))
    options.chatOnly = true
    precondition(options.names.isEmpty)
    options.save(to: defaults)
    var restored = AgentOptions.load(from: defaults)
    precondition(restored == options)
    precondition(restored.visualClick && !restored.permitsBrowser(point))
    restored.chatOnly = false
    restored.browserEnabled = true
    precondition(restored.permitsBrowser(fill) && !restored.permitsBrowser(submit))
    precondition(!restored.names.contains("computer"))
    defaults.set(Data("invalid".utf8), forKey: "agentOptions.v1")
    precondition(AgentOptions.load(from: defaults).names.isEmpty)
    print("PASS tool selections, local dispatch gates, chat only and preferences restore")
  }

  static func testPanelLayout() {
    let main = CGRect(x: 0, y: 54, width: 1440, height: 804)
    let left = CGRect(x: -1280, y: 0, width: 1280, height: 780)
    let below = CGRect(x: 0, y: -900, width: 1440, height: 900)
    let screens = [main, left, below]
    var layout = PanelLayout()
    let initial = layout.frame(in: screens)
    precondition(initial.size == PanelLayout.compact && initial.midX == main.midX)
    let bottom = CGRect(x: 670, y: 54, width: 640, height: 240)
    layout.resized(to: bottom)
    layout.expanded = true
    let expanded = layout.frame(in: screens)
    precondition(main.contains(expanded) && expanded.minY == main.minY)
    precondition(expanded.height == PanelLayout.tall && expanded.width == bottom.width)
    layout.expanded = false
    precondition(layout.frame(in: screens) == bottom)
    let large = CGRect(x: -947, y: 96, width: 802, height: 553)
    layout.resized(to: large)
    precondition(layout.expanded && layout.frame(in: screens) == large)
    let suite = "com.antact.layout.test." + UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    layout.save(to: prefs)
    let restored = PanelLayout.load(from: prefs)
    precondition(restored == layout && restored.frame(in: screens) == large)
    let recovered = restored.frame(in: [main])
    precondition(main.contains(recovered) && recovered.midX == main.midX)
    let small = CGRect(x: 50, y: 50, width: 550, height: 416)
    precondition(restored.frame(in: [small]) == small)
    layout.expanded = false
    let collapsed = layout.frame(in: screens)
    precondition(collapsed.height == bottom.height && collapsed.maxY == large.maxY)
    print("PASS panel layout, edge expansion, resize, restore, stacked and removed displays")
  }

  static func testMarkdown() {
    let answer = ReplyMarkdown(
      """
      ## 说明

      1. **重点** 和 `示例`
         - [说明](https://example.org) 与 [本机](file:///tmp/example)
      2. 第二步

      > 第一行
      > 第二行

      ---

      | 项目 | 值 |
      | --- | ---: |
      | **速度** | 10 |
      | 其他 | |
      """)
    let blocks = answer.blocks
    precondition(
      blocks.map(\.kind) == [
        .heading(2), .paragraph, .paragraph, .paragraph, .paragraph, .divider, .table,
      ])
    precondition(blocks.compactMap(\.marker) == ["1.", "•", "2."] && blocks[2].indent == 1)
    precondition(
      blocks[1].text.runs.contains {
        $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
      })
    precondition(
      blocks[1].text.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
    precondition(blocks[2].text.runs.compactMap { $0.link?.scheme } == ["https"])
    precondition(blocks[4].quoted && blocks[4].plain == "第一行\n第二行")
    precondition(blocks[6].plain == "项目\t值\n速度\t10\n其他\t")
    precondition(blocks[6].columns.last?.alignment == .right)
    precondition(answer.plainText.contains("1. 重点 和 示例\n• 说明 与 本机"))
    precondition(ReplyMarkdown("![插图](https://example.org/a)").plainText == "插图")
    precondition(ReplyMarkdown("没有格式\n第二行").plainText == "没有格式\n第二行")
    precondition(ReplyMarkdown("").blocks.isEmpty)

    var chat = Dialogue()
    _ = chat.request("say", text: "**保留输入**")
    chat.receive(["seq": 1, "kind": "message", "text": "**保留输入**"])
    let chunks = ["``", "`swift\n", "let n = 2 * 3\n", "``", "`\n\n", "**结", "果**。"]
    for part in chunks {
      chat.receive(["seq": 1, "delta": part])
      _ = ReplyMarkdown(chat.turns[0].answer)
    }
    chat.receive(["seq": 1, "done": true])
    precondition(chat.turns[0].answer == chunks.joined() && chat.turns[0].question == "**保留输入**")
    let rendered = ReplyMarkdown(chat.turns[0].answer)
    precondition(rendered.blocks.first?.kind == .code("swift"))
    precondition(rendered.blocks.first?.plain == "let n = 2 * 3\n")
    precondition(rendered.spokenText == "结果。")
    var speech = ReplyNarration()
    precondition(chunks.compactMap { speech.append($0, done: false) } == ["结果。"])
    precondition(speech.append("", done: true) == nil)
    precondition(speech.append("**你好。", done: false) == nil)
    precondition(speech.append("**\n", done: false) == "你好。")
    precondition(speech.append("[下一步](https://example.org)", done: true) == "下一步")
    print(
      "PASS Markdown blocks, inline formatting, links, tables, streaming, copying and narration")
  }

  @MainActor static func testBrowser() async throws {
    signal(SIGPIPE, SIG_IGN)
    let connection = Connection(fixture: true)
    defer { connection.close() }
    var state = Dialogue()
    var ready = false
    var failed = false
    var completed = 0
    var receipts = 0
    var actions = [String]()
    var cancelled = false
    connection.receive = { msg in
      if msg["ready"] as? Bool == true {
        ready = true
        return
      }
      if let tool = msg["tool"] as? String {
        actions.append(tool)
        print("tool", tool)
      }
      if let kind = msg["kind"] as? String {
        print("turn", msg["seq"] as? Int ?? 0, kind)
        if kind != "message" && !(kind == "cancel" && msg["seq"] as? Int == 5) {
          failed = true
        }
      }
      if msg["toolFinished"] as? Bool == true && msg["ok"] as? Bool == true { receipts += 1 }
      if let id = msg["id"] as? Int, msg["approval"] != nil { connection.decide(id, allow: false) }
      state.receive(msg)
      if msg["kind"] as? String == "cancel" { cancelled = true }
      if msg["done"] != nil { completed = msg["seq"] as? Int ?? 0 }
      if let error = msg["error"] {
        print(error)
        failed = true
      }
    }
    connection.disconnected = { failed = true }
    connection.open()
    func wait(_ check: () -> Bool) async throws {
      let start = Date()
      while !failed && !check() && Date().timeIntervalSince(start) < 55 {
        try await Task.sleep(for: .milliseconds(50))
      }
      if failed || !check() { throw NSError(domain: "VoiceToolTimeout", code: 1) }
    }
    try await wait { ready }
    connection.send(
      state.request("say", text: "打开 https://travel.example/ ，在网页的目的地搜索框填入杭州并回车。读取查询结果，只回答旅行代号。"))
    try await wait { completed == 1 }
    print("Browser:", state.turns.last?.answer ?? "")
    guard receipts >= 2, state.turns.last?.answer.contains("湖蓝七号") == true else {
      throw NSError(domain: "BrowserReceipt", code: 2)
    }
    connection.send(state.request("say", text: "用计算工具算 1823*987+11，只回复数字。"))
    try await wait { completed == 2 }
    guard actions.contains("计算"), state.turns.last?.answer.contains("1799312") == true else {
      throw NSError(domain: "CalculatorReceipt", code: 3)
    }
    connection.send(state.request("say", text: "用时钟查一下现在上海的时间。"))
    try await wait { completed == 3 }
    guard actions.contains("查询时间") else { throw NSError(domain: "ClockReceipt", code: 4) }
    let before = actions.count
    connection.send(state.request("say", text: "请打开 https://travel.example/slow 再点击介绍。"))
    try await wait { actions.dropFirst(before).contains("打开网页") }
    try await Task.sleep(for: .milliseconds(200))
    connection.send(state.request("cancel"))
    try await wait { cancelled }
    try await Task.sleep(for: .milliseconds(3300))
    guard state.active == nil, completed == 3, !actions.dropFirst(before).contains("点击控件") else {
      throw NSError(domain: "BrowserCancel", code: 5)
    }
    connection.send(state.request("say", text: "请用浏览器重新打开 https://travel.example/ ，只回复网页标题。"))
    try await wait { completed == 6 }
    guard state.turns.last?.answer.contains("旅行资料") == true else {
      throw NSError(domain: "BrowserRecovery", code: 6)
    }
    print(
      "PASS AgentScope → Mac Chrome → page result, arithmetic, clock, mid-navigation cancel and recovery"
    )
  }

  @MainActor static func main() async throws {
    if CommandLine.arguments.contains("--browser") {
      try await testBrowser()
      return
    }
    try testVoiceInput()
    testTurns()
    testPanelLayout()
    testAgentOptions()
    testMarkdown()
    var q = FinalQueue()
    let first = q.start()
    let second = q.start()
    precondition(q.finish(second, text: "第二句").isEmpty)
    precondition(q.finish(first, text: "第一句") == ["第一句", "第二句"])
    let stale = q.start()
    q.clear()
    precondition(q.finish(stale, text: "迟到").isEmpty)
    let noise = q.start()
    precondition(q.finish(noise, text: "").isEmpty)
    var d = Dialogue()
    let firstRequest = d.request("say", text: "说个故事")
    precondition(firstRequest["audio"] == nil)
    d.receive(["seq": 1, "kind": "message", "text": "说个故事"])
    d.receive(["seq": 1, "delta": "你确认一下，我就动笔。"])
    d.receive(["seq": 1, "done": true])
    let yes = d.request("say", text: "是的，确定。")
    precondition(yes["text"] as? String == "是的，确定。" && d.turns.last?.pending == true)
    d.receive(["seq": 2, "kind": "message", "text": "是的，确定。"])
    d.receive(["seq": 2, "delta": "雨后的天空"])
    precondition(d.turns.last!.answer == "雨后的天空" && d.busy)
    _ = d.request("pause")
    d.receive(["seq": 1, "delta": "过时"])
    precondition(d.paused && !d.busy && !d.turns.last!.answer.contains("过时"))
    _ = d.request("resume")
    d.receive(["seq": 4, "kind": "resume"])
    _ = d.request("say", text: "换个地方")
    d.receive(["seq": 5, "kind": "message", "text": "换个地方"])
    d.receive(["seq": 4, "delta": "过时"])
    d.receive(["seq": 5, "delta": "杭州"])
    d.receive(["seq": 5, "done": true])
    precondition(
      !d.busy && !d.turns.last!.answer.contains("过时") && d.turns.last!.answer.hasSuffix("杭州"))
    print(
      "PASS ordered finals, stale callbacks, noise, text only, acknowledgement, pause, revision")
    guard CommandLine.arguments.contains("--online") else { return }
    signal(SIGPIPE, SIG_IGN)
    let connection = Connection()
    defer { connection.close() }
    var state = Dialogue()
    var finished = false
    let start = Date()
    connection.receive = { msg in
      precondition(msg["error"] == nil)
      if msg["ready"] as? Bool == true {
        connection.send(state.request("say", text: "请记住旅行代号是青松。详细介绍苏州的十处景点。"))
        return
      }
      state.receive(msg)
      if state.seq == 1 && msg["delta"] != nil {
        print("First text", Date().timeIntervalSince(start))
        connection.send(state.request("pause"))
      } else if msg["kind"] as? String == "pause" {
        precondition(state.paused)
        connection.send(state.request("resume"))
      } else if state.seq == 3 && state.active == 3 && msg["delta"] != nil {
        connection.send(state.request("say", text: "改成杭州。请只回答代号和城市名。"))
      } else if msg["seq"] as? Int == 4 && msg["done"] != nil {
        let last = state.turns.last!.answer
        precondition(last.contains("杭州") && last.contains("青松"))
        connection.send(state.request("say", text: "先问我要不要把旅行代号改成云朵。等我确认后，只回复新代号和目的地。"))
      } else if msg["seq"] as? Int == 5 && msg["done"] != nil {
        precondition(state.turns.last!.answer.contains("云朵"))
        connection.send(state.request("say", text: "是的，确定。"))
      } else if msg["seq"] as? Int == 6 && msg["done"] != nil {
        let last = state.turns.last!
        precondition(
          last.question == "是的，确定。" && last.answer.contains("杭州") && last.answer.contains("云朵"))
        finished = true
      }
    }
    connection.disconnected = { preconditionFailure("SSH lost") }
    connection.open()
    while !finished && Date().timeIntervalSince(start) < 55 {
      try await Task.sleep(for: .milliseconds(50))
    }
    precondition(finished)
    print(
      "PASS Mac SSH stream, immediate pause, resume, live correction and contextual confirmation")
  }
}
