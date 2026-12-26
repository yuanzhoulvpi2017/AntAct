import Foundation

@main struct Tests {
  static func testTurns() {
    var chat = Dialogue()
    _ = chat.request("say", text: "第一句", spoken: true)
    precondition(chat.turns.isEmpty && chat.pendingStatus == "正在理解")
    _ = chat.request("say", text: "补充")
    precondition(chat.turns.count == 1 && chat.turns[0].pending)
    chat.receive(["seq": 1, "kind": "new", "text": "第一句"])
    // The next typed request can be pending while a previous answer streams.
    let answer = "第一段。\n\n你   第二段。"
    chat.receive(["seq": 1, "delta": answer])
    precondition(chat.turns.map(\.question) == ["第一句", "补充"] && chat.turns[0].answer == answer)
    chat.receive(["seq": 2, "kind": "edit", "text": "补充"])
    chat.receive(["seq": 1, "delta": "迟到的文字"])
    precondition(chat.turns.count == 2 && chat.turns[0].answer == answer && !chat.turns[1].pending)
    _ = chat.request("say", text: "OK", audio: Data([1, 2]), spoken: true)
    precondition(chat.pendingStatus == "正在复核")
    chat.receive(["seq": 3, "kind": "keep"])
    precondition(chat.pendingStatus == nil && chat.turns.count == 2 && chat.active == 2)
    _ = chat.request("say", text: "尚未发送的草稿")
    _ = chat.request("cancel")
    chat.receive(["seq": 4, "kind": "new", "text": "不再显示"])
    precondition(chat.turns.count == 2 && !chat.busy && !chat.paused)
    _ = chat.request("say", text: "失败时保留输入")
    chat.receive(["seq": 6, "error": "连接失败"])
    precondition(!chat.busy && chat.lastError == "连接失败" && chat.turns.last?.pending == false)
    for _ in 1...30 {
      _ = chat.request("say", text: "新话题")
      chat.receive(["seq": chat.seq, "kind": "new", "text": "新话题"])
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

  @MainActor static func main() async throws {
    testTurns()
    var q = FinalQueue()
    let first = q.start()
    let second = q.start()
    precondition(q.finish(second, text: "第二句", audio: Data()).isEmpty)
    precondition(q.finish(first, text: "第一句", audio: Data()).map { $0.0 } == ["第一句", "第二句"])
    let stale = q.start()
    q.clear()
    precondition(q.finish(stale, text: "迟到", audio: Data()).isEmpty)
    let noise = q.start()
    precondition(q.finish(noise, text: "", audio: Data()).isEmpty)
    var d = Dialogue()
    let firstRequest = d.request("say", text: "说个故事")
    precondition(firstRequest["audio"] == nil)
    d.receive(["seq": 1, "kind": "new", "text": "说个故事"])
    d.receive(["seq": 1, "delta": "开头"])
    _ = d.request("say", text: "嗯")
    d.receive(["seq": 2, "kind": "keep"])
    d.receive(["seq": 1, "delta": "下一句"])
    precondition(d.turns.last!.answer.hasSuffix("开头下一句") && d.busy)
    _ = d.request("pause")
    d.receive(["seq": 1, "delta": "过时"])
    precondition(d.paused && !d.busy && !d.turns.last!.answer.contains("过时"))
    _ = d.request("resume")
    d.receive(["seq": 4, "kind": "resume"])
    _ = d.request("say", text: "换个地方")
    d.receive(["seq": 5, "kind": "edit", "text": "换个地方"])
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
        finished = true
      }
    }
    connection.disconnected = { preconditionFailure("SSH lost") }
    connection.open()
    while !finished && Date().timeIntervalSince(start) < 55 {
      try await Task.sleep(for: .milliseconds(50))
    }
    precondition(finished)
    print("PASS Mac SSH stream, immediate pause, resume, live correction and context")
  }
}
