import Foundation

/// Keep the two sides separate. Neither newlines in a reply nor words such as
/// "你" inside it should ever be interpreted as a new speaker.
struct Turn: Identifiable, Equatable {
  let id: Int
  var question: String
  var answer = ""
  var pending = false
}

struct Dialogue {
  private(set) var turns: [Turn] = []
  private(set) var paused = false
  private(set) var active: Int?
  private(set) var floor = 0
  private(set) var seq = 0
  private var waiting: [Int: String] = [:]
  private(set) var lastError: String?
  var busy: Bool { active != nil || !waiting.isEmpty }
  var pendingStatus: String? { waiting.keys.max().flatMap { waiting[$0] } }
  var answering: Bool {
    active != nil && turns.last(where: { $0.id == active })?.answer.isEmpty == false
  }

  mutating func request(_ op: String, text: String = "", audio: Data = Data(), spoken: Bool = false)
    -> Packet
  {
    seq += 1
    lastError = nil
    if op == "pause" || op == "cancel" {
      invalidate(before: seq)
      paused = op == "pause"
    } else {
      waiting[seq] = audio.isEmpty ? "正在理解" : "正在复核"
      // Immediately echo typed text. For speech, leave tentative input in the
      // composer until the router distinguishes speech from backchannels.
      if op == "say" && !spoken && !text.isEmpty {
        turns.append(Turn(id: seq, question: text, pending: true))
      }
    }
    var packet: Packet = ["op": op, "text": text, "seq": seq]
    if !audio.isEmpty { packet["audio"] = audio.base64EncodedString() }
    return packet
  }

  private mutating func invalidate(before id: Int) {
    floor = id
    active = nil
    waiting = waiting.filter { $0.key >= id }
    turns.removeAll { $0.pending && $0.id < id }
  }

  // Preserve what the user can read or copy while the connection is down.
  // Pending questions must not look as if they are still being processed.
  mutating func disconnect() {
    active = nil
    waiting.removeAll()
    paused = false
    for index in turns.indices where turns[index].pending { turns[index].pending = false }
  }

  mutating func receive(_ msg: Packet) {
    guard let id = msg["seq"] as? Int, id >= floor else { return }
    if let error = msg["error"] as? String {
      waiting.removeValue(forKey: id)
      if let index = turns.firstIndex(where: { $0.id == id }) { turns[index].pending = false }
      if id == active {
        active = nil
        paused = true
      }
      lastError = error
    } else if let kind = msg["kind"] as? String {
      waiting.removeValue(forKey: id)
      turns.removeAll { $0.pending && $0.id == id }
      switch kind {
      case "hold", "play":
        paused = kind == "hold"
      case "keep", "progress":
        // An acknowledgment can arrive while a previous reply is streaming.
        break
      case "pause", "cancel":
        invalidate(before: id)
        paused = msg["state"] as? String == "paused"
      case "resume", "new", "edit":
        invalidate(before: id)
        paused = false
        active = id
        let question = kind == "resume" ? "继续" : (msg["text"] as? String ?? "")
        let insertion = turns.firstIndex { $0.id > id } ?? turns.endIndex
        turns.insert(Turn(id: id, question: question), at: insertion)
      default: break
      }
    } else if id == active {
      if let delta = msg["delta"] as? String, let index = turns.lastIndex(where: { $0.id == id }) {
        turns[index].answer += delta
      }
      if msg["done"] as? Bool == true { active = nil }
    }
    // Bound local display history by complete turns. B owns its own context.
    if msg["done"] != nil || msg["kind"] != nil || msg["error"] != nil {
      var length = turns.reduce(0) { $0 + $1.question.count + $1.answer.count }
      while turns.count > 1 && length > 12000 && turns[0].id != active && !turns[0].pending {
        let old = turns.removeFirst()
        length -= old.question.count + old.answer.count
      }
    }
  }
}
