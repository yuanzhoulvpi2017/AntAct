import AppKit

/// Text-only integration driver for the real client/backend connection. The
/// target is fixed by the test operator, never by the model's classification.
@main @MainActor struct LiveDesktop {
  static func main() async throws {
    _ = NSApplication.shared
    signal(SIGPIPE, SIG_IGN)
    setbuf(stdout, nil)
    let args = CommandLine.arguments
    guard args.count == 3, let text = readLine(), !text.isEmpty else { exit(2) }
    guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else {
      print("Desktop permissions unavailable")
      exit(2)
    }
    let output = URL(fileURLWithPath: args[2], isDirectory: true)
    let file = output.appendingPathComponent("steps.jsonl")
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    try Data().write(to: file, options: .withoutOverwriting)
    let trace = try FileHandle(forWritingTo: file)
    defer { try? trace.close() }
    let start = ProcessInfo.processInfo.systemUptime
    var failed = false, done = false
    var count = 0
    func log(_ values: Packet) {
      var record = values
      record["ms"] = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
      guard var data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
      data.append(10)
      try? trace.write(contentsOf: data)
      print(String(decoding: data, as: UTF8.self), terminator: "")
    }
    let c = Connection()
    c.agentOptions.selection = [.computer]
    c.allowedDesktopBundle = args[1]
    if let region = ProcessInfo.processInfo.environment["ANTACT_PROBE_REGION"] {
      let fields = region.components(separatedBy: ",")
      let edges = fields.compactMap { Int($0) }
      guard fields.count == 4, edges.count == 4 else { exit(2) }
      c.allowedDesktopRegion = edges
    }
    c.desktopStep = { name, input, result in
      count += 1
      let fields = ["frame","x","y","left","top","right","bottom","factor","lines","dx","dy"]
      let meta = ["frame","width","height","zoom","popup","canDismiss","focusedRegion","unchanged","drawn","matchedStrokes","ink","executed","movedX","movedY"]
      let status = Desktop.diagnostic(result)
      var args = input.filter { fields.contains($0.key) && $0.value is NSNumber }
      var facts = result.filter { meta.contains($0.key) && $0.value is NSNumber }
      if let effect = input["effect"] as? String,
        ["ordinary", "file_change", "send_message", "send_email"].contains(effect) {
        args["effect"] = effect
      }
      if let edges = input["edges"] as? [Int] { args["edges"] = edges }
      if let route = input["route"] as? [[Int]] { args["route"] = route }
      if let paths = input["paths"] as? [[[Int]]] { args["pathCount"] = paths.count }
      for key in ["viewport", "windowSpace", "focusPixel", "titleGap"] {
        if let value = result[key] as? [Int] { facts[key] = value }
      }
      log(["action": name, "input": args, "output": facts, "status": status])
      if count >= 96 { failed = true; done = true }
      if result["ok"] as? Bool != true || result["ink"] as? Bool == false { failed = true }
      // Optional local inspection only. The trace never contains pixels.
      if let path = ProcessInfo.processInfo.environment["ANTACT_PROBE_SNAPSHOT"],
         let jpeg = result["jpeg"] as? String, let data = Data(base64Encoded: jpeg) {
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
      }
    }
    c.disconnected = { failed = true; done = true }
    c.receive = { msg in
      if msg["ready"] as? Bool == true {
        log(["event":"ready", "model":msg["model"] as? String ?? ""])
        c.send(["op":"say","seq":1,"text":text])
      }
      if let id = msg["id"] as? Int, msg["approval"] != nil {
        log(["event":"needs-approval"])
        DispatchQueue.main.async { c.decide(id,allow:false) }
      }
      if let delta = msg["delta"] as? String { print(delta, terminator:"") }
      if let error = msg["error"] as? String { print(error); failed = true; done = true }
      if let notice = msg["notice"] as? String { print(notice) }
      if msg["done"] != nil { done = true }
    }
    guard let key = try AgentKey.load(.deepseek) else { print("Missing configured model"); exit(3) }
    c.open(keys: [.deepseek:key], routes: ModelRoutes())
    for _ in 0..<1800 {
      if done { break }
      try await Task.sleep(for:.milliseconds(100))
    }
    c.close()
    print()
    log(["event":"end","count":count,"finished":done,"transportOrInkFailure":failed])
    if failed || !done || count == 0 { exit(1) }
  }
}
