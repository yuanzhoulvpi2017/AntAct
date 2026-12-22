import Foundation

/// Each utterance owns its transcript, including while later audio is queued.
/// A missing part invalidates the whole command, never just its prefix.
final class AXSpeech {
  let firstID: Int
  private(set) var prefix = ""
  private(set) var failed = false

  init(_ firstID: Int) { self.firstID = firstID }

  func invalidate() { failed = true }

  // Treat the whole transcription as invalid. Stripping a marker could turn
  // an incomplete quotation or a negated action into a different command.
  static func containsMarker(_ text: String) -> Bool {
    ["<|", "|>", "<CHATTING>", "<CHATTED>", "<START>"].contains(where: text.contains)
  }

  func append(_ event: [String: Any]) -> Bool {
    guard !failed, event["partial"] as? Bool == true,
      event["intent"] as? String == "WAIT", event["error"] == nil,
      let text = event["text"] as? String, !text.isEmpty,
      prefix.unicodeScalars.count + text.unicodeScalars.count <= 1024,
      !Self.containsMarker(prefix + text)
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
    let time: Date
    let title: String, detail: String
  }
  private(set) var rows = [Row]()

  // Activity without content lives in the header only.
  @discardableResult
  mutating func record(_ title: String, _ detail: String = "", at time: Date = Date()) -> Bool {
    guard !detail.isEmpty else { return false }
    rows.append(Row(time: time, title: title, detail: detail))
    if rows.count > 80 { rows.removeFirst() }
    return true
  }

  private static let clock: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .autoupdatingCurrent
    formatter.dateFormat = "HH:mm:ss"
    return formatter
  }()

  static func timestamp(_ time: Date) -> String { clock.string(from: time) }
}
