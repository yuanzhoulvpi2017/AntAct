import Foundation

/// An idle peer must not delay the other peer, even between planning and proposal.
@main
struct TestAXTransport {
  @MainActor static func main() async throws {
    let a = AXTransport(.observer), b = AXTransport(.planner)
    let source = Pipe(), planner = Pipe()
    var observerEvents: [[String: Any]] = [], events: [[String: Any]] = []
    a.readEvents(from: source.fileHandleForReading) { observerEvents.append($0) }
    defer { a.close(); b.close() }

    func wait(_ condition: () -> Bool) async throws {
      for _ in 0..<200 {
        if condition() { return }
        if let error = events.last?["error"] as? String { print(error); exit(1) }
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      print("Timed out while the other pipe was idle")
      exit(1)
    }

    b.readEvents(from: planner.fileHandleForReading) { events.append($0) }
    try await Task.sleep(nanoseconds: 80_000_000)
    let writer = planner.fileHandleForWriting
    try writer.write(contentsOf: Data("{\"phase\":\"planning\"}\n".utf8))
    try await wait { events.count == 1 }
    let data = Data("{\"query\":\"B站\"}\n{\"id\":3}\n".utf8)
    let split = data.firstIndex(of: 0xe7)! + 1 // Split inside a UTF-8 character.
    try writer.write(contentsOf: data[..<split])
    try await Task.sleep(nanoseconds: 60_000_000)
    precondition(events.count == 1)
    try writer.write(contentsOf: data[split...])
    try await wait { events.count == 3 }
    precondition(events[1]["query"] as? String == "B站" && events[2]["id"] as? Int == 3)
    let mic = source.fileHandleForWriting
    try mic.write(contentsOf: Data("worker log\n{\"id\":2}\nANTACT {\"id\":3}\n".utf8))
    try await wait { observerEvents.count == 1 }
    precondition(observerEvents.first?["id"] as? Int == 3)
    try mic.close()
    try await wait { observerEvents.last?["offline"] as? Bool == true }
    try planner.fileHandleForWriting.close()
    try await wait { events.last?["offline"] as? Bool == true }
    print("PASS independent A/B streams")
  }
}
