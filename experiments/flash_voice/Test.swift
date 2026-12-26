import Foundation

@main struct Tests {
  @MainActor static func main() async throws {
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
    precondition(d.transcript.hasSuffix("开头下一句") && d.busy)
    _ = d.request("pause")
    d.receive(["seq": 1, "delta": "过时"])
    precondition(d.paused && !d.busy && !d.transcript.contains("过时"))
    _ = d.request("resume")
    d.receive(["seq": 4, "kind": "resume"])
    _ = d.request("say", text: "换个地方")
    d.receive(["seq": 5, "kind": "edit", "text": "换个地方"])
    d.receive(["seq": 4, "delta": "过时"])
    d.receive(["seq": 5, "delta": "杭州"])
    d.receive(["seq": 5, "done": true])
    precondition(!d.busy && !d.transcript.contains("过时") && d.transcript.hasSuffix("杭州"))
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
        let last = state.transcript.components(separatedBy: "\n").last!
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
