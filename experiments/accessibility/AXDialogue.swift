import Foundation

/// The speech sequence does not own a B revision. Only an accepted instruction
/// can replace the current goal. Dispatched steps belong to the old id.
@MainActor
struct AXDialogue {
  enum Change: Equatable { case ignore, stop, plan, tooLong }
  private(set) var revision = 0
  private(set) var goal = ""
  private(set) var prior = ""
  private(set) var update = ""
  private(set) var supersedes = 0
  private(set) var opened = ""
  private var submitted = 0
  private var progressed = false

  private static func trim(_ value: String) -> String {
    value.trimmingCharacters(in: CharacterSet(charactersIn: " \n\t\r。，,！？!?."))
  }

  // Typed input bypasses A. A's explicit WAIT must always win over its transcript.
  mutating func accept(_ input: String, intent: String? = nil) -> Change {
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let clean = Self.trim(text.precomposedStringWithCompatibilityMapping)
    let key = clean.replacingOccurrences(of: " ", with: "").lowercased()
    if intent == "STOP" { return .stop }
    if let intent, !["NEW", "APPEND"].contains(intent) { return .ignore }
    if ["", "wait", "没听清", "没听清楚", "嗯", "哦", "好的", "好", "对", "是的", "谢谢",
        "嗯,好的", "对,好的", "继续", "不要停", "听一下"].contains(key) {
      return .ignore
    }
    let stop = #"^(?:请|先|帮我)*(?:(?:停|停下|停止|暂停|取消|终止|中止|停一停)(?:一下|一会儿|执行|操作|当前任务|任务)?|算了|不用了|(?:别|不要)(?:执行|做|操作|继续)了?|stop|cancel|pause)吧?$"#
    if key.range(of: stop, options: .regularExpression) != nil {
      return .stop
    }

    let continuing = clean.range(of: #"^(?:然后|接着|再|继续|顺便|并且?|改成|改为|换成|换为|补充|加上)"#,
                                 options: .regularExpression) != nil
    let unfinished = Self.trim(goal).range(of: #"(?:搜索|搜一下|搜下|搜一搜|查找)$"#,
                                          options: .regularExpression) != nil
    let append = !goal.isEmpty && (intent == "APPEND" || continuing || (intent == nil && unfinished))
    let next = append ? extending(clean, unfinished: unfinished) : text
    guard !next.isEmpty else { return .ignore }
    guard next.utf8.count <= 1024, text.utf8.count <= 1024 else { return .tooLong }
    prior = append ? goal : ""
    update = append ? text : ""
    supersedes = append ? submitted : 0
    if !append { submitted = 0 }
    goal = next
    opened = ""
    progressed = false
    revision += 1
    return .plan
  }

  private func extending(_ fragment: String, unfinished: Bool) -> String {
    let previous = Self.trim(goal)
    let suffix = fragment.replacingOccurrences(
      of: #"^(?:然后|接着|继续|顺便|并且?|再)[ ,，]*"#, with: "", options: .regularExpression)
    let correction = suffix.range(of: #"^(?:改成|改为|换成|换为)[ ,，:]*"#, options: .regularExpression)
    let addition = suffix.range(of: #"^(?:补充(?:一下)?|加上)[ ,，:]*"#, options: .regularExpression)
    if let lead = correction ?? addition {
      let value = String(suffix[lead.upperBound...])
      guard !value.isEmpty else { return "" }
      if let next = AXCatalog.searchTarget(value) {
        if next.site.isEmpty, value.hasPrefix("搜") || value.hasPrefix("查找"),
           let old = AXCatalog.searchTarget(previous), !old.site.isEmpty {
          return "在" + old.site + "搜索 " + next.query
        }
        return value
      }
      if let target = AXCatalog.searchTarget(previous) {
        let prefix = target.site.isEmpty ? "搜索 " : "在" + target.site + "搜索 "
        return prefix + (correction == nil ? target.query + " " : "") + value
      }
      if correction != nil {
        if previous.hasPrefix("打开"), !value.hasPrefix("打开"),
           !previous.contains("，"), !previous.contains(",") { return "打开" + value }
        return value
      }
      if unfinished { return previous + " " + value }
    }
    if let old = AXCatalog.searchTarget(previous), !old.site.isEmpty,
      let follow = AXCatalog.searchTarget(suffix), follow.site.isEmpty,
      suffix.hasPrefix("搜") || suffix.hasPrefix("查找") {
      return "在" + old.site + "搜索 " + follow.query
    }
    if unfinished && AXCatalog.searchQuery(suffix) == nil { return previous + " " + suffix }
    let combined = previous + "，然后" + suffix
    if let target = AXCatalog.searchTarget(combined), !target.site.isEmpty { return combined }
    // Keep the earlier goal in prior, but never authorize a second dispatch of
    // something already sent to macOS. B also receives the actual step receipts.
    if progressed || !opened.isEmpty ||
        (AXCatalog.searchQuery(suffix) != nil && AXCatalog.searchQuery(previous) != nil) {
      return suffix
    }
    return combined
  }

  mutating func markSubmitted() { submitted = revision }
  mutating func markProgress() { progressed = true }

  mutating func followOpen(_ name: String) {
    supersedes = submitted
    opened = name
    prior = ""
    update = ""
    revision += 1
  }

  mutating func reset() {
    let next = revision + 1
    self = AXDialogue()
    revision = next
  }

  func packet() -> [String: Any] {
    ["id": revision, "text": goal, "prior": prior, "update": update,
     "supersedes": supersedes, "after_open": !opened.isEmpty]
  }
}
