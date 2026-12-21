import Foundation

/// Consume the actual stdout of the synthetic voice test. Never dispatch any
/// other command, even when an unexpected result is syntactically valid.
@main
struct TestVoiceCommand {
  @MainActor static func main() async throws {
    let expected = ["CALC 89*78=", "OPEN", "CALC 89*78=", "CALC 7*8=", "WAIT", "WAIT",
                    "CALC 12+34=", "CALC 89*78="]
    let calculator = CalculatorAX()
    var delta = ""
    var commands: [CalculatorCommand?] = []
    while let row = readLine() {
      guard row.hasPrefix("ANTACT ") else { continue }
      let event = try JSONSerialization.jsonObject(with: Data(row.dropFirst(7).utf8)) as! [String: Any]
      let seq = commands.count + 1
      if let token = event["delta"] as? String {
        precondition(event["seq"] as? Int == seq)
        delta += token
      }
      guard let done = event["done"] as? Int else { continue }
      print("request", done, delta, event["ms"] ?? "?", "ms")
      guard done == seq, seq <= expected.count, expected[seq - 1] == delta,
        event["command"] as? String == delta else { exit(1) }
      let cmd = CalculatorCommand(event: event, delta: delta, request: seq)
      precondition((cmd == nil) == (delta == "WAIT"))
      precondition(CalculatorCommand(event: event, delta: delta, request: seq + 1) == nil)
      precondition(CalculatorCommand(event: event, delta: delta + "!", request: seq) == nil)
      _ = try await cmd?.perform(on: calculator, execute: false)
      commands.append(cmd)
      delta = ""
    }
    guard commands.count == expected.count, delta.isEmpty, let first = commands[0] else { exit(1) }
    if CommandLine.arguments.contains("--execute") {
      do {
        let actual = try await first.perform(on: calculator, execute: true)
        print("AX readback:", actual)
        guard actual == "89*78=6942" else { exit(1) }
      } catch {
        print(error.localizedDescription)
        exit(1)
      }
    }
    print("PASS")
  }
}
