import Foundation

/// Each utterance owns its transcript, including while later audio is queued.
/// A missing part invalidates the whole command, never just its prefix.
final class AXSpeech {
  let firstID: Int
  private(set) var prefix = ""
  private(set) var failed = false

  init(_ firstID: Int) { self.firstID = firstID }

  func invalidate() { failed = true }

  func append(_ event: [String: Any]) -> Bool {
    guard !failed, event["partial"] as? Bool == true,
      event["intent"] as? String == "WAIT", event["error"] == nil,
      let text = event["text"] as? String, !text.isEmpty, !text.contains("<|"),
      prefix.unicodeScalars.count + text.unicodeScalars.count <= 1024
    else { invalidate(); return false }
    prefix += text
    return true
  }
}

/// Only A decides intent. The Mac assigns monotonically increasing execution
/// leases and preserves the exact words; B resolves references from the plan.
struct AXDialogue {
  enum Change { case ignore, stop, plan }
  private(set) var revision = 0
  private(set) var parent = 0
  private(set) var intent = "WAIT"
  private(set) var utterance = ""
  private(set) var goal = ""
  private(set) var submitted = 0

  mutating func accept(_ text: String, intent: String) -> Change {
    if intent == "STOP" { return .stop }
    guard intent == "NEW" || (intent == "APPEND" && submitted > 0),
      !text.isEmpty, text.count <= 1024 else { return .ignore }
    parent = intent == "APPEND" ? submitted : 0
    self.intent = intent
    utterance = text
    goal = parent == 0 ? text : String((goal + "\n" + text).suffix(1024))
    revision += 1
    return .plan
  }

  mutating func markSubmitted() { submitted = revision }
  mutating func reset() {
    let last = revision
    self = AXDialogue()
    revision = last
  }
  func packet() -> [String: Any] {
    ["id": revision, "intent": intent, "text": utterance, "supersedes": parent]
  }
}

struct AXTimeline {
  struct Row: Equatable {
    var start: Int, end: Int
    let title: String, detail: String
  }
  private(set) var rows = [Row]()
  mutating func record(_ title: String, _ detail: String = "", at time: Int, interval: Bool = false) {
    if interval, let last = rows.last, last.title == title, last.detail == detail {
      rows[rows.count - 1].end = max(time, last.end)
    } else {
      rows.append(Row(start: time, end: time, title: title, detail: detail))
      if rows.count > 80 { rows.removeFirst() }
    }
  }
  static func timestamp(_ t: Int) -> String {
    String(format: "%02d:%02d", t / 60, t % 60)
  }
}
