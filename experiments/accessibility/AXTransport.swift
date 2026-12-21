import Foundation

/// Two independent SSH streams. No media goes through the planner's pipe.
@MainActor
final class AXTransport {
  enum Peer: String {
    case observer = "A", planner = "B"

    var command: String {
      switch self {
      case .observer: return "bash experiments/screen_caption/worker.sh --observer"
      case .planner: return "bash experiments/accessibility/agent_b/run.sh"
      }
    }
  }

  let peer: Peer
  private let child = Process(), input = Pipe(), output = Pipe()
  private let writer = DispatchQueue(label: "dev.antact.ax.stdin")
  private var closed = false

  init(_ peer: Peer) { self.peer = peer }

  func start(_ receive: @escaping ([String: Any]) -> Void) throws {
    child.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    child.arguments = ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
      "-o", "ServerAliveInterval=10", "ubuntu", "cd ~/project/AntAct && exec " + peer.command]
    child.standardInput = input
    child.standardOutput = output
    child.standardError = FileHandle.nullDevice
    try child.run()
    Task {
      do {
        for try await line in output.fileHandleForReading.bytes.lines {
          if closed { return }
          let prefix = peer == .observer ? "ANTACT " : ""
          guard line.hasPrefix(prefix),
            let obj = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(prefix.count).utf8))
              as? [String: Any] else { continue }
          receive(obj)
        }
      } catch {}
      if !closed { receive(["offline": true]) }
    }
  }

  func send(_ message: [String: Any]) throws {
    guard !closed, child.isRunning else { throw CocoaError(.fileWriteUnknown) }
    var bytes = try JSONSerialization.data(withJSONObject: message, options: .withoutEscapingSlashes)
    bytes.append(10)
    let handle = input.fileHandleForWriting
    writer.async { [bytes] in
      do { try handle.write(contentsOf: bytes) }
      catch { try? handle.close() }
    }
  }

  func close() {
    closed = true
    try? input.fileHandleForWriting.close()
  }
}
