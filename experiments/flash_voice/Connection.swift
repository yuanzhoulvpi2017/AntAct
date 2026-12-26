import Foundation

typealias Packet = [String: Any]

@MainActor final class Connection {
  private let writer = DispatchQueue(label: "antact.voice.send")
  private var process: Process?
  private var input: FileHandle?
  private var epoch = 0
  var receive: (Packet) -> Void = { _ in }
  var disconnected: () -> Void = {}

  func close() {
    epoch += 1
    if let input { writer.async { try? input.close() } }
    input = nil
    if let process, process.isRunning { process.terminate() }
    process = nil
  }

  func open() {
    close()
    let id = epoch
    let child = Process()
    let stdin = Pipe()
    let stdout = Pipe()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    child.arguments = [
      "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=10", "-o",
      "ServerAliveCountMax=2", "ubuntu", "cd ~/project/AntAct-flash && exec bash worker.sh",
    ]
    child.standardInput = stdin
    child.standardOutput = stdout
    child.standardError = FileHandle.nullDevice
    do { try child.run() } catch {
      disconnected()
      return
    }
    process = child
    input = stdin.fileHandleForWriting
    let reader = stdout.fileHandleForReading
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      var buffer = Data()
      while true {
        let chunk = reader.availableData
        if chunk.isEmpty || buffer.count > 2_000_000 { break }
        buffer.append(chunk)
        while let end = buffer.firstIndex(of: 10) {
          let line = Data(buffer[..<end])
          buffer.removeSubrange(...end)
          guard let msg = (try? JSONSerialization.jsonObject(with: line)) as? Packet else {
            continue
          }
          DispatchQueue.main.async { [weak self] in
            guard let self, self.epoch == id else { return }
            self.receive(msg)
          }
        }
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.epoch == id else { return }
        self.close()
        self.disconnected()
      }
    }
  }

  func send(_ message: Packet) {
    guard let input, let data = try? JSONSerialization.data(withJSONObject: message) else { return }
    let id = epoch
    writer.async { [weak self] in
      do { try input.write(contentsOf: data + Data([10])) } catch {
        DispatchQueue.main.async { [weak self] in
          guard let self, self.epoch == id else { return }
          self.close()
          self.disconnected()
        }
      }
    }
  }
}

// An acknowledgement may arrive while a previous answer is still streaming.
// Only a revision, explicit stop or connection loss invalidates that stream.
struct Dialogue {
  var transcript = ""
  var status = "正在连接"
  var paused = false
  var active: Int?
  var floor = 0
  var seq = 0
  var waiting = Set<Int>()
  var busy: Bool { active != nil || !waiting.isEmpty }
  mutating func request(_ op: String, text: String = "", audio: Data = Data()) -> Packet {
    seq += 1
    if op == "pause" || op == "cancel" {
      floor = seq
      active = nil
      waiting.removeAll()
      paused = op == "pause"
      status = paused ? "已暂停" : "已取消"
    } else {
      waiting.insert(seq)
      status = audio.isEmpty ? "正在理解" : "正在复核"
    }
    var packet: Packet = ["op": op, "text": text, "seq": seq]
    if !audio.isEmpty { packet["audio"] = audio.base64EncodedString() }
    return packet
  }

  mutating func receive(_ msg: Packet) {
    guard let id = msg["seq"] as? Int, id >= floor else { return }
    if let error = msg["error"] as? String {
      waiting.remove(id)
      if id == active {
        active = nil
        paused = true
      }
      status = error
    } else if let kind = msg["kind"] as? String {
      waiting.remove(id)
      if kind == "hold" || kind == "play" {
        paused = kind == "hold"
        status = paused ? "朗读已暂停" : "继续朗读"
        return
      }
      if kind == "keep" || kind == "progress" {
        status = paused ? "已暂停" : (active == nil ? "可以继续说" : "正在回答")
        return
      }
      floor = id
      active = nil
      paused = msg["state"] as? String == "paused"
      if kind == "pause" || kind == "cancel" {
        status = paused ? "已暂停" : "已停止"
        return
      }
      active = id
      let question = kind == "resume" ? "继续" : (msg["text"] as? String ?? "")
      transcript += (transcript.isEmpty ? "" : "\n\n") + "你   " + question + "\n"
      status = "正在思考"
    } else if id == active {
      if let delta = msg["delta"] as? String {
        transcript += delta
        status = "正在回答"
      }
      if msg["done"] as? Bool == true {
        active = nil
        status = "可以继续说"
      }
    }
    if transcript.count > 12000 { transcript = String(transcript.suffix(10000)) }
  }
}
