import Foundation

/// Exercise takeover through the real Mac dispatcher with a recording URL sink.
/// --live sends synthetic text to B. It never captures or controls the desktop.
@main
struct TestAXDialogue {
  @MainActor static func main() async throws {
    var flow = AXDialogue()
    precondition(flow.accept("打开浏览器", intent: "NEW") == .plan)
    flow.markSubmitted()
    for phrase in ["", "嗯", "改成时钟", "停下", "没听清"] {
      precondition(flow.accept(phrase, intent: "WAIT") == .ignore)
      precondition(flow.goal == "打开浏览器" && flow.revision == 1)
    }
    precondition(flow.accept("WAIT") == .ignore)
    precondition(flow.accept("嗯，好的") == .ignore)
    precondition(flow.accept("不要停") == .ignore)
    precondition(flow.accept("请取消当前任务") == .stop)
    precondition(flow.accept("然后搜索 B 站。", intent: "APPEND") == .plan)
    precondition(flow.goal == "打开浏览器，然后搜索 B 站")
    precondition(flow.revision == 2 && flow.supersedes == 1 && flow.prior == "打开浏览器")
    precondition(flow.update == "然后搜索 B 站。")
    flow.markSubmitted()
    var urls: [URL] = []
    let obsolete = AXCatalog { urls.append($0); return true }
    obsolete.userText = flow.goal
    let first = "SEARCH B站"
    _ = try obsolete.describe(first)
    precondition(obsolete.canAutoPerform(first))
    let id = flow.revision
    obsolete.shouldStop = { flow.revision != id }
    precondition(flow.accept("改成 C 站。", intent: "APPEND") == .plan)
    let stale = try? await obsolete.perform(first)
    precondition(stale == nil && urls.isEmpty)
    precondition(flow.goal == "搜索 C 站" && flow.supersedes == 2)
    flow.markSubmitted()
    flow.markProgress()
    precondition(flow.accept("再加上音乐") == .plan)
    precondition(flow.goal == "搜索 C 站 音乐" && flow.supersedes == 3)
    precondition(flow.accept("打开时钟") == .plan)
    precondition(flow.prior.isEmpty && flow.supersedes == 0)
    flow.markSubmitted()
    flow.markProgress()
    precondition(flow.accept("然后切换到秒表", intent: "APPEND") == .plan)
    precondition(flow.goal == "切换到秒表" && flow.prior == "打开时钟")
    precondition(flow.accept("打开浏览器，然后搜索") == .plan)
    precondition(flow.accept("B站", intent: "APPEND") == .plan)
    precondition(AXCatalog.searchQuery(flow.goal) == "B站")
    precondition(flow.accept("打开浏览器，进入b站，然后搜索编程教程") == .plan)
    flow.markSubmitted()
    flow.markProgress()
    precondition(flow.accept("改成 Swift UI", intent: "APPEND") == .plan)
    precondition(AXCatalog.searchTarget(flow.goal)?.site == "B站")
    precondition(AXCatalog.searchQuery(flow.goal) == "Swift UI")
    precondition(flow.accept("然后搜索旅行") == .plan)
    precondition(AXCatalog.searchTarget(flow.goal)?.site == "B站")
    precondition(AXCatalog.searchQuery(flow.goal) == "旅行")
    precondition(flow.accept("改成搜索钢琴", intent: "APPEND") == .plan)
    precondition(AXCatalog.searchTarget(flow.goal)?.site == "B站")
    precondition(AXCatalog.searchQuery(flow.goal) == "钢琴")
    precondition(flow.accept("打开浏览器，进入B站", intent: "NEW") == .plan)
    flow.markSubmitted()
    flow.markProgress()
    precondition(flow.accept("然后搜索旅行", intent: "APPEND") == .plan)
    precondition(AXCatalog.searchTarget(flow.goal)?.site == "B站")
    precondition(AXCatalog.searchQuery(flow.goal) == "旅行")
    precondition(flow.accept("搜索B站", intent: "NEW") == .plan)
    precondition(AXCatalog.searchTarget(flow.goal)?.site == "")
    precondition(flow.accept("停一下", intent: "STOP") == .stop)
    let before = flow.revision
    flow.reset()
    precondition(flow.revision > before && flow.goal.isEmpty && flow.supersedes == 0)
    print("PASS WAIT, STOP, linked updates, corrections, no duplicate dispatch")

    guard CommandLine.arguments.contains("--live") else { return }
    let b = AXTransport(.planner)
    var ready = false, tasks: [[String: Any]] = [], replies: [Int: String] = [:]
    try b.start { event in
      if event["ready"] as? Bool == true { ready = true }
      if let list = event["tasks"] as? [[String: Any]] { tasks = list }
      if let id = event["id"] as? Int, let plan = event["plan"] as? String {
        replies[id] = plan
        print(id, plan, event["ms"] ?? "?", "ms")
      }
      if let error = event["error"] { print(error); exit(1) }
    }
    defer { b.close() }
    func wait(_ condition: () -> Bool) async throws {
      for _ in 0..<1000 {
        if condition() { return }
        try await Task.sleep(nanoseconds: 20_000_000)
      }
      print("B timed out"); exit(1)
    }
    try await wait { ready }
    var live = AXDialogue()
    precondition(live.accept("打开浏览器", intent: "NEW") == .plan)
    var packet = live.packet()
    packet["apps"] = ["浏览器"]
    try b.send(packet)
    live.markSubmitted()
    try await wait { tasks.count == 1 }
    precondition(live.accept("嗯，好的", intent: "WAIT") == .ignore)
    try await wait { replies[1] != nil }
    precondition(replies[1] == "OPEN 浏览器")
    for (id, update) in [(2, "然后搜索B站"), (3, "改成C站")] {
      precondition(live.accept(update, intent: "APPEND") == .plan)
      try b.send(["cancel": live.supersedes])
      try b.send(live.packet())
      live.markSubmitted()
      try await wait { replies[id] != nil }
      precondition(tasks.last?["supersedes"] as? Int == id - 1)
      precondition(tasks.last?["update"] as? String == update)
    }
    precondition(replies[2] == "SEARCH B站" && replies[3] == "SEARCH C站")
    let catalog = AXCatalog { urls.append($0); return true }
    catalog.userText = live.goal
    let plan = replies[3]!
    _ = try catalog.describe(plan)
    precondition(catalog.canAutoPerform(plan))
    try b.send(["id": 3, "receipt": "started"])
    _ = try await catalog.perform(plan)
    try b.send(["id": 3, "receipt": "completed"])
    try await wait { tasks.last?["state"] as? String == "completed" }
    precondition(urls.count == 1 && urls.first == AXCatalog.searchURL("C站"))
    let states = tasks.compactMap { $0["state"] as? String }
    precondition(states == ["interrupted", "interrupted", "completed"])
    print("PASS", states, "one dispatch to test sink")
  }
}
