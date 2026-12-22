import AppKit
import ApplicationServices

/// One proposal belongs to one capture. The caller checks canAutoPerform() after
/// describe() and obtains confirmation for everything outside the local policy.
@MainActor
final class AXCatalog {
  var shouldStop: () -> Bool = { false }
  var onPressed: (String) -> Void = { _ in }
  var userText = "" { didSet { if userText != oldValue { proposed = nil; revision += 1 } } }
  private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }

  private struct App {
    let url: URL
    let bundle: String
  }
  private struct Window {
    let app: NSRunningApplication
    let root: AXUIElement
    let window: AXUIElement
  }
  struct Control: Equatable {
    let role: String, subrole: String, label: String
    let actions: [String]
    let sensitive: Bool
  }
  private struct Element {
    let node: AXUIElement
    let info: Control
  }
  enum Plan: Equatable {
    case open(String)
    case press([String])
    case setValue(String, String)
    case select(String)
    case confirm(String)
  }
  private(set) var processID: pid_t?
  private var target: Window?
  private var origin: NSRunningApplication?
  private var apps: [String: App] = [:]
  private var elements: [String: Element] = [:]
  private var revision = 0
  private var proposed: Plan?
  private var automatic = false
  private static var serial = 0

  // Avoid ambiguous names, action delimiters, filenames, URLs and control characters.
  static func validName(_ name: String) -> Bool {
    !name.isEmpty && name.count <= 40
      && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
      && !name.unicodeScalars.contains {
        CharacterSet.controlCharacters.contains($0)
          || CharacterSet.newlines.contains($0)
          || CharacterSet(charactersIn: "|/\\.:@<>?#=％%").contains($0)
      }
  }

  // Only decode structured tool arguments. User language never enters this parser.
  static func decode(_ tool: String, _ args: [String: Any]) throws -> Plan {
    switch tool {
    case "open_app":
      if let name = args["name"] as? String, validName(name) { return .open(name) }
    case "ax_press":
      if let buttons = args["buttons"] as? [String], (1...12).contains(buttons.count),
         buttons.allSatisfy(validName) { return .press(buttons) }
    case "ax_set_value", "ax_select", "ax_confirm":
      guard let id = args["target"] as? String, validName(id) else { break }
      if tool == "ax_select" { return .select(id) }
      if tool == "ax_confirm" { return .confirm(id) }
      if let value = args["value"] as? String, (1...160).contains(value.count),
         value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil {
        return .setValue(id, value)
      }
    default: break
    }
    throw Failure("无效的工具或参数")
  }

  private func defaultBrowser() -> App? {
    guard let probe = URL(string: "https://example.org/"),
      let url = NSWorkspace.shared.urlForApplication(toOpen: probe),
      url.isFileURL, url.pathExtension == "app",
      let id = Bundle(url: url)?.bundleIdentifier else { return nil }
    return App(url: url, bundle: id)
  }

  static func unique<T>(_ items: [(String, T)]) -> [String: T] {
    Dictionary(grouping: items, by: { $0.0 }).compactMapValues { $0.count == 1 ? $0[0].1 : nil }
  }

  // Unbundled Swift executables often default to English even on a Chinese Mac.
  // Request the user's preferred languages explicitly for each app's InfoPlist.
  static func appName(_ bundle: Bundle, fallback: String) -> String {
    if #available(macOS 15.4, *) {
      let languages = Locale.preferredLanguages.map { Locale.Language(identifier: $0) }
      for key in ["CFBundleDisplayName", "CFBundleName"] {
        let name = bundle.localizedString(forKey: key, value: nil, table: "InfoPlist",
                                          localizations: languages)
        if name != key && !name.isEmpty { return name }
      }
    }
    return fallback.hasSuffix(".app") ? String(fallback.dropLast(4)) : fallback
  }

  private func installed() -> [String: App] {
    let roots = ["/System/Applications", "/System/Applications/Utilities", "/Applications",
                 "/Applications/Utilities"]
    var items: [(String, App)] = []
    // Do not enumerate CoreServices helpers. Only include already-running GUI applications there.
    for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
      guard let url = app.bundleURL,
        url.deletingLastPathComponent().path == "/System/Library/CoreServices",
        let name = app.localizedName, Self.validName(name), let bundle = app.bundleIdentifier
      else { continue }
      items.append((name, App(url: url, bundle: bundle)))
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 1
    for path in roots {
      let folder = URL(fileURLWithPath: path, isDirectory: true)
      let urls = try? FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: [.localizedNameKey, .isSymbolicLinkKey],
        options: [.skipsHiddenFiles])
      for url in (urls ?? []).prefix(300) where url.pathExtension == "app" {
        if ProcessInfo.processInfo.systemUptime > deadline || items.count >= 160 { break }
        guard let info = try? url.resourceValues(forKeys: [.localizedNameKey, .isSymbolicLinkKey]),
          info.isSymbolicLink == false, let metadata = Bundle(url: url),
          metadata.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true,
          metadata.object(forInfoDictionaryKey: "LSUIElement") as? Bool != true,
          let bundle = metadata.bundleIdentifier else { continue }
        let name = info.localizedName ?? FileManager.default.displayName(atPath: url.path)
        let label = Self.appName(metadata, fallback: name)
        if Self.validName(label) { items.append((label, App(url: url, bundle: bundle))) }
      }
    }
    return Self.unique(items)
  }

  private func attr(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node, key as CFString, &result) == .success else { return nil }
    return result
  }

  private func focused(_ root: AXUIElement) -> AXUIElement? {
    guard attr(root, kAXFrontmostAttribute) as? Bool == true,
      let value = attr(root, kAXFocusedWindowAttribute),
      CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
  }

  private func front(_ app: NSRunningApplication) -> Window? {
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 0.15)
    guard let window = focused(root) else { return nil }
    return Window(app: app, root: root, window: window)
  }

  private func check(_ window: Window) throws {
    guard !shouldStop(), !window.app.isTerminated,
      NSWorkspace.shared.frontmostApplication?.processIdentifier == window.app.processIdentifier,
      focused(window.root) == window.window else { throw Failure("窗口或焦点已变化，已停止") }
  }

  // This is the confirmation policy for a concrete AX control, not intent routing.
  private static func sensitive(_ name: String) -> Bool {
    let label = name.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace }
    let effects = ["发送", "提交", "付款", "支付", "删除", "抹掉", "转账", "授权", "共享", "发布", "登录",
                   "购买", "密码", "密钥", "验证码", "订阅", "许可", "废纸篓", "确认", "继续", "安装",
                   "send", "delete", "pay", "buy", "submit", "transfer", "allow", "password", "secret",
                   "approve", "grant", "purchase", "remove", "install", "confirm", "checkout", "subscribe", "continue"]
    return effects.contains(where: label.contains)
  }

  static func protectedField(_ subrole: String, label: String) -> Bool {
    let key = (subrole + label).lowercased().filter { !$0.isWhitespace }
    return ["secure", "password", "passcode", "密码", "验证码", "密钥", "token", "secret", "one-time code"]
      .contains(where: key.contains)
  }

  // Only the system's native search-field role permits automatic text replacement.
  // Other editors and explicit confirmation actions require local approval.
  static func lowRisk(_ plan: Plan, text: String, app: String = "",
                      controls: [String: Control] = [:]) -> Bool {
    if case .open(let name) = plan {
      return !sensitive(name) && text.localizedCaseInsensitiveContains(name)
    }
    guard !app.isEmpty, !sensitive(app) else { return false }
    func ordinary(_ id: String, _ action: String) -> Bool {
      guard let item = controls[id], !item.label.isEmpty, !item.sensitive,
        !sensitive(item.label), item.actions.contains(action) else { return false }
      return true
    }
    switch plan {
    case .setValue(let id, let value):
      return ordinary(id, "set_value") && controls[id]?.subrole == "AXSearchField"
        && !sensitive(value) && value.count <= 80
    case .select(let id):
      return ordinary(id, "select")
    case .press(let ids):
      guard !ids.isEmpty else { return false }
      return ids.allSatisfy { id in
        guard ordinary(id, "press"), let item = controls[id] else { return false }
        return ["AXButton", "AXRadioButton", "AXRow", "AXDisclosureTriangle"].contains(item.role)
          && !["AXCloseButton", "AXMinimizeButton"].contains(item.subrole)
      }
    case .confirm, .open: return false
    }
  }

  func canAutoPerform(_ plan: Plan) -> Bool {
    automatic = false
    guard proposed == plan, !shouldStop() else { return false }
    if case .open = plan {
      automatic = Self.lowRisk(plan, text: userText)
    } else {
      guard let target, (try? check(target)) != nil,
        attr(target.window, kAXModalAttribute) as? Bool != true,
        !Self.sensitive(attr(target.window, kAXTitleAttribute) as? String ?? "") else { return false }
      automatic = Self.lowRisk(plan, text: userText, app: target.app.localizedName ?? "",
                               controls: elements.mapValues { $0.info })
    }
    return automatic
  }

  private func writable(_ node: AXUIElement, _ attribute: String) -> Bool {
    var result = DarwinBoolean(false)
    return AXUIElementIsAttributeSettable(node, attribute as CFString, &result) == .success && result.boolValue
  }

  private func info(_ node: AXUIElement, role: String) -> Control? {
    let subrole = attr(node, "AXSubrole") as? String ?? ""
    let editor = ["AXTextField", "AXTextArea", "AXComboBox"].contains(role)
    if Self.protectedField(subrole, label: "") { return nil }
    let keys = editor ? ["AXDescription", "AXPlaceholderValue", "AXTitle"] :
      (role == "AXStaticText" ? ["AXValue", "AXDescription", "AXTitle"] : ["AXDescription", "AXTitle"])
    let labels = keys.compactMap { attr(node, $0) as? String }.filter { !$0.isEmpty }
    guard !Self.protectedField(subrole, label: labels.joined(separator: " ")) else { return nil }
    let label = String((labels.first ?? "").prefix(160)).split(whereSeparator: { $0.isNewline }).joined(separator: " ")
    var actions: [String] = []
    if attr(node, "AXEnabled") as? Bool != false {
      var raw: CFArray?
      AXUIElementCopyActionNames(node, &raw)
      let supported = raw as? [String] ?? []
      if editor && writable(node, "AXValue") { actions.append("set_value") }
      if editor && supported.contains("AXConfirm") { actions.append("confirm") }
      if supported.contains("AXPress") && !editor { actions.append("press") }
      if writable(node, "AXSelected") { actions.append("select") }
    }
    guard !actions.isEmpty || !label.isEmpty else { return nil }
    let help = actions.isEmpty ? "" : (attr(node, "AXHelp") as? String ?? "")
    return Control(role: role, subrole: subrole, label: label, actions: actions,
                   sensitive: labels.contains(where: Self.sensitive) || Self.sensitive(help))
  }

  // Read a bounded window tree. Never export editor values, secure controls or AX handles.
  private func scan(_ window: Window) throws -> [String: Any] {
    try check(window)
    Self.serial += 1
    let prefix = "n\(Self.serial)_"
    var queue: [(AXUIElement, String?)] = [(window.window, nil)]
    var seen = Set<AXUIElement>()
    var rows = [[String: Any]](), names: [(String, Element)] = []
    var index = 0, truncated = false
    let deadline = ProcessInfo.processInfo.systemUptime + 1.2
    while index < queue.count {
      guard rows.count < 120, ProcessInfo.processInfo.systemUptime < deadline else {
        truncated = true
        break
      }
      let (node, parent) = queue[index]
      index += 1
      guard seen.insert(node).inserted, let role = attr(node, "AXRole") as? String,
        attr(node, "AXHidden") as? Bool != true,
        !["AXMenuBar", "AXMenu", "AXSecureTextField"].contains(role) else { continue }
      var ancestor = parent
      if role != "AXWindow", let control = info(node, role: role) {
        let id = prefix + String(index)
        var row: [String: Any] = ["id": id, "role": role, "label": control.label, "actions": control.actions]
        if !control.subrole.isEmpty { row["subrole"] = control.subrole }
        if let parent { row["parent"] = parent }
        if let selected = attr(node, "AXSelected") as? Bool { row["selected"] = selected }
        rows.append(row)
        ancestor = id
        let element = Element(node: node, info: control)
        elements[id] = element
        if control.actions.contains("press"), Self.validName(control.label), !control.label.hasPrefix(prefix) {
          names.append((control.label, element))
        }
      }
      if ["AXTextArea", "AXTextField", "AXComboBox", "AXStaticText"].contains(role) { continue }
      var children: CFArray?
      let limit = 500 - queue.count
      if limit <= 0 { truncated = true; continue }
      // Virtualized lists may contain many off-screen rows. Prefer what the app exposes as visible.
      let visible = ["AXList", "AXTable", "AXOutline"].contains(role)
        && AXUIElementCopyAttributeValues(node, "AXVisibleChildren" as CFString, 0, limit, &children) == .success
      if visible || AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, limit, &children) == .success,
         let items = children as? [AXUIElement] {
        queue += items.map { ($0, ancestor) }
        if items.count == limit { truncated = true }
      }
    }
    if !truncated {
      for (name, element) in Self.unique(names) {
        elements[name] = element
      }
    }
    try check(window)
    return ["app": window.app.localizedName ?? "", "controls": rows, "truncated": truncated]
  }

  func capture(includeApps: Bool = true, expectedPID: pid_t? = nil) throws -> [String: Any] {
    revision += 1
    proposed = nil
    elements.removeAll()
    apps.removeAll()
    guard AXIsProcessTrusted() else { throw Failure("请先授予辅助功能权限") }
    guard !shouldStop() else { throw Failure("已停止") }
    origin = NSWorkspace.shared.frontmostApplication
    processID = origin?.processIdentifier
    if let expectedPID, expectedPID != processID { throw Failure("前台应用已变化，已停止读取") }
    target = origin.flatMap(front)
    if includeApps {
      apps = installed()
      apps["浏览器"] = defaultBrowser()
      return ["apps": apps.keys.sorted()]
    }
    guard let target else { throw Failure("没有可读取的前台窗口") }
    return try scan(target)
  }

  private func resolve(_ id: String, _ action: String) throws -> Element {
    guard let target, let element = elements[id], element.info.actions.contains(action) else {
      throw Failure("当前快照不存在该控件或不支持此操作")
    }
    try check(target)
    let node = element.node
    guard let role = attr(node, "AXRole") as? String,
      attr(node, "AXHidden") as? Bool != true,
      info(node, role: role) == element.info,
      let owner = attr(node, "AXWindow"), CFEqual(owner, target.window) else {
      throw Failure("窗口或控件已变化")
    }
    return element
  }

  func describe(_ plan: Plan) throws -> String {
    proposed = nil
    automatic = false
    let message: String
    func label(_ id: String, _ action: String) throws -> String {
      let info = try resolve(id, action).info
      return info.label.isEmpty ? info.role + " " + id : info.label
    }
    switch plan {
    case .open(let name):
      guard apps[name] != nil else { throw Failure("应用未安装或名称不唯一") }
      message = "打开「" + name + "」"
    case .press(let ids):
      guard (1...12).contains(ids.count) else { throw Failure("按钮数量无效") }
      message = "按下 " + (try ids.map { try label($0, "press") }).joined(separator: " → ")
    case .setValue(let id, let text):
      message = try "在「" + label(id, "set_value") + "」填写「" + text + "」"
    case .select(let id):
      message = try "选择「" + label(id, "select") + "」"
    case .confirm(let id):
      message = try "确认「" + label(id, "confirm") + "」的输入"
    }
    proposed = plan
    if case .open = plan { return message }
    return (target?.app.localizedName ?? "当前应用") + " · " + message
  }

  func perform(_ plan: Plan) async throws -> String {
    guard !shouldStop(), proposed == plan else { throw Failure("请重新确认当前指令") }
    let auto = automatic
    if auto && !canAutoPerform(plan) {
      proposed = nil
      throw Failure("自动执行条件发生变化，请重新确认")
    }
    proposed = nil
    let token = revision
    try Task.checkCancellation()
    switch plan {
    case .open(let name):
      guard let origin, !origin.isTerminated,
        NSWorkspace.shared.frontmostApplication?.processIdentifier == origin.processIdentifier
      else { throw Failure("前台应用已变化，请重新发出指令") }
      if let target { try check(target) }
      guard let app = apps[name], Bundle(url: app.url)?.bundleIdentifier == app.bundle,
        try app.url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
      else { throw Failure("应用已变化") }
      if name == "浏览器", defaultBrowser()?.url != app.url { throw Failure("默认浏览器已变化") }
      let launch = Process()
      launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
      launch.arguments = [app.url.path]
      try launch.run()
      for _ in 0..<70 {
        try await Task.sleep(nanoseconds: 70_000_000)
        guard !shouldStop(), token == revision else { throw Failure("已停止") }
        if let active = NSWorkspace.shared.frontmostApplication,
          active.bundleIdentifier == app.bundle,
          active.bundleURL?.standardizedFileURL.path == app.url.standardizedFileURL.path,
          front(active) != nil {
          processID = active.processIdentifier
          return "已打开「" + name + "」"
        }
      }
      throw Failure("未检测到应用的前台窗口")
    case .press(let ids):
      var labels = [String]()
      for id in ids {
        try Task.checkCancellation()
        guard token == revision, let target else { throw Failure("已停止") }
        let item = try resolve(id, "press")
        if auto && (attr(target.window, kAXModalAttribute) as? Bool == true
          || Self.sensitive(attr(target.window, kAXTitleAttribute) as? String ?? "")) {
          throw Failure("当前界面需要确认，已停止")
        }
        guard AXUIElementPerformAction(item.node, kAXPressAction as CFString) == .success
        else { throw Failure("无法按下目标按钮") }
        labels.append(item.info.label)
        onPressed(item.info.label)
        try await Task.sleep(nanoseconds: 100_000_000)
      }
      return "已按下 " + labels.joined(separator: " → ")
    case .setValue(let id, let text):
      let item = try resolve(id, "set_value")
      if writable(item.node, "AXFocused") {
        _ = AXUIElementSetAttributeValue(item.node, kAXFocusedAttribute as CFString, kCFBooleanTrue)
      }
      let field = try resolve(id, "set_value")
      guard AXUIElementSetAttributeValue(field.node, kAXValueAttribute as CFString, text as CFString) == .success
      else { throw Failure("应用不接受 AXValue 写入") }
      return "已填写「" + item.info.label + "」"
    case .select(let id):
      let item = try resolve(id, "select")
      guard AXUIElementSetAttributeValue(item.node, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success
      else { throw Failure("应用未接受选择") }
      return "已选择「" + item.info.label + "」"
    case .confirm(let id):
      let item = try resolve(id, "confirm")
      guard AXUIElementPerformAction(item.node, kAXConfirmAction as CFString) == .success
      else { throw Failure("应用未接受确认") }
      return "已确认输入"
    }
  }
}
