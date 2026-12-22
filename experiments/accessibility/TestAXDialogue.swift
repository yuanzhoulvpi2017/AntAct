import Foundation

/// Simulate time and Mac actions, without a live model or desktop access.
@main
struct TestAXDialogue {
  @MainActor static func main() async throws {
    var flow = AXDialogue()
    precondition(flow.accept("改一下", intent: "APPEND") == .ignore)
    precondition(flow.accept("打开浏览器，在B站搜索编程教程", intent: "NEW") == .plan)
    flow.markSubmitted()
    for phrase in ["", "嗯", "改成时钟", "停下", "没听清"] {
      precondition(flow.accept(phrase, intent: "WAIT") == .ignore)
      precondition(flow.revision == 1 && flow.submitted == 1)
    }
    precondition(flow.accept("停", intent: "invalid") == .ignore)
    var urls: [URL] = []
    let old = AXCatalog { urls.append($0); return true }
    old.userText = flow.goal
    let first = AXCatalog.Plan.search("编程教程", site: "B站")
    _ = try old.describe(first)
    precondition(old.canAutoPerform(first))
    let id = flow.revision
    old.shouldStop = { flow.revision != id }
    precondition(flow.accept("我还是想看旅行。", intent: "APPEND") == .plan)
    let stale = try? await old.perform(first)
    precondition(stale == nil && urls.isEmpty)
    precondition(flow.packet()["text"] as? String == "我还是想看旅行。")
    precondition(flow.parent == 1 && flow.revision == 2)
    flow.markSubmitted()
    let current = AXCatalog { urls.append($0); return true }
    current.userText = flow.goal
    let plan = AXCatalog.Plan.search("旅行", site: "B站")
    _ = try current.describe(plan)
    precondition(current.canAutoPerform(plan))
    _ = try await current.perform(plan)
    let replay = try? await current.perform(plan)
    precondition(replay == nil && urls == [AXCatalog.searchURL("旅行", site: "B站")!])
    precondition(flow.accept("搜索取消订单的流程", intent: "NEW") == .plan)
    precondition(flow.parent == 0 && flow.goal == "搜索取消订单的流程")
    precondition(flow.accept("先放一放", intent: "STOP") == .stop)
    flow.reset()
    precondition(flow.submitted == 0 && flow.goal.isEmpty)
    var log = AXTimeline()
    log.record("已下发", "打开浏览器", at: 1)
    for second in 2...10 { log.record("观测中", at: second, interval: true) }
    log.record("未下发", "嗯", at: 11)
    log.record("观测中", at: 12, interval: true)
    precondition(log.rows.count == 4 && log.rows[1].start == 2 && log.rows[1].end == 10)
    precondition(AXTimeline.timestamp(72) == "01:12")
    for i in 13...100 { log.record("已下发", "同一句也要保留", at: i) }
    precondition(log.rows.count == 80)
    print("PASS model routing, handoff, stale dispatch, single-use approval, timeline")
  }
}
