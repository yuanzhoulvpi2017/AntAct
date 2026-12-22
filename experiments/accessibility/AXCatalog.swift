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
  private struct Button {
    let node: AXUIElement
    let role: String
    let tab: Bool
    let sensitive: Bool
  }
  enum Plan: Equatable {
    case open(String)
    case press([String])
    case search(String, site: String = "")
  }
  private var target: Window?
  private var origin: NSRunningApplication?
  private var apps: [String: App] = [:]
  private var buttons: [String: Button] = [:]
  private var revision = 0
  private var proposed: Plan?
  private var automatic = false
  private let openSearch: (URL) -> Bool

  init(openSearch: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
    self.openSearch = openSearch
  }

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
    case "web_search":
      if let query = args["query"] as? String, let site = args["site"] as? String,
        validQuery(query), searchURL(query, site: site) != nil { return .search(query, site: site) }
    default: break
    }
    throw Failure("无效的工具参数或未注册的搜索站点")
  }

  private static func validQuery(_ query: String) -> Bool {
    !query.isEmpty && query.count <= 80 && query == query.trimmingCharacters(in: .whitespacesAndNewlines)
      && query.rangeOfCharacter(from: .controlCharacters) == nil
      && query.rangeOfCharacter(from: .newlines) == nil
  }

  private struct SearchRules: Decodable {
    struct Site: Decodable {
      let label: String, aliases: [String], host: String, path: String, parameter: String
    }
    let sites: [Site]
  }
  private static let rules: SearchRules? = {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("search.json")
    guard let bytes = try? Data(contentsOf: file) else { return nil }
    return try? JSONDecoder().decode(SearchRules.self, from: bytes)
  }()
  static func searchURL(_ query: String, site: String = "") -> URL? {
    let entry = rules?.sites.first { $0.label == site }
    guard validQuery(query), site.isEmpty || entry != nil else { return nil }
    var url = URLComponents()
    url.scheme = "https"
    url.host = entry?.host ?? "cn.bing.com"
    url.path = entry?.path ?? "/search"
    url.queryItems = [URLQueryItem(name: entry?.parameter ?? "q", value: query)]
    url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    return url.url
  }

  private func defaultBrowser() -> App? {
    guard let probe = URL(string: "https://cn.bing.com/"),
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

  static func lowRisk(_ plan: Plan, text: String, app: String = "",
                      roles: [String: String] = [:], tabs: Set<String> = []) -> Bool {
    let source = text.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace }
    func quoted(_ label: String) -> Bool {
      let key = label.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace }
      return !key.isEmpty && source.contains(key)
    }
    switch plan {
    case .open(let name):
      return quoted(name) && !sensitive(name)
    case .search(let query, let site):
      guard quoted(query), !sensitive(query), searchURL(query, site: site) != nil else { return false }
      return site.isEmpty || rules?.sites.first(where: { $0.label == site })?.aliases.contains(where: quoted) == true
    case .press(let keys):
      guard let first = keys.first, !app.isEmpty, !sensitive(app),
        keys.allSatisfy({ validName($0) && !sensitive($0) && roles[$0] != nil }) else { return false }
      if keys.count == 1 {
        let navigation = ["返回", "后退", "前进", "上一页", "下一页", "首页", "主页", "显示边栏", "隐藏边栏",
                          "放大", "缩小", "back", "forward", "home", "zoom in", "zoom out"]
        return quoted(first) && (tabs.contains(first) || roles[first] == "AXRadioButton"
          || (roles[first] == "AXButton" && navigation.contains(first.lowercased())))
      }
      // Automatic arithmetic requires an actual calculator layout, not just a numeric keypad.
      let operations: Set<String> = ["加", "减", "乘", "除", "+", "-", "×", "÷", "*", "/", "plus", "minus", "multiply", "divide"]
      let digits = Set((0...9).map(String.init))
      let clear: Set<String> = ["全部清除", "清除", "AC", "C", "All Clear", "Clear"]
      let expression = clear.contains(first) ? keys.dropFirst() : keys[...]
      guard digits.allSatisfy({ roles[$0] == "AXButton" }),
        keys.allSatisfy({ roles[$0] == "AXButton" }),
        let last = expression.last, ["等于", "=", "equals"].contains(last.lowercased()) else { return false }
      let parts = expression.dropLast().split(omittingEmptySubsequences: false) { operations.contains($0.lowercased()) }
      return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(digits.contains) }
    }
  }

  func canAutoPerform(_ plan: Plan) -> Bool {
    automatic = false
    guard proposed == plan, !shouldStop(), let action = try? validated(plan) else { return false }
    if case .press(let names) = action {
      guard let target, (try? check(target)) != nil,
        attr(target.window, kAXModalAttribute) as? Bool != true,
        !Self.sensitive(attr(target.window, kAXTitleAttribute) as? String ?? ""),
        names.allSatisfy({ buttons[$0]?.sensitive == false }) else { return false }
    }
    automatic = Self.lowRisk(action, text: userText, app: target?.app.localizedName ?? "",
                             roles: buttons.mapValues { $0.role }, tabs: Set(buttons.filter { $0.value.tab }.keys))
    return automatic
  }

  // Traverse a small structural allowlist. Never walk menus, web content, rows,
  // lists, scrolling documents or text fields. Never read AXValue.
  private func scan(_ target: Window) throws -> [String: Button] {
    try check(target)
    let containers: Set<String> = ["AXWindow", "AXGroup", "AXSplitGroup", "AXToolbar",
      "AXRadioGroup", "AXTabGroup", "AXLayoutArea"]
    let controls: Set<String> = ["AXButton", "AXMenuButton", "AXPopUpButton", "AXCheckBox",
      "AXRadioButton", "AXDisclosureTriangle"]
    var queue = [target.window], index = 0
    var seen = Set<AXUIElement>()
    var tabItems = Set<AXUIElement>()
    var items: [(String, Button)] = []
    let deadline = ProcessInfo.processInfo.systemUptime + 0.8
    while index < queue.count {
      guard queue.count <= 360, ProcessInfo.processInfo.systemUptime < deadline
      else { throw Failure("当前控件树过大，无法确认唯一目标") }
      let node = queue[index]
      index += 1
      guard seen.insert(node).inserted, let role = attr(node, kAXRoleAttribute) as? String
      else { continue }
      if containers.contains(role) {
        if role == "AXTabGroup", let tabs = attr(node, "AXTabs") as? [AXUIElement] {
          tabItems.formUnion(tabs)
        }
        var children: CFArray?
        let status = AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0,
                                                   361 - queue.count, &children)
        if status == .success, let items = children as? [AXUIElement] {
          queue += items
        }
        continue
      }
      guard controls.contains(role), attr(node, kAXEnabledAttribute) as? Bool == true else { continue }
      var actions: CFArray?
      guard AXUIElementCopyActionNames(node, &actions) == .success,
        (actions as? [String])?.contains(kAXPressAction) == true else { continue }
      let description = attr(node, kAXDescriptionAttribute) as? String
      // A popup's title can be its selected value. Never read selection labels.
      let title = role == "AXButton" ? attr(node, kAXTitleAttribute) as? String : nil
      guard let label = [description, title].compactMap({ $0 }).first(where: { !$0.isEmpty }),
        Self.validName(label), label.count <= 20 else { continue }
      let risk = Self.sensitive(description ?? "") || Self.sensitive(title ?? "")
      items.append((label, Button(node: node, role: role, tab: tabItems.contains(node), sensitive: risk)))
    }
    return Self.unique(items)
  }

  func capture(includeApps: Bool = true) throws -> [String: Any] {
    revision += 1
    proposed = nil
    target = nil
    origin = nil
    buttons = [:]
    apps = [:]
    guard AXIsProcessTrusted() else { throw Failure("请先授予辅助功能权限") }
    guard !shouldStop() else { throw Failure("已停止") }
    if includeApps {
      apps = installed()
      apps["浏览器"] = defaultBrowser()
    }
    let app = NSWorkspace.shared.frontmostApplication
    origin = app
    target = app.flatMap(front)
    if let target { buttons = (try? scan(target)) ?? [:] }
    return ["app": app?.localizedName ?? "", "apps": apps.keys.sorted(), "buttons": buttons.keys.sorted()]
  }

  private func validated(_ plan: Plan) throws -> Plan {
    switch plan {
    case .open(let name) where apps[name] != nil: return plan
    case .press(let names) where (1...12).contains(names.count) && names.allSatisfy({ buttons[$0] != nil }):
      return plan
    case .search(let query, let site) where Self.searchURL(query, site: site) != nil: return plan
    default: throw Failure("目标不在当前快照或搜索站点未注册")
    }
  }

  func describe(_ plan: Plan) throws -> String {
    proposed = nil
    automatic = false
    let message: String
    switch try validated(plan) {
    case .open(let name): message = "打开「" + name + "」"
    case .search(let query, let site):
      guard let host = Self.searchURL(query, site: site)?.host else { throw Failure("搜索站点不可用") }
      message = "用默认浏览器在" + (site.isEmpty ? "必应" : site) + "（" + host + "）搜索「" + query + "」"
    case .press(let names):
      guard let target else { throw Failure("没有活动窗口") }
      try check(target)
      message = (target.app.localizedName ?? "当前应用") + " · 按下 " + names.joined(separator: " → ")
    }
    proposed = plan
    return message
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
    switch try validated(plan) {
    case .search(let query, let site):
      guard let url = Self.searchURL(query, site: site), openSearch(url)
      else { throw Failure("默认浏览器无法打开搜索页") }
      return "已向默认浏览器提交" + (site.isEmpty ? "必应" : site) + "搜索「" + query + "」"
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
          front(active) != nil { return "已打开「" + name + "」" }
      }
      throw Failure("未检测到应用的前台窗口")
    case .press(let names):
      guard let target else { throw Failure("没有活动窗口") }
      for name in names {
        try Task.checkCancellation()
        guard token == revision, let before = buttons[name], let current = try scan(target)[name],
          before.role == current.role, before.sensitive == current.sensitive, before.tab == current.tab
        else { throw Failure("按钮已变化或不再唯一：" + name) }
        if auto && (current.sensitive || attr(target.window, kAXModalAttribute) as? Bool == true
          || Self.sensitive(attr(target.window, kAXTitleAttribute) as? String ?? "")) {
          throw Failure("当前界面需要确认，已停止")
        }
        try check(target)
        guard AXUIElementPerformAction(current.node, kAXPressAction as CFString) == .success
        else { throw Failure("无法按下「" + name + "」") }
        onPressed(name)
        try await Task.sleep(nanoseconds: 100_000_000)
      }
      return "已按下 " + names.joined(separator: " → ")
    }
  }
}
