import AppKit
import ApplicationServices

/// Calculator-only actions. The model never supplies a PID, AX role, action or command line.
@MainActor
final class CalculatorAX {
  private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }

  var shouldStop: () -> Bool = { false }
  private let bundle = "com.apple.calculator"
  private var session: (app: NSRunningApplication, root: AXUIElement, window: AXUIElement)?
  private let symbols = Array("0123456789+-*/=").map(String.init)
  private let labels = [
    "加": "+", "plus": "+", "add": "+",
    "减": "-", "minus": "-", "subtract": "-", "−": "-",
    "乘": "*", "multiply": "*", "times": "*", "×": "*",
    "除": "/", "divide": "/", "divided by": "/", "÷": "/",
    "等于": "=", "equals": "=", "equal": "=",
    "全部清除": "AC", "all clear": "AC", "ac": "AC",
    "清除": "C", "clear": "C", "c": "C",
  ]

  private func attr(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
    return value
  }

  private func currentWindow(_ root: AXUIElement) -> AXUIElement? {
    guard attr(root, kAXFrontmostAttribute) as? Bool == true else { return nil }
    if let window = attr(root, kAXFocusedWindowAttribute),
      CFGetTypeID(window) == AXUIElementGetTypeID()
    { return (window as! AXUIElement) }
    guard let windows = attr(root, kAXWindowsAttribute) as? [AXUIElement],
      windows.count == 1 else { return nil }
    return windows[0]
  }

  private func checkFocus() throws {
    guard !shouldStop(), let session, !session.app.isTerminated,
      session.app.bundleIdentifier == bundle, currentWindow(session.root) == session.window
    else { throw Failure("计算器窗口或焦点已变化，已停止") }
  }

  func open() async throws {
    session = nil
    guard !shouldStop() else { throw Failure("已停止") }
    guard AXIsProcessTrusted() else { throw Failure("请先授予辅助功能权限") }
    let launch = Process()
    launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    launch.arguments = ["-b", bundle]
    try launch.run()
    for _ in 0..<60 {
      try await Task.sleep(nanoseconds: 50_000_000)
      guard !shouldStop() else { throw Failure("已停止") }
      guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first
      else { continue }
      let root = AXUIElementCreateApplication(app.processIdentifier)
      AXUIElementSetMessagingTimeout(root, 0.25)
      guard let window = currentWindow(root) else { continue }
      session = (app, root, window)
      if (try? available().contains("=")) == true { return }
    }
    session = nil
    throw Failure("未找到前台计算器的标准按键")
  }

  private struct Snapshot {
    var buttons: [String: [AXUIElement]] = [:]
    var display: [String] = []
  }

  private func snapshot() throws -> Snapshot {
    try checkFocus()
    guard let session else { throw Failure("请先打开计算器") }
    var result = Snapshot()
    var nodes = [session.window]
    var index = 0
    while index < nodes.count {
      guard nodes.count <= 160 else { throw Failure("计算器界面过于复杂，请切回基本模式并关闭边栏") }
      let node = nodes[index]
      index += 1
      nodes.append(contentsOf: attr(node, kAXChildrenAttribute) as? [AXUIElement] ?? [])
      let role = attr(node, kAXRoleAttribute) as? String
      if role == kAXStaticTextRole {
        if let value = attr(node, kAXValueAttribute) as? String
          ?? attr(node, kAXDescriptionAttribute) as? String
          ?? attr(node, kAXTitleAttribute) as? String
        { result.display.append(Self.normalized(value)) }
        continue
      }
      guard role == kAXButtonRole, attr(node, kAXEnabledAttribute) as? Bool == true,
        let label = attr(node, kAXDescriptionAttribute) as? String
          ?? attr(node, kAXTitleAttribute) as? String
      else { continue }
      let key = labels[label.lowercased()] ?? label
      var actions: CFArray?
      guard symbols.contains(key) || key == "AC" || key == "C",
        AXUIElementCopyActionNames(node, &actions) == .success,
        (actions as? [String])?.contains(kAXPressAction) == true else { continue }
      result.buttons[key, default: []].append(node)
    }
    return result
  }

  func available() throws -> [String] {
    let buttons = try snapshot().buttons
    return symbols.filter { buttons[$0]?.count == 1 }
  }

  private func press(_ key: String) async throws {
    guard let matches = try snapshot().buttons[key], matches.count == 1 else {
      throw Failure("计算器按键缺失或不唯一：" + key)
    }
    try checkFocus()
    guard AXUIElementPerformAction(matches[0], kAXPressAction as CFString) == .success
    else { throw Failure("计算器操作失败：" + key) }
    try await Task.sleep(nanoseconds: 90_000_000)
  }

  static func normalized(_ value: String) -> String {
    value.filter { !$0.isWhitespace && $0 != "," }
      .replacingOccurrences(of: "×", with: "*")
      .replacingOccurrences(of: "÷", with: "/")
      .replacingOccurrences(of: "−", with: "-")
  }

  private static func expected(_ expression: String) throws -> Int {
    guard expression.utf8.count <= 10,
      expression.range(of: #"\A(0|[1-9][0-9]{0,3})[-+*/](0|[1-9][0-9]{0,3})=\z"#,
                       options: .regularExpression) != nil,
      let op = expression.firstIndex(where: { "+-*/".contains($0) }),
      let lhs = Int(expression[..<op]), let rhs = Int(expression[expression.index(after: op)...].dropLast())
    else { throw Failure("只支持两个 0 到 9999 的整数，格式如 89*78=") }
    switch expression[op] {
    case "+": return lhs + rhs
    case "-": return lhs - rhs
    case "*": return lhs * rhs
    case "/" where rhs != 0 && lhs % rhs == 0: return lhs / rhs
    default: throw Failure("只支持非零除数且能整除的除法")
    }
  }

  func run(_ expression: String, preview: Bool) async throws -> String {
    let expected = String(try Self.expected(expression))
    if preview { return expression }
    let initial = try snapshot()
    let keys = expression.map(String.init)
    guard keys.allSatisfy({ initial.buttons[$0]?.count == 1 }) else {
      throw Failure("计算器缺少所需按键")
    }
    if initial.display != ["0"] {
      try await press(initial.buttons["AC"] != nil ? "AC" : "C")
      if try snapshot().display != ["0"] { try await press("AC") }
      guard try snapshot().display == ["0"] else { throw Failure("无法重置当前算式") }
    }
    for key in keys { try await press(key) }
    // Verify both the expression and the displayed result. Never substitute the local answer.
    let formula = String(expression.dropLast())
    for _ in 0..<12 {
      let display = try snapshot().display
      if display.count == 2, display[0] == formula || display[0] == expression, display[1] == expected {
        return display[1]
      }
      try await Task.sleep(nanoseconds: 50_000_000)
    }
    throw Failure("计算器实际显示与预期不符，请核对")
  }
}
