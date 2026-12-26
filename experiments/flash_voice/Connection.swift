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
