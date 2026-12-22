import AppKit
import ApplicationServices

/// One proposal belongs to one capture. The caller checks canAutoPerform() after
/// describe() and obtains confirmation for everything outside the local policy.
@MainActor
final class AXCatalog {
  var shouldStop: () -> Bool = { false }
  var onPressed: (String) -> Void = { _ in }
  var onLaunch: () -> Void = {}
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
  private var proposed: String?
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

  private static let cancel = #"取消|停止|暂停|停下|停一停|算了|不用|不要|别|不必|无需|放弃|撤销|先停|等等|\b(?:cancel|abort|stop|pause|don't|do not)\b"#

  static func parse(_ plan: String, apps: Set<String>, buttons: Set<String>,
                    userText: String = "") throws -> Plan {
    guard userText.range(of: cancel, options: [.regularExpression, .caseInsensitive]) == nil
    else { throw Failure("已取消操作") }
    if let target = searchTarget(userText) {
      let prefix = target.site.isEmpty ? "SEARCH " : "SITE_SEARCH " + target.site + "|"
      guard plan.hasPrefix(prefix), plan.utf8.count <= 360,
        let query = searchQuery(userText, proposed: String(plan.dropFirst(prefix.count)))
      else { throw Failure("提议与原话中的搜索站点或关键词不一致，未执行") }
      return .search(query, site: target.site)
    }
    if browserSearch(userText) {
      throw Failure("无法确定搜索站点或关键词。请说「在 B 站搜索…」或「搜索…」。")
    }
    if plan.hasPrefix("OPEN ") {
      let name = String(plan.dropFirst(5))
      if validName(name), apps.contains(name) { return .open(name) }
    } else if plan.hasPrefix("PRESS "), plan.utf8.count <= 2048 {
      let names = plan.dropFirst(6).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
      if (1...12).contains(names.count), names.allSatisfy({ validName($0) && buttons.contains($0) }) {
        return .press(names)
      }
    }
    throw Failure("指令不完整或目标不在当前可用列表")
  }

  // Same grammar and list of registered destinations as the planner. Only the
  // local catalogue can supply the host/path; a model can only echo the label.
  private struct SearchRules: Decodable {
    struct Site: Decodable {
      let label: String, aliases: [String], host: String, path: String, parameter: String
    }
    let prefix: String
    let sites: [Site]
  }
  private static let rules: SearchRules? = {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("search.json")
    guard let bytes = try? Data(contentsOf: file) else { return nil }
    return try? JSONDecoder().decode(SearchRules.self, from: bytes)
  }()
  private static let searchPrefix: NSRegularExpression? = {
    guard let rules else { return nil }
    let aliases = rules.sites.flatMap(\.aliases).map { name in
      name.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: " *")
    }
    let pattern = rules.prefix.replacingOccurrences(of: "@sites@", with: aliases.joined(separator: "|"))
    return try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
  }()

  static func browserSearch(_ text: String) -> Bool {
    text.range(of: #"浏览器|^(?:请|帮我|给我|先|然后)*(?:进入|前往|访问|在|去|上)"#,
               options: .regularExpression) != nil &&
      text.range(of: #"搜|查找|\bsearch\b"#, options: [.regularExpression, .caseInsensitive]) != nil
  }

  static func searchQuery(_ text: String, proposed: String? = nil) -> String? {
    searchTarget(text, proposed: proposed)?.query
  }

  static func searchTarget(_ text: String, proposed: String? = nil) -> (site: String, query: String)? {
    let valid = #"\A[\p{L}\p{N}_][\p{L}\p{N}_ +\-]{0,79}\z"#
    guard text.utf8.count <= 1024,
      text.rangeOfCharacter(from: .controlCharacters) == nil,
      text.rangeOfCharacter(from: .newlines) == nil,
      text.range(of: cancel, options: [.regularExpression, .caseInsensitive]) == nil
    else { return nil }
    let source = text.precomposedStringWithCompatibilityMapping
    guard let match = searchPrefix?.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
      let full = Range(match.range, in: source) else { return nil }
    var site = ""
    if let range = Range(match.range(at: 1), in: source) {
      let name = source[range].replacingOccurrences(of: " ", with: "").lowercased()
      guard let entry = rules?.sites.first(where: { $0.aliases.map { $0.lowercased() }.contains(name) })
      else { return nil }
      site = entry.label
    }
    let query = String(source[full.upperBound...]).trimmingCharacters(
      in: CharacterSet(charactersIn: " ,。?!，！？“”‘’\"'「」"))
    func key(_ value: String) -> String { value.replacingOccurrences(of: " ", with: "").lowercased() }
    let blocked = #"取消|停止|暂停|停下|撤销|放弃|改成|改为|先停|等等|然后|再打开|并打开|点击|点开|打开第|搜索|搜一下"#
    guard query.range(of: valid, options: .regularExpression) != nil,
      key(query).range(of: blocked, options: .regularExpression) == nil,
      key(query).range(of: cancel, options: .regularExpression) == nil else { return nil }
    if let proposed {
      guard proposed.range(of: valid, options: .regularExpression) != nil,
        proposed == proposed.trimmingCharacters(in: .whitespaces), key(query) == key(proposed)
      else { return nil }
    }
    return (site, query)
  }

  static func searchURL(_ query: String, site: String = "") -> URL? {
    let entry = rules?.sites.first { $0.label == site }
    guard site.isEmpty || entry != nil else { return nil }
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

  func matchesOpened(_ name: String) -> Bool {
    guard let active = NSWorkspace.shared.frontmostApplication, let url = active.bundleURL else { return false }
    if name == "浏览器" {
      guard let browser = defaultBrowser() else { return false }
      return active.bundleIdentifier == browser.bundle && url.standardizedFileURL.path == browser.url.standardizedFileURL.path
    }
    if active.localizedName == name { return true }
    guard let bundle = Bundle(url: url) else { return false }
    return Self.appName(bundle, fallback: url.lastPathComponent) == name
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

  private static func sensitive(_ text: String) -> Bool {
    let normalized = text.precomposedStringWithCompatibilityMapping.lowercased()
    let pattern = #"发送|发出|发布|转发|提交|上传|共享|分享|删除|移除|抹掉|清空|销毁|卸载|覆盖|废纸篓|付款|支付|下单|购买|转账|汇款|充值|订阅|授权|许可|权限|同意|允许|批准|密码|密钥|令牌|验证码|隐私|登录|退出|注销|安装|执行|确认|确定|继续|保存|拨打|信任|钱包|银行|未命名|未知|send|publish|post|submit|upload|share|delete|remove|erase|trash|discard|overwrite|reset|clear history|buy|pay|purchase|transfer|order|checkout|subscribe|allow|grant|permit|permission|authori[sz]|approve|accept|password|passcode|token|secret|privacy|sign in|log in|logout|install|execute|confirm|continue|proceed|trust|save|wallet|bank|unknown|untitled"#
    return normalized.range(of: pattern, options: .regularExpression) != nil
      || normalized.filter({ !$0.isWhitespace }).range(of: pattern, options: .regularExpression) != nil
  }

  // Local policy only. Screen content and previous plans cannot supply the intent.
  static func lowRisk(_ plan: Plan, text: String, app: String = "",
                      roles: [String: String] = [:], tabs: Set<String> = []) -> Bool {
    guard !text.isEmpty, text.utf8.count <= 1024, !sensitive(text),
      text.rangeOfCharacter(from: .controlCharacters) == nil,
      text.range(of: cancel, options: [.regularExpression, .caseInsensitive]) == nil else { return false }
    if case .search(let query, let site) = plan {
      return searchTarget(text, proposed: query)?.site == site
    }
    func compact(_ s: String) -> String {
      s.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace }
    }
    let request = compact(text).trimmingCharacters(in: CharacterSet(charactersIn: "。!！"))
      .replacingOccurrences(of: #"^(?:(?:嗯|对的?|好的?|请|麻烦你?|帮我|给我|然后|再|先)[,。]*)+"#,
                            with: "", options: .regularExpression)
    func remainder(afterOpening name: String) -> String? {
      for verb in ["打开", "启动", "切换到", "切到", "open", "launch"] {
        let prefix = verb + compact(name)
        if request.hasPrefix(prefix) {
          return String(request.dropFirst(prefix.count))
            .replacingOccurrences(of: #"^[,。]*(?:然后|再|并且?|接着)?[,。]*"#,
                                  with: "", options: .regularExpression)
        }
      }
      return nil
    }
    if case .open(let name) = plan {
      guard validName(name), !sensitive(name), let rest = remainder(afterOpening: name) else { return false }
      return rest.isEmpty || rest.range(of: #"^(?:切换到|切到|点击|按下|计算|算一下|算一算).+"#,
                                        options: .regularExpression) != nil
    }
    guard case .press(let keys) = plan, let first = keys.first, !app.isEmpty, !sensitive(app),
      keys.allSatisfy({ validName($0) && !sensitive($0) && roles[$0] != nil }) else { return false }
    let intent = remainder(afterOpening: app) ?? request
    if keys.count == 1 {
      let navigation: Set<String> = ["返回", "后退", "前进", "上一页", "下一页", "首页", "主页",
        "显示边栏", "隐藏边栏", "显示侧边栏", "隐藏侧边栏", "放大", "缩小", "上一项", "下一项",
        "back", "forward", "previouspage", "nextpage", "home", "showsidebar", "hidesidebar",
        "zoomin", "zoomout"]
      let label = compact(first)
      let tab = (roles[first] == "AXRadioButton" || (roles[first] == "AXButton" && tabs.contains(first)))
        && !["ok", "yes", "retry", "run", "button", "label", "按钮", "单选按钮", "是", "好", "完成"].contains(label)
        && label.range(of: #"^[\p{L}][\p{L}\p{N}]{0,15}$"#, options: .regularExpression) != nil
      let nav = roles[first] == "AXButton" && navigation.contains(label)
      let digit = roles[first] == "AXButton" && first.count == 1 && "0123456789".contains(first)
        && hasArithmeticKeys(roles)
      guard nav || tab || digit else { return false }
      let verbs = ["点击", "点一下", "按下", "按", "切换到", "切到", "选择", "click", "press", "switchto"]
      return (nav && intent == label) || verbs.contains { intent == $0 + label }
    }
    guard hasArithmeticKeys(roles), keys.allSatisfy({ roles[$0] == "AXButton" }) else { return false }
    return matchesCalculation(intent, keys: keys)
  }

  // A numeric keypad alone might be a passcode or phone dialer.
  private static func hasArithmeticKeys(_ roles: [String: String]) -> Bool {
    (0...9).allSatisfy { roles[String($0)] == "AXButton" }
      && ["等于", "=", "equals"].contains { roles[$0] == "AXButton" }
      && ["加", "+", "plus", "乘", "*", "multiply"].contains { roles[$0] == "AXButton" }
  }

  private static func matchesCalculation(_ intent: String, keys: [String]) -> Bool {
    let clear = ["全部清除", "清除", "AC", "C", "All Clear", "Clear"]
    let digits = clear.contains(keys[0]) ? keys.dropFirst() : keys[...]
    let operators = ["乘": "*", "×": "*", "multiply": "*", "加": "+", "plus": "+",
                     "减": "-", "minus": "-", "除": "/", "÷": "/", "divide": "/",
                     "等于": "=", "equals": "="]
    var expression = ""
    for key in digits {
      let symbol = operators[key.lowercased()] ?? key
      guard symbol.count == 1 && "0123456789+-*/=".contains(symbol) else { return false }
      expression += symbol
    }
    guard expression.range(of: #"^[0-9]{1,4}[-+*/][0-9]{1,4}=$"#, options: .regularExpression) != nil
    else { return false }
    var request = intent
      .replacingOccurrences(of: #"^(?:计算一下|计算|算一下|算一算|算)"#, with: "", options: .regularExpression)
      .replacingOccurrences(of: #"(?:等于多少|是多少|等于|=|结果是多少)?[?？]?$"#,
                            with: "", options: .regularExpression)
    for (word, symbol) in [("乘以", "*"), ("除以", "/"), ("减去", "-"), ("加上", "+")] {
      request = request.replacingOccurrences(of: word, with: symbol)
    }
    for (word, symbol) in operators { request = request.replacingOccurrences(of: word, with: symbol) }
    let formatter = NumberFormatter()
    formatter.numberStyle = .spellOut
    formatter.locale = Locale(identifier: "zh_Hans_CN")
    while let range = request.range(of: #"[零一二三四五六七八九十百千]+"#, options: .regularExpression) {
      let word = String(request[range])
      guard let number = formatter.number(from: word), formatter.string(from: number) == word else { return false }
      request.replaceSubrange(range, with: number.stringValue)
    }
    return request + "=" == expression
  }

  func canAutoPerform(_ plan: String) -> Bool {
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

  private func validated(_ plan: String) throws -> Plan {
    try Self.parse(plan, apps: Set(apps.keys), buttons: Set(buttons.keys), userText: userText)
  }

  func describe(_ plan: String) throws -> String {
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

  func perform(_ plan: String) async throws -> String {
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
      onLaunch()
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
