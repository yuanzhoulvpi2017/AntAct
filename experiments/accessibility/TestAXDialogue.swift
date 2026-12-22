import Foundation

/// Simulate time and Mac actions, without a live model or desktop access.
@main
struct TestAXDialogue {
  @MainActor static func main() async throws {
    for text in ["<|SOA|>sample_1<|EOA|>", "不要<|SOA|>打开", "EOA|>停下", "<CHATTING>", "<CHATTED>打开", "<START>打开"] {
      precondition(AXSpeech.containsMarker(text))
      precondition(!AXSpeech(1).append(["partial": true, "intent": "WAIT", "text": text]))
    }
    precondition(!AXSpeech.containsMarker("记录到备忘录里"))
    let split = AXSpeech(1)
    precondition(split.append(["partial": true, "intent": "WAIT", "text": "前面<"]))
    precondition(!split.append(["partial": true, "intent": "WAIT", "text": "|SOA"]))
    let long = AXSpeech(1)
    let part: [String: Any] = ["partial": true, "intent": "WAIT", "text": "打开天气"]
    precondition(long.append(part))
    precondition(long.append(["partial": true, "intent": "WAIT", "text": "看一下"]))
    precondition(long.prefix == "打开天气看一下")
    let next = AXSpeech(4)
    long.invalidate()
    precondition(!long.append(part) && long.failed && next.prefix.isEmpty)
    precondition(!next.append(["intent": "NEW", "text": "打开天气"]))
    precondition(next.failed && !next.append(part))
    precondition(!AXSpeech(5).append(["partial": true, "intent": "WAIT", "text": ""]))
    precondition(!AXSpeech(6).append(["partial": true, "intent": "WAIT",
      "text": String(repeating: "字", count: 1025)]))
    var flow = AXDialogue()
    precondition(flow.accept("改一下", intent: "APPEND") == .ignore)
    precondition(flow.accept("打开天气", intent: "NEW") == .plan)
    flow.markSubmitted()
    for phrase in ["", "嗯", "改成时钟", "停下", "没听清"] {
      precondition(flow.accept(phrase, intent: "WAIT") == .ignore)
      precondition(flow.revision == 1 && flow.submitted == 1)
    }
    precondition(flow.accept("停", intent: "invalid") == .ignore)
    let old = AXCatalog()
    let id = flow.revision
    old.shouldStop = { flow.revision != id }
    precondition(flow.accept("我还是想看北京。", intent: "APPEND") == .plan)
    precondition(old.shouldStop())
    precondition(flow.packet()["text"] as? String == "我还是想看北京。")
    precondition(flow.parent == 1 && flow.revision == 2)
    flow.markSubmitted()
    precondition(flow.accept("然后呢", intent:"NEW") == .plan)
    precondition(flow.parent == 0 && flow.goal == "然后呢")
    precondition(flow.accept("先放一放", intent: "STOP") == .stop)
    flow.reset()
    precondition(flow.submitted == 0 && flow.goal.isEmpty)
    var log = AXTimeline()
    let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 22,
      hour: 9, minute: 5, second: 2))!
    log.record("已下发", "打开浏览器", at: now)
    for status in ["观测中", "正在听", "听写中", "理解中", "观察画面", "停止聆听"] {
      precondition(!log.record(status))
    }
    log.record("未下发", "嗯")
    log.record("收音停止", "麦克风不可用")
    precondition(log.rows.count == 3 && log.rows.last?.title == "收音停止")
    precondition(AXTimeline.timestamp(log.rows[0].time) == "09:05:02")
    for _ in 1...100 { log.record("已下发", "同一句也要保留") }
    precondition(log.rows.count == 80)
    print("PASS model routing, handoff, stale dispatch, timeline")
  }
}
