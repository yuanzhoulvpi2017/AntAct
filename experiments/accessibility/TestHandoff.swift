import Foundation

/// Real AgentScope and DeepSeek over SSH. Only synthetic data leaves this test.
/// Browser calls always use a recording sink. --execute opts into 89×78 in Calculator.
@main
struct TestHandoff {
  @MainActor static func main() async throws {
    let live = CommandLine.arguments.contains("--execute")
    let pipe = AXTransport(.planner)
    var ready = false, calls: [[String: Any]] = [], tasks: [[String: Any]] = []
    try pipe.start { event in
      if event["ready"] as? Bool == true { ready = event["protocol"] as? Int == 2 }
      if let list = event["tasks"] as? [[String: Any]] { tasks = list }
      if event["tool"] != nil { calls.append(event) }
      if let error = event["error"] { print(error); exit(1) }
      if event["offline"] != nil { print("B disconnected"); exit(1) }
    }
    defer { pipe.close() }

    func wait(_ condition: () -> Bool) async throws {
      for _ in 0..<800 {
        if condition() { return }
        if let last = tasks.last, ["failed", "wait"].contains(last["state"] as? String ?? "") {
          print("Incomplete task", last["detail"] ?? ""); exit(1)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
      }
      print("Timed out waiting for B"); exit(1)
    }
    func call(_ id: Int, _ serial: Int, _ name: String) async throws -> [String: Any] {
      try await wait { !calls.isEmpty }
      let req = calls.removeFirst()
      guard req["id"] as? Int == id, req["call"] as? Int == serial,
            req["tool"] as? String == name, let args = req["args"] as? [String: Any]
      else { print("Unexpected tool", req); exit(1) }
      print("B", id, name, args)
      return args
    }
    func reply(_ id: Int, _ serial: Int, _ detail: String, data: [String: Any]? = nil) throws {
      var packet: [String: Any] = ["id": id, "call": serial, "receipt": "result", "ok": true, "detail": detail]
      packet["data"] = data
      try pipe.send(packet)
    }
    try await wait { ready }
    let initial = "打开浏览器，进入B站，然后搜索编程教程"
    try pipe.send(["id": 1, "intent": "NEW", "text": initial])
    let first = try await call(1, 1, "web_search")
    let old = try AXCatalog.decode("web_search", first)
    precondition(old == .search("编程教程", site: "B站"))
    // Interrupt an outstanding call and deliver its stale completion AFTER the handoff.
    try pipe.send(["cancel": 1])
    let change = "把刚才的关键词换成旅行"
    try pipe.send(["id": 2, "intent": "APPEND", "text": change, "supersedes": 1])
    try reply(1, 1, "迟到的回执")
    let second = try await call(2, 1, "web_search")
    let search = try AXCatalog.decode("web_search", second)
    precondition(search == .search("旅行", site: "B站"))
    var urls: [URL] = []
    let sink = AXCatalog { urls.append($0); return true }
    sink.userText = initial + "\n" + change
    _ = try sink.describe(search)
    precondition(sink.canAutoPerform(search))
    try reply(2, 1, try await sink.perform(search))
    try await wait { tasks.last?["state"] as? String == "completed" }
    precondition(urls == [AXCatalog.searchURL("旅行", site: "B站")!])
    precondition(tasks.compactMap { $0["state"] as? String } == ["interrupted", "completed"])
    precondition(tasks.compactMap { $0["plan_id"] as? Int } == [1, 1])
    precondition(tasks[1]["supersedes"] as? Int == 1)
    print("PASS one shared plan and one search, stale B1 ignored")

    let text = "打开计算器，然后计算八十九乘七十八等于多少"
    try pipe.send(["id": 3, "intent": "NEW", "text": text])
    let open = try AXCatalog.decode("open_app", try await call(3, 1, "open_app"))
    precondition(open == .open("计算器"))
    let app = AXCatalog()
    app.userText = text
    if live {
      _ = try app.capture()
      _ = try app.describe(open)
      precondition(app.canAutoPerform(open))
      try reply(3, 1, try await app.perform(open))
    } else { try reply(3, 1, "已打开计算器") }
    _ = try await call(3, 2, "ax_snapshot")
    var labels = (0...9).map(String.init) + ["加", "乘", "等于", "全部清除"]
    if live {
      let data = try app.capture(includeApps: false)
      precondition(data["app"] as? String == "计算器")
      labels = data["buttons"] as? [String] ?? []
    }
    try reply(3, 2, "已读取", data: ["app": "计算器", "buttons": labels])
    let press = try AXCatalog.decode("ax_press", try await call(3, 3, "ax_press"))
    let keys = [labels.contains("全部清除") ? "全部清除" : "清除", "8", "9", "乘", "7", "8", "等于"]
    precondition(press == .press(keys))
    if live {
      _ = try app.describe(press)
      precondition(app.canAutoPerform(press))
      try reply(3, 3, try await app.perform(press))
    } else { try reply(3, 3, "已按下指定按钮") }
    try await wait { tasks.last?["state"] as? String == "completed" }
    precondition(tasks.last?["plan_id"] as? Int == 3)
    precondition(calls.isEmpty)
    print("PASS open, snapshot, press in the same B3 turn")
  }
}
