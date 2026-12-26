import Foundation

/// Stable AgentScope function names. Only optional actions are editable here.
/// Pause, cancel, quiet listening and speech playback always stay available.
enum AgentTool: String, CaseIterable, Identifiable, Codable {
  case calculate
  case time = "current_time"
  case open = "browser_open"
  case read = "browser_read"
  case click = "browser_click"
  case fill = "browser_fill"
  case press = "browser_press"
  case scroll = "browser_scroll"
  case history = "browser_history"
  case tabs = "browser_tabs"
  case computer

  var id: String { rawValue }
  static let browser = allCases.filter { $0.rawValue.hasPrefix("browser_") }
}

struct AgentOptions: Codable, Equatable {
  var chatOnly = false
  var browserEnabled = true
  // Older policies omit this field. Sending webpage images requires opt-in.
  private var webImages: Bool?
  var visualClick: Bool {
    get { webImages == true }
    set { webImages = newValue }
  }
  var selection = Set(AgentTool.allCases)
  private static let key = "agentOptions.v1"

  static func load(from defaults: UserDefaults?) -> Self {
    guard let data = defaults?.data(forKey: key) else { return Self() }
    // An unreadable saved policy must never unexpectedly restore all tools.
    return (try? JSONDecoder().decode(Self.self, from: data)) ?? Self(chatOnly: true)
  }

  func save(to defaults: UserDefaults?) {
    if let data = try? JSONEncoder().encode(self) { defaults?.set(data, forKey: Self.key) }
  }

  var enabled: Set<AgentTool> {
    if chatOnly { return [] }
    return browserEnabled ? selection : selection.subtracting(AgentTool.browser)
  }

  var names: [String] { enabled.map(\.rawValue).sorted() }

  var canLocateWebTarget: Bool {
    visualClick && enabled.isSuperset(of: [.read, .click, .computer])
  }

  func permitsBrowser(_ call: Packet) -> Bool {
    guard let name = call["name"] as? String else { return false }
    if name == "visual_view" || name == "visual_click" { return canLocateWebTarget }
    if name == "visual_scroll" { return canLocateWebTarget && enabled.contains(.scroll) }
    guard let tool = AgentTool(rawValue: "browser_" + name),
      enabled.contains(tool)
    else { return false }
    if tool == .fill, let args = call["args"] as? Packet, args["enter"] as? Bool == true {
      return enabled.contains(.press)
    }
    return true
  }
}
