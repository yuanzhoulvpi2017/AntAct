import Foundation

/// Real AgentScope and DeepSeek over SSH. Only synthetic data leaves this test.
/// --execute opts into an exact 89×78 sequence in Calculator.
@main
struct TestHandoff {
  @MainActor static func main() async throws {
    setbuf(stdout, nil)
    let live = CommandLine.arguments.contains("--execute")
    let pipe = AXTransport(.planner)
    var ready = false, calls: [[String: Any]] = [], tasks: [[String: Any]] = []
    try pipe.start { event in
      if event["ready"] as? Bool == true { ready = event["protocol"] as? Int == 4 }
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
    try pipe.send(["id": 1, "intent": "NEW", "text": "打开天气，查看北京的天气"])
    let first = try await call(1, 1, "open_app")
    precondition(first["name"] as? String == "天气")
    try reply(1, 1, "已打开天气")
    _ = try await call(1, 2, "ax_snapshot")
    try pipe.send(["cancel": 1])
    try pipe.send(["id": 2, "intent": "NEW", "text": "刚才那个城市改为上海，在刚打开的应用里看一下"])
    try reply(1, 2, "迟到的回执")
    _ = try await call(2, 1, "ax_snapshot")
    let field: [String: Any] = ["id": "n1_2", "role": "AXTextField", "subrole": "AXSearchField",
                                "actions": ["set_value"], "label": "城市或机场"]
    try reply(2, 1, "已读取", data: ["app": "天气", "controls": [field]])
    let fill = try AXCatalog.decode("ax_set_value", try await call(2, 2, "ax_set_value"))
    precondition(fill == .setValue("n1_2", "上海"))
    try reply(2, 2, "已填写")
    _ = try await call(2, 3, "ax_snapshot")
    let city: [String: Any] = ["id": "n2_5", "role": "AXButton", "label": "上海市", "actions": ["press"]]
    try reply(2, 3, "已读取", data: ["app": "天气", "controls": [city]])
    let choice = try AXCatalog.decode("ax_press", try await call(2, 4, "ax_press"))
    precondition(choice == .press(["n2_5"]) || choice == .press(["上海市"]))
    try reply(2, 4, "已按下上海市")
    _ = try await call(2, 5, "ax_snapshot")
    try reply(2, 5, "已读取", data: ["app":"天气","controls":[["role":"AXStaticText","label":"上海市 15°C 多云"]]])
    try await wait { tasks.last?["state"] as? String == "completed" }
    precondition((tasks.last?["answer"] as? String)?.contains("15") == true)
    precondition(tasks.compactMap { $0["state"] as? String } == ["interrupted", "completed"])
    precondition(tasks.compactMap { $0["plan_id"] as? Int } == [1, 1])
    precondition(tasks[1]["supersedes"] as? Int == 1)
    print("PASS shared plan across NEW, stale B1 ignored, read back result")

    let text = "打开计算器，清空当前算式后一次按完 89×78=，再看一眼显示的结果"
    try pipe.send(["id": 3, "intent": "NEW", "text": text])
    let open = try AXCatalog.decode("open_app", try await call(3, 1, "open_app"))
    precondition(open == .open("计算器"))
    let app = AXCatalog()
    if live {
      _ = try app.capture()
      _ = try app.describe(open)
      precondition(app.canAutoPerform(open))
      try reply(3, 1, try await app.perform(open))
    } else { try reply(3, 1, "已打开计算器") }
    var done = [String]()
    var serial = 1, refs = [String: String]()
    var keys = ["全部清除", "8", "9", "乘", "7", "8", "等于"]
    var verified = false
    while true {
      try await wait { !calls.isEmpty || (tasks.last?["id"] as? Int == 3 && tasks.last?["state"] as? String == "completed") }
      guard let tool = calls.first?["tool"] as? String else { break }
      serial += 1
      let args = try await call(3, serial, tool)
      if tool == "ax_snapshot" {
        var labels = (0...9).map(String.init) + ["加", "乘", "等于", keys[0]]
        if live {
          let data = try app.capture(includeApps: false, expectedPID: app.processID)
          precondition(data["app"] as? String == "计算器")
          let controls = data["controls"] as? [[String: Any]] ?? []
          let available = controls.compactMap { $0["label"] as? String }
          if done.isEmpty && !available.contains("全部清除") { keys[0] = "清除" }
          labels = labels.filter(available.contains)
          if !labels.contains(keys[0]) && available.contains(keys[0]) { labels.append(keys[0]) }
          if done == keys && !available.contains(where: { $0.replacingOccurrences(of:",",with:"").contains("6942") }) {
            print("Result not exposed by Calculator"); exit(1)
          }
        }
        refs.removeAll()
        var controls: [[String:Any]] = []
        for (i, label) in labels.enumerated() {
          let ref = "n\(serial)_\(i)"
          refs[ref] = label
          controls.append(["id":ref,"role":"AXButton","label":label,"actions":["press"]])
        }
        if done == keys {
          verified = true
          controls.append(["role":"AXStaticText","label":"6942"])
        }
        try reply(3, serial, "已读取", data: ["app":"计算器", "controls":controls])
      } else {
        let plan = try AXCatalog.decode(tool,args)
        guard case .press(let ids) = plan else {print("Unexpected action"); exit(1)}
        let batch = ids.map { refs[$0] ?? $0 }
        guard keys.starts(with: done + batch) else {print("Unexpected sequence",batch);exit(1)}
        if live {
          let press = AXCatalog.Plan.press(batch)
          _ = try app.describe(press, effect: AXCatalog.decodeEffect(plan, args))
          precondition(app.canAutoPerform(press))
          try reply(3, serial, try await app.perform(press))
        } else { try reply(3, serial, "已按下" + batch.joined(separator:" ")) }
        done += batch
      }
    }
    precondition(verified && done == keys)
    precondition(tasks.last?["plan_id"] as? Int == 3)
    precondition(calls.isEmpty)
    print("PASS open, snapshot, press in the same B3 turn")
  }
}
