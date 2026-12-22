import AppKit

/// Local checks by default. --execute additionally asks the SSH planner to open VS Code.
/// Only the application identity is returned in this test, never window or project contents.
@main
struct TestAppLaunch {
  @MainActor static func main() async throws {
    let apps = await Task.detached { InstalledApp.discover() }.value
    let expected = "com.microsoft.VSCode"
    let phrase = "打开VS code."
    let catalog = AXCatalog()
    _ = try catalog.capture(inventory: apps)
    catalog.userText = phrase
    for name in ["VS code", "vscode", "Visual Studio Code"] {
      let found = InstalledApp.matches(name, in: apps)
      guard found.count == 1, found[0].bundle == expected else {
        print("Expected one installed Visual Studio Code for", name)
        exit(1)
      }
      print(name, try catalog.describe(.open(name)))
      precondition(catalog.canAutoPerform(.open(name)))
    }
    guard CommandLine.arguments.contains("--execute") else { return }

    let pipe = AXTransport(.planner)
    var ready = false, opened = false
    var calls = [[String: Any]](), final: String?
    try pipe.start { event in
      if event["protocol"] as? Int == 3 { ready = true }
      if event["tool"] != nil { calls.append(event) }
      if let rows = event["tasks"] as? [[String:Any]], let state = rows.last?["state"] as? String,
         ["failed", "wait", "interrupted", "completed"].contains(state) { final = state }
      if event["offline"] != nil || event["error"] != nil { final = "offline" }
    }
    defer { pipe.close() }
    var sent = false
    for _ in 0..<1200 {
      if final != nil { break }
      if ready && !sent {
        try pipe.send(["id":1, "intent":"NEW", "text":phrase])
        sent = true
      }
      if !calls.isEmpty {
        let req = calls.removeFirst()
        guard let tool = req["tool"] as? String, let args = req["args"] as? [String:Any],
              let call = req["call"] as? Int else { exit(1) }
        var reply: [String:Any] = ["receipt":"result", "id":1, "call":call, "ok":true]
        if tool == "ax_snapshot" {
          let front = NSWorkspace.shared.frontmostApplication
          reply["data"] = ["app": front?.bundleIdentifier == expected ? "Visual Studio Code" : "", "controls":[]] as [String: Any]
        } else {
          let plan = try AXCatalog.decode(tool, args)
          guard case .open(let name) = plan, !opened,
                InstalledApp.matches(name, in: apps).map(\.bundle) == [expected] else { exit(1) }
          _ = try catalog.capture(inventory: apps)
          print("B", name, try catalog.describe(plan))
          guard catalog.canAutoPerform(plan) else { exit(1) }
          let detail = try await catalog.perform(plan)
          guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == expected else { exit(1) }
          print(detail, expected)
          reply["detail"] = detail
          opened = true
        }
        try pipe.send(reply)
      }
      try await Task.sleep(nanoseconds: 50_000_000)
    }
    guard opened, final == "completed" else { print("Failed", final ?? "timeout"); exit(1) }
    print("PASS AgentScope open_app and foreground bundle")
  }
}
