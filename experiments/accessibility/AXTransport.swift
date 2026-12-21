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
  private let reader = DispatchQueue(label: "dev.antact.ax.stdout")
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
    readEvents(from: output.fileHandleForReading, receive)
  }

  // FileHandle.bytes can serialize blocking pipe reads across handles on macOS.
  // Give each peer its own reader. Only complete lines may reach the UI.
  func readEvents(from handle: FileHandle, _ receive: @escaping @MainActor ([String: Any]) -> Void) {
    let prefix = Data((peer == .observer ? "ANTACT " : "").utf8)
    reader.async { [weak self] in
      var pending = Data()
      var buffer = [UInt8](repeating: 0, count: 16_384)
      let fd = handle.fileDescriptor
      while true {
        let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { break }
        pending.append(contentsOf: buffer.prefix(count))
        while let end = pending.firstIndex(of: 10) {
          let line = pending[..<end]
          pending.removeSubrange(...end)
          guard line.starts(with: prefix),
            let obj = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(prefix.count)))
              as? [String: Any] else { continue }
          DispatchQueue.main.async { [weak self] in
            if self?.closed == false { receive(obj) }
          }
        }
        if pending.count > 2_500_000 { break }
      }
      DispatchQueue.main.async { [weak self] in
        if self?.closed == false { receive(["offline": true]) }
      }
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
