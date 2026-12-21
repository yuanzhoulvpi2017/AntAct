import Foundation

// Only a complete, matching reply can reach the local Calculator adapter.
// The worker cannot specify a bundle ID, executable, AX object or OS action.
struct CalculatorCommand {
  private let expression: String?

  init?(event: [String: Any], delta: String, request: Int) {
    guard event["done"] as? Int == request, let action = event["command"] as? String,
      action == delta, event["skipped"] == nil else { return nil }
    if action == "OPEN" { expression = nil }
    else if action.hasPrefix("CALC ") { expression = String(action.dropFirst(5)) }
    else { return nil }
  }

  @MainActor func perform(on calculator: CalculatorAX, execute: Bool) async throws -> String {
    if let expression { _ = try await calculator.run(expression, preview: true) }
    if !execute { return "预览 · 打开计算器" + (expression.map { " → " + $0 } ?? "") }
    try await calculator.open()
    guard let expression else { return "已打开计算器，请说算式" }
    let result = try await calculator.run(expression, preview: false)
    return expression + result
  }
}
