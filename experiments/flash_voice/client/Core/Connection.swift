import Foundation
import OSLog

typealias Packet = [String: Any]

@MainActor private final class JSONPipe {
  private let writer = DispatchQueue(label: "antact.voice.send")
  private var process: Process?
  private var input: FileHandle?
  private var epoch = 0
  var receive: (Packet) -> Void = { _ in }
  var disconnected: () -> Void = {}

  var running: Bool { process?.isRunning == true }

  func close(graceful: Bool = false) {
    epoch += 1
    if let input { writer.async { try? input.close() } }
    input = nil
    if !graceful, let process, process.isRunning { process.terminate() }
    process = nil
  }

  func open(_ executable: URL, _ arguments: [String]) {
    close()
    let id = epoch
    let child = Process()
    let stdin = Pipe()
    let stdout = Pipe()
    child.executableURL = executable
    child.arguments = arguments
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

/// The agent pipe carries model events and tool receipts. Chrome is a separate, local
/// child process. Neither side gets an arbitrary executable or script parameter.
@MainActor final class Connection {
  #if LOCAL_AGENT
    static let local = true
  #else
    static let local = false
  #endif
  static var extensionDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      "Library/Application Support/AntAct/VoiceBridge/Extension")
  }

  static var extensionPrepared: Bool {
    guard
      FileManager.default.isReadableFile(
        atPath: extensionDirectory.appendingPathComponent("manifest.json").path)
    else { return false }
    #if LOCAL_AGENT
      let host = extensionDirectory.deletingLastPathComponent().appendingPathComponent("host")
      let interpreter = Bundle.main.resourceURL!.appendingPathComponent("python/bin/python3.12")
      guard let command = try? String(contentsOf: host, encoding: .utf8),
        command.contains(interpreter.path)
      else { return false }
    #endif
    return true
  }

  var agentOptions = AgentOptions()
  private var supportsSettings = false
  private var supportsVision = true
  var sharedChrome = false {
    didSet {
      if sharedChrome != oldValue {
        abort()
        chrome.close(graceful: true)
        if agent.running { announceTools() }
      }
    }
  }
  private let agent = JSONPipe()
  private let chrome = JSONPipe()
  private var active: Int?
  private var floor = 0
  private var pending: Int?
  private var pendingVisual = false
  var allowedDesktopBundle: String?
  var allowedDesktopRegion: [Int]?
  var desktopStep: ((String, Packet, Packet) -> Void)?
  private var desktop = Desktop()
  private var desktopTask: Task<Void, Never>?
  private let desktopLog = Logger(subsystem: "com.antact.voice.local", category: "Desktop")
  private var decision: CheckedContinuation<Bool, Never>?
  private var desktopFloor = 0
  private var awaitingApproval = false
  private let driver: URL
  private let python: URL
  var receive: (Packet) -> Void = { _ in }
  var disconnected: () -> Void = {}

  init(fixture: Bool = false) {
    #if LOCAL_AGENT
      let resources = Bundle.main.resourceURL!
      python = resources.appendingPathComponent("python/bin/python3.12")
      driver = resources.appendingPathComponent("voice/browser/driver.py")
    #else
      let root = Bundle.main.bundleURL.deletingLastPathComponent()
      let bin = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        .deletingLastPathComponent()
      let folder = Bundle.main.bundleURL.pathExtension == "app" ? root : bin
      python = folder.appendingPathComponent("browser/bin/python")
      driver =
        fixture
        ? folder.appendingPathComponent("fixture.py")
        : (Bundle.main.resourceURL ?? folder).appendingPathComponent("driver.py")
    #endif
    agent.receive = { [weak self] in self?.serverEvent($0) }
    agent.disconnected = { [weak self] in
      self?.close()
      self?.disconnected()
    }
    chrome.receive = { [weak self] in self?.browserEvent($0) }
    chrome.disconnected = { [weak self] in
      guard let self, let seq = self.active, let id = self.pending else { return }
      self.browserEvent([
        "seq": seq, "id": id, "op": "tool_result",
        "result": ["ok": false, "error": "Mac 浏览器进程已退出"],
      ])
    }
  }

  var browserPrepared: Bool {
    FileManager.default.isExecutableFile(atPath: python.path)
      && FileManager.default.isReadableFile(atPath: driver.path)
  }

  func prepareExtension() async throws {
    let task = Process()
    task.executableURL = python
    let script = driver.deletingLastPathComponent().appendingPathComponent("install.py")
    task.arguments = ["-I", "-B", "-u", script.path] + (agentOptions.visualClick ? ["--visual"] : [])
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      task.terminationHandler = { process in
        if process.terminationStatus == 0 {
          continuation.resume()
        } else {
          continuation.resume(throwing: CocoaError(.fileWriteUnknown))
        }
      }
      do { try task.run() } catch { continuation.resume(throwing: error) }
    }
  }

  func open(keys: [ModelProvider: String] = [:], routes: ModelRoutes = ModelRoutes()) {
    close()
    supportsSettings = false
    supportsVision = routes.observer != nil
    floor = 0
    desktopFloor = 0
    #if LOCAL_AGENT
      guard let config = routes.configuration(keys: keys) else {
        disconnected()
        return
      }
      let script = Bundle.main.resourceURL!.appendingPathComponent("voice/backend.py")
      agent.open(python, ["-I", "-B", "-u", script.path, "--local"])
      // Only the private agent stdin pipe receives credentials. Never pass them to Chrome.
      agent.send(config)
    #else
      agent.open(
        URL(fileURLWithPath: "/usr/bin/ssh"),
        [
          "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=10",
          "-o",
          "ServerAliveCountMax=2", "ubuntu", "cd ~/project/AntAct-flash && exec bash worker.sh",
        ])
    #endif
    announceTools()
  }

  private func announceTools() {
    agent.send(["op": "hello", "browser": browserPrepared, "sharedChrome": sharedChrome, "desktop": supportsVision])
  }

  private func abort() {
    if desktopTask != nil {
      desktopTask?.cancel()
      desktopTask = nil
      decision?.resume(returning: false)
      decision = nil
    } else if let seq = active, let id = pending {
      chrome.send(["seq": seq, "id": id, "op": "abort"])
    }
    desktop = Desktop()
    pending = nil
    pendingVisual = false
    awaitingApproval = false
  }

  func close() {
    abort()
    active = nil
    chrome.close(graceful: true)
    agent.close()
  }

  func send(_ msg: Packet) {
    var msg = msg
    // Stop locally on a finalized interjection, before the model or SSH can respond.
    if let op = msg["op"] as? String, ["say", "resume"].contains(op), let seq = msg["seq"] as? Int {
      msg["enabledTools"] = agentOptions.names
      msg["visualClick"] = supportsVision && agentOptions.canLocateWebTarget
      if agent.running && !supportsSettings && agentOptions.enabled != Set(AgentTool.allCases) {
        receive(["seq": seq, "error": "当前助手还不支持工具设置，请更新后端后重新连接。"])
        return
      }
      desktopFloor = seq
      if desktopTask != nil || pendingVisual { abort() }
    }
    if let op = msg["op"] as? String, op == "pause" || op == "cancel", let seq = msg["seq"] as? Int
    {
      floor = seq
      abort()
      active = nil
    }
    agent.send(msg)
  }

  func decide(_ id: Int, allow: Bool) {
    guard let seq = active, id == pending, awaitingApproval else { return }
    awaitingApproval = false
    if let decision {
      self.decision = nil
      decision.resume(returning: allow)
      return
    }
    chrome.send(["op": "decision", "seq": seq, "id": id, "allow": allow])
  }

  private func approveDesktop(_ prompt: String, seq: Int, id: Int) async -> Bool {
    guard !Task.isCancelled, seq == active, pending == id else { return false }
    let timeout = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(38)) } catch { return }
      self?.decide(id, allow: false)
    }
    defer { timeout.cancel() }
    return await withCheckedContinuation { continuation in
      decision = continuation
      awaitingApproval = true
      receive(["seq": seq, "approval": prompt, "id": id])
    }
  }

  private func runDesktop(_ call: Packet, seq: Int, id: Int) {
    let name = call["name"] as? String ?? ""
    if name == "start" {
      desktop = Desktop()
      desktop.allowedBundle = allowedDesktopBundle
      desktop.allowedRegion = allowedDesktopRegion
    }
    if name == "draw" {
      desktop.drawingProgress = { [weak self] sent, total in
        guard let self, self.active == seq, self.pending == id, !Task.isCancelled else { return }
        let progress = sent < total ? "已发送 \(sent)/\(total) 笔" : "正在核对笔迹"
        self.receive(["seq": seq, "tool": "桌面助手 · " + progress])
      }
    }
    desktopTask = Task { [weak self, desktop] in
      let result: Packet
      do {
        result = try await desktop.run(name, args: call["args"] as? Packet ?? [:]) { prompt in
          await self?.approveDesktop(prompt, seq: seq, id: id) ?? false
        }
      } catch {
        result = ["ok": false, "stopped": true, "error": error.localizedDescription]
      }
      guard let self, !Task.isCancelled, self.active == seq, self.pending == id else { return }
      self.desktopTask = nil
      // Log only a fixed vocabulary and counters. No user text, window
      // names, screenshots, raw errors, coordinates or tool arguments.
      let action = ["start","read","click","zoom","focus","draw","type","return","scroll","move","drag_window"].contains(name) ? name : "unknown"
      let status = Desktop.diagnostic(result)
      let frame = result["frame"] as? Int ?? 0
      let sent = result["drawn"] as? Int ?? 0
      let matched = result["matchedStrokes"] as? Int ?? 0
      self.desktopLog.notice("action=\(action, privacy: .public) frame=\(frame) status=\(status, privacy: .public) sent=\(sent) matched=\(matched)")
      self.desktopStep?(action, call["args"] as? Packet ?? [:], result)
      if result["ok"] as? Bool != true { self.desktop = Desktop() }
      self.finish(result, seq: seq, id: id, showError: true)
    }
  }

  private func serverEvent(_ msg: Packet) {
    if msg["ready"] as? Bool == true {
      supportsSettings = msg["agentSettings"] as? Int == 1
      if msg.keys.contains("visionModel") {
        supportsVision = msg["visionModel"] is String
      } else if let provider = msg["provider"] as? String, let model = msg["model"] as? String,
        let choice = ModelChoice.lookup(provider: provider, model: model) {
        supportsVision = choice.model.vision
      }
    }
    guard let seq = msg["seq"] as? Int else {
      receive(msg)
      return
    }
    guard seq >= floor else { return }
    if let kind = msg["kind"] as? String,
      ["message", "resume", "pause", "cancel", "hold", "play", "silent"].contains(kind)
    {
      abort()
      floor = seq
      active = ["message", "resume"].contains(kind) ? seq : nil
    }
    if let call = msg["desktop"] as? Packet, let id = call["id"] as? Int {
      guard seq == active, seq >= desktopFloor, pending == nil else { return }
      guard supportsVision, agentOptions.enabled.contains(.computer) else {
        rejectDisabled(seq: seq, id: id)
        return
      }
      pending = id
      receive(["seq": seq, "tool": msg["tool"] as? String ?? "桌面助手"])
      runDesktop(call, seq: seq, id: id)
      return
    }
    if let call = msg["browser"] as? Packet, let id = call["id"] as? Int {
      guard seq == active, pending == nil else { return }
      let visual = ["visual_view", "visual_click", "visual_scroll"].contains(call["name"] as? String ?? "")
      guard agentOptions.permitsBrowser(call), !visual || (supportsVision && seq >= desktopFloor) else {
        rejectDisabled(seq: seq, id: id)
        return
      }
      pending = id
      pendingVisual = visual
      receive(["seq": seq, "tool": msg["tool"] as? String ?? "浏览网页"])
      if !chrome.running {
        chrome.open(python, ["-I", "-B", "-u", driver.path] + (sharedChrome ? ["--shared"] : []))
      }
      guard pending == id else { return }
      chrome.send([
        "op": "run", "seq": seq, "id": id, "name": call["name"] as? String ?? "",
        "args": call["args"] as? Packet ?? [:],
      ])
      return
    }
    if let id = msg["abort"] as? Int {
      if seq == active && id == pending {
        abort()
        receive(["seq": seq, "toolFinished": true])
      }
      return
    }
    if seq == active && (msg["done"] != nil || msg["error"] != nil) {
      abort()
      active = nil
    }
    receive(msg)
  }

  private func rejectDisabled(seq: Int, id: Int) {
    let result: Packet = ["ok": false, "stopped": true, "error": "此工具已在 AntAct 设置中关闭。"]
    agent.send(["op": "tool_result", "seq": seq, "id": id, "result": result])
    receive(["seq": seq, "toolFinished": true, "ok": false])
  }

  private func browserEvent(_ msg: Packet) {
    guard desktopTask == nil, let seq = msg["seq"] as? Int, let id = msg["id"] as? Int, seq == active, id == pending
    else { return }
    if let prompt = msg["approval"] as? String {
      awaitingApproval = true
      receive(["seq": seq, "approval": prompt, "id": id])
    } else if let result = msg["result"] as? Packet {
      finish(result, seq: seq, id: id, showError: sharedChrome)
    }
  }

  private func finish(_ result: Packet, seq: Int, id: Int, showError: Bool) {
    pending = nil
    pendingVisual = false
    awaitingApproval = false
    if showError, result["unclicked"] as? Bool != true, let error = result["error"] as? String, result["ok"] as? Bool == false {
      receive(["seq": seq, "notice": error])
    }
    receive(["seq": seq, "toolFinished": true, "ok": result["ok"] as? Bool ?? false])
    agent.send(["op": "tool_result", "seq": seq, "id": id, "result": result])
  }
}
