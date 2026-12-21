import AppKit

/// Live DeepSeek test on synthetic instructions. No microphone or private desktop
/// data. --execute additionally opens Calculator and allows one exact sequence.
@main
struct TestHandoff {
  @MainActor static func main() async throws {
    let live = CommandLine.arguments.contains("--execute")
    let pipe = AXTransport(.planner)
    var ready = false, replies: [Int: String] = [:], tasks: [[String: Any]] = []
    try pipe.start { event in
      if event["ready"] as? Bool == true { ready = true }
      if let list = event["tasks"] as? [[String: Any]] { tasks = list }
      if let id = event["id"] as? Int, let plan = event["plan"] as? String { replies[id] = plan }
      if let error = event["error"] as? String { print(error); exit(1) }
    }
    defer { pipe.close() }

    func wait(_ condition: () -> Bool) async throws {
      for _ in 0..<400 {
        if condition() { return }
        try await Task.sleep(nanoseconds: 50_000_000)
      }
      print("Timed out waiting for B"); exit(1)
    }
    func verify(_ ok: Bool, _ note: String) {
      guard ok else { print("FAIL", note); exit(1) }
    }
    try await wait { ready }
    let text = "打开计算器，然后计算八十九乘七十八等于多少"
    let open = "OPEN 计算器"
    func expected(_ candidates: [String]) -> [String] {
      [candidates.contains("全部清除") ? "全部清除" : "清除", "8", "9", "乘", "7", "8", "等于"]
    }
    let app = AXCatalog()
    if live {
      let names = try app.capture()["apps"] as? [String] ?? []
      verify(names.contains("计算器"), "Missing Chinese Calculator label")
    }
    try pipe.send(["id": 1, "text": text, "app": "时钟", "apps": ["计算器"], "buttons": ["秒表"]])
    try await wait { replies[1] != nil }
    verify(replies[1] == open, "OPEN")
    print("B1", open)
    try pipe.send(["id": 1, "receipt": "started"])
    var labels = expected(["全部清除"]) + ["加","0","1","2","3","4","5","6"]
    labels = Array(Set(labels)).sorted()
    if live {
      _ = try app.describe(open)
      print(try await app.perform(open))
      try await Task.sleep(nanoseconds: 400_000_000)
      let state = try app.capture(includeApps: false)
      verify(state["app"] as? String == "计算器", "Wrong foreground app")
      labels = state["buttons"] as? [String] ?? []
      verify(expected(labels).allSatisfy(labels.contains), "Some controls are missing")
    }
    let keys = expected(labels)
    let press = "PRESS " + keys.joined(separator: "|")
    try pipe.send(["id": 1, "receipt": "completed"])
    try pipe.send(["id": 2, "text": text, "app": "计算器", "after_open": true, "buttons": labels])
    try await wait { replies[2] != nil }
    print("B2", replies[2]!)
    verify(replies[2] == press, "Unexpected sequence")
    try pipe.send(["id": 2, "receipt": "started"])
    // Stop after two button receipts. A stale completion must not undo cancellation.
    if live {
      var steps = 0
      app.shouldStop = { steps >= 2 }
      app.onPressed = { label in
        steps += 1
        try? pipe.send(["id": 2, "receipt": "step", "detail": label])
      }
      _ = try app.describe(press)
      let result = try? await app.perform(press)
      verify(result == nil && steps == 2, "Local stop did not interrupt AX dispatch")
    } else {
      for label in keys.prefix(2) { try pipe.send(["id": 2, "receipt": "step", "detail": label]) }
    }
    try pipe.send(["cancel": 2])
    try pipe.send(["id": 3, "text": "切换到秒表", "app": "时钟", "buttons": ["世界时钟","启动","秒表","计时器","闹钟"]])
    try pipe.send(["id": 2, "receipt": "completed"])
    try await wait { replies[3] != nil && tasks.count == 3 }
    print("B3", replies[3]!, "preview")
    verify(replies[3] == "PRESS 秒表", "Wrong tab")
    let states = tasks.compactMap { $0["state"] as? String }
    verify(states == ["completed", "interrupted", "proposed"], "Task state: " + states.description)
    verify(tasks[1]["steps"] as? [String] == Array(keys.prefix(2)), "Lost partial receipt")
    print(states, "partial:", keys.prefix(2).joined(separator: " → "))
    if live {
      // A new explicit test instruction. Never resume the interrupted task.
      let fresh = AXCatalog()
      let state = try fresh.capture(includeApps: false)
      verify(state["app"] as? String == "计算器", "Focus changed")
      try pipe.send(["id": 4, "text": text, "app": "计算器", "buttons": state["buttons"]!])
      try await wait { replies[4] != nil }
      print("B4", replies[4]!)
      let freshKeys = expected(state["buttons"] as! [String])
      verify(replies[4] == "PRESS " + freshKeys.joined(separator: "|"), "New sequence mismatch")
      _ = try fresh.describe(replies[4]!)
      try pipe.send(["id": 4, "receipt": "started"])
      fresh.onPressed = { try? pipe.send(["id": 4, "receipt": "step", "detail": $0]) }
      print(try await fresh.perform(replies[4]!))
      try pipe.send(["id": 4, "receipt": "completed"])
      try await wait { tasks.last?["state"] as? String == "completed" }
    }
    print("PASS")
  }
}
