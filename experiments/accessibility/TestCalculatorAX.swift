import Foundation

// No applications or Accessibility permissions required.
@main
struct CalculatorAXTest {
  @MainActor static func main() async throws {
    let calculator = CalculatorAX()
    for command in ["89*78=", "7*8=", "0+0=", "9999*9999=", "1-2=", "84/7=", "0/1="] {
      let preview = try await calculator.run(command, preview: true)
      precondition(preview == command)
    }
    for command in [
      "", "7", "7*", "7*8", "7*8=56", "7*8=\n", "7*8=\n1+2=", "7*8=;OPEN", "7*8==",
      "1+2*3=", "-7+8=", "01+2=", "89×78=", "89 * 78=", "８９*７８=", "12345*1=",
      "3/2=", "1/0=", "0/0=", "1.5*2=", "AC", "CLEAR_HISTORY",
    ] {
      let response = try? await calculator.run(command, preview: true)
      precondition(response == nil, command)
    }
    // No active session. Even valid commands cannot trigger AXPress.
    let rejected = try? await calculator.run("89*78=", preview: false)
    precondition(rejected == nil)
    precondition(CalculatorAX.normalized("89 × 78") == "89*78")
    precondition(CalculatorAX.normalized("6,942") == "6942")
    precondition(CalculatorAX.normalized("1\u{202f}024 ÷ 2") == "1024/2")
    precondition(CalculatorAX.normalized("−999") == "-999")
    print("PASS: strict calculator syntax, preview, no-session rejection and AX display normalization")
  }
}
