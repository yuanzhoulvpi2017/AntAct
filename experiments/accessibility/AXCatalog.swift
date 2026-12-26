import AppKit
import ApplicationServices
import CoreServices

/// Resolve only locally installed applications. No user text is evaluated by Spotlight.
struct InstalledApp {
  let url: URL
  let bundle: String
  let title: String
  let names: Set<String>
  let abbreviations: Set<String>

  static func key(_ text: String) -> String {
    text.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace && $0 != "-" && $0 != "_" }
  }

  init(url: URL, bundle: String, title: String, aliases: [String] = []) {
    self.url = url
    self.bundle = bundle
    self.title = title
    let variants = aliases + [title, url.deletingPathExtension().lastPathComponent]
    var fullNames = Set(variants.map(Self.key).filter { !$0.isEmpty })
    // Maps is branded "Apple Maps" but the bundle only advertises Maps and
    // the current locale's display name. Keep aliases exact and system-only.
    if bundle == "com.apple.Maps", url.path == "/System/Applications/Maps.app" {
      fullNames.formUnion(["地图", "地圖", "苹果地图", "蘋果地圖", "apple地图", "apple地圖", "applemaps"])
    }
    names = fullNames
    var short = Set<String>()
    for variant in variants {
      let words = variant.lowercased().split { !$0.isLetter && !$0.isNumber }
      guard words.count > 1 else { continue }
      let initials = String(words.compactMap(\.first))
      if initials.count >= 3 { short.insert(initials) }
      // Visual Studio Code → VS Code, Android Studio → A Studio.
      let mixed = String(initials.dropLast()) + String(words.last!)
      if mixed.count >= 4 { short.insert(mixed) }
    }
    if let last = bundle.split(separator: ".").last {
      let token = Self.key(String(last))
      if token.count >= 4 && names.contains(where: { $0.hasSuffix(token) }) {
        short.insert(token)
      }
    }
    abbreviations = short.subtracting(names)
  }

  static func matches(_ name: String, in apps: [InstalledApp]) -> [InstalledApp] {
    let query = key(name)
    guard !query.isEmpty else { return [] }
    let exact = apps.filter { $0.names.contains(query) }
    return exact.isEmpty ? apps.filter { $0.abbreviations.contains(query) } : exact
  }

  func matchesSpotlightSelection(identifier: String, title: String) -> Bool {
    identifier.split(separator: ",").contains("Bundle:com.apple.applications")
      && names.contains(Self.key(title))
  }

  static func suggestions(_ name: String, in apps: [InstalledApp]) -> [String] {
    let query = key(name)
    guard query.count >= 2 else { return [] }
    let matches = apps.filter { app in
      app.names.contains { $0.contains(query) || (query.contains($0) && $0.count >= 3) }
    }
    return Array(Set(matches.map(\.title)).sorted().prefix(5))
  }

  static let roots = ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"]

  static func allowed(_ url: URL) -> Bool {
    guard url.isFileURL, url.pathExtension == "app",
          url.standardizedFileURL.path == url.resolvingSymlinksInPath().path,
          roots.contains(where: { url.standardizedFileURL.path.hasPrefix($0 + "/") }) else { return false }
    return !url.pathComponents.dropLast().contains { $0.hasPrefix(".") || $0.lowercased().hasSuffix(".app") }
  }

  static func spotlight() -> [URL] {
    guard let query = MDQueryCreate(nil, "kMDItemContentType == 'com.apple.application-bundle'" as CFString, nil, nil)
    else { return [] }
    MDQuerySetSearchScope(query, roots as CFArray, 0)
    guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
    return (0..<MDQueryGetResultCount(query)).compactMap { index in
      guard let raw = MDQueryGetResultAtIndex(query, index) else { return nil }
      let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
      guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String else { return nil }
      return URL(fileURLWithPath: path)
    }
  }

  static func discover() -> [InstalledApp] {
    var paths = Set(spotlight().map { $0.path })
    // Keep direct directory enumeration for disabled/stale indexes and newly installed apps.
    let folders = roots + roots.map { $0 + "/Utilities" }
    for folder in folders {
      let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
      for name in entries where name.hasSuffix(".app") { paths.insert(folder + "/" + name) }
    }
    return paths.sorted().compactMap { path in
      let url = URL(fileURLWithPath: path)
      guard allowed(url), let metadata = Bundle(url: url),
        metadata.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true,
        metadata.object(forInfoDictionaryKey: "LSUIElement") as? Bool != true,
        let bundle = metadata.bundleIdentifier, metadata.executableURL != nil else { return nil }
      let file = url.deletingPathExtension().lastPathComponent
      let local = AXCatalog.appName(metadata, fallback: file)
      let title = file != local && file.hasSuffix(" " + local) ? file : local
      let aliases = ["CFBundleName", "CFBundleDisplayName"].compactMap { metadata.infoDictionary?[$0] as? String }
      return InstalledApp(url: url, bundle: bundle, title: title, aliases: aliases + [local])
    }
  }
}

/// One proposal belongs to one capture. The caller checks canAutoPerform() after
/// describe() and obtains confirmation for everything outside the local policy.
@MainActor
final class AXCatalog {
  var shouldStop: () -> Bool = { false }
  var onPressed: (String) -> Void = { _ in }
  private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }

  private struct Window {
    let app: NSRunningApplication
    let root: AXUIElement
    let window: AXUIElement
    let file: String?
  }
  struct Control: Equatable {
    let role: String, subrole: String, label: String
    let actions: [String]
    let hints: [String]
    var usesReturn = false
  }
  // Session-local. Keep field values and AX handles out of model prompts.
  final class RecentInput {
    fileprivate var field: (node: AXUIElement, window: AXUIElement, value: String, time: TimeInterval)?
    func clear() { field = nil }
  }
  private let recent: RecentInput

  init(recent: RecentInput = RecentInput()) { self.recent = recent }

  static func allowsReturn(role: String, expected: String, current: String?, age: TimeInterval) -> Bool {
    ["AXTextField", "AXComboBox"].contains(role) && (0...120).contains(age)
      && !expected.isEmpty && expected == current
  }

  private func canReturn(_ node: AXUIElement, role: String) -> Bool {
    guard let field = recent.field, field.node == node, let target, field.window == target.window,
      attr(node, "AXFocused") as? Bool == true, element(target.root, "AXFocusedUIElement") == node
    else { return false }
    return Self.allowsReturn(role: role, expected: field.value, current: attr(node, "AXValue") as? String,
                             age: ProcessInfo.processInfo.systemUptime - field.time)
  }
  private struct Element {
    let node: AXUIElement
    let info: Control
  }
  enum Direction: String, CaseIterable {
    case up, down
    var action: String { "move_" + rawValue }
    var title: String { self == .up ? "向上移动" : "向下移动" }

    // macOS includes opaque target/selector metadata in custom action names.
    // Use the exact handle from this control, never a model-supplied action.
    func native(in names: [String]) -> String? {
      let english = self == .up ? "move up" : "move down"
      let matches = names.filter { name in
        guard name.hasPrefix("Name:") else { return false }
        let label = name.dropFirst(5).prefix { $0 != "\n" }
        return label == title || label.lowercased() == english
      }
      return matches.count == 1 ? matches[0] : nil
    }

    func reordered(_ labels: [String], at index: Int) -> [String]? {
      let next = index + (self == .up ? -1 : 1)
      guard labels.indices.contains(index), labels.indices.contains(next),
        Set(labels).count == labels.count else { return nil }
      var result = labels
      result.swapAt(index, next)
      return result
    }
  }
  private struct MoveRow {
    let id: String, label: String, role: String
    let snapshotIndex: Int
    let point: CGPoint
    var column: String { "\(role)-\(point.x.rounded())" }
  }
  enum Plan: Equatable {
    case open(String)
    case close(String)
    case press([String])
    case move(String, Direction)
    case setValue(String, String)
    case select(String)
    case confirm(String)
  }
  private(set) var processID: pid_t?
  private var target: Window?
  private var origin: NSRunningApplication?
  private var apps: [InstalledApp] = []
  private var chosenApp: InstalledApp?
  private var closing: NSRunningApplication?
  private var elements: [String: Element] = [:]
  private var moveRows: [MoveRow] = []
  private var revision = 0
  private var proposed: Plan?
  private var effect = Effect.other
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
    case "open_app", "close_app":
      if let raw = args["name"] as? String {
        let name = raw.trimmingCharacters(in: CharacterSet(charactersIn: " .。"))
        if validName(name) { return tool == "open_app" ? .open(name) : .close(name) }
      }
    case "ax_press":
      if let buttons = args["buttons"] as? [String], (1...48).contains(buttons.count),
         buttons.allSatisfy(validName) { return .press(buttons) }
    case "ax_move":
      if let id = args["target"] as? String, validName(id),
        let raw = args["direction"] as? String, let direction = Direction(rawValue: raw) {
        return .move(id, direction)
      }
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

  private func defaultBrowser() -> InstalledApp? {
    guard let probe = URL(string: "https://example.org/"),
      let url = NSWorkspace.shared.urlForApplication(toOpen: probe),
      url.isFileURL, url.pathExtension == "app",
      let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { return nil }
    let local = Self.appName(bundle, fallback: url.deletingPathExtension().lastPathComponent)
    return InstalledApp(url: url, bundle: id, title: "浏览器", aliases: [local])
  }

  static func unique<T>(_ items: [(String, T)]) -> [String: T] {
    Dictionary(grouping: items, by: { $0.0 }).compactMapValues { $0.count == 1 ? $0[0].1 : nil }
  }

  // Unbundled Swift executables often default to English even on a Chinese Mac.
  // Request the user's preferred languages explicitly for each app's InfoPlist.
  nonisolated static func appName(_ bundle: Bundle, fallback: String) -> String {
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

  private func matches(_ name: String) -> [InstalledApp] {
    if name == "浏览器" { return defaultBrowser().map { [$0] } ?? [] }
    return InstalledApp.matches(name, in: apps)
  }

  func alternatives(for name: String) -> [String]? {
    let found = matches(name)
    if found.count == 1 { return nil }
    if found.isEmpty { return InstalledApp.suggestions(name, in: apps) }
    return Array(Set(found.map(\.title)).sorted().prefix(5))
  }

  func attr(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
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

  // Keep the file identity local so a tab switch cannot reuse a document approval.
  private func document(_ window: AXUIElement) -> String? {
    guard let value = attr(window, "AXDocument") as? String,
      value.hasPrefix("file:") || value.hasPrefix("/") else { return nil }
    return value
  }

  private func front(_ app: NSRunningApplication) -> Window? {
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 0.15)
    guard let window = focused(root) else { return nil }
    return Window(app: app, root: root, window: window, file: document(window))
  }

  private func check(_ window: Window) throws {
    guard !shouldStop(), !window.app.isTerminated,
      NSWorkspace.shared.frontmostApplication?.processIdentifier == window.app.processIdentifier,
      focused(window.root) == window.window, document(window.window) == window.file
    else { throw Failure("窗口、文档或焦点已变化，已停止") }
  }

  nonisolated static func protectedField(_ subrole: String, label: String) -> Bool {
    let key = (subrole + label).lowercased().filter { !$0.isWhitespace }
    return ["secure", "password", "passcode", "密码", "验证码", "密钥", "token", "secret", "one-timecode", "onetimecode", "api_key", "apikey"]
      .contains(where: key.contains)
  }

  enum Effect: String {
    case other
    case fileChange = "file_change"
    case sendMessage = "send_message"
    case sendEmail = "send_email"

    var reason: String {
      switch self {
      case .other: return ""
      case .fileChange: return "修改或删除文件"
      case .sendMessage: return "发送社交消息"
      case .sendEmail: return "发送邮件"
      }
    }
  }

  static func decodeEffect(_ plan: Plan, _ args: [String: Any]) throws -> Effect {
    if case .open = plan { return .other }
    if case .close = plan { return .other }
    guard let raw = args["effect"] as? String, let effect = Effect(rawValue: raw) else {
      throw Failure("缺少有效的操作类型 effect")
    }
    return effect
  }

  // Independently check explicit AX actions
  // locally, without inspecting the user's words, search query or draft text.
  static func confirmation(_ plan: Plan, declared: Effect, controls: [String: Control],
                           document: Bool, finder: Bool) -> Effect {
    if declared != .other { return declared }
    let targets: [String]
    switch plan {
    case .open, .close, .select: return .other
    case .press(let ids): targets = ids
    case .move(let id, _):
      if document || finder { return .fileChange }
      targets = [id]
    case .setValue(let id, _), .confirm(let id): targets = [id]
    }
    for id in targets {
      guard let item = controls[id], item.subrole != "AXSearchField" else { continue }
      if case .setValue = plan {
        if (document && item.role == "AXTextArea") || (finder && item.role == "AXTextField") {
          return .fileChange
        }
        continue
      }
      // A result row or link can have the same title as a command.
      if ["AXRow", "AXLink", "AXStaticText"].contains(item.role) { continue }
      let names = Set(([item.label] + item.hints).map {
        $0.precomposedStringWithCompatibilityMapping.lowercased()
          .trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ".")))
      })
      if !names.isDisjoint(with: ["发送邮件", "发送电子邮件", "send email", "send mail"]) { return .sendEmail }
      if !names.isDisjoint(with: ["发送", "发送消息", "发送信息", "发送评论", "发布评论", "发送私信",
                                   "send", "send message", "post comment", "sendbutton"]) { return .sendMessage }
      if case .confirm = plan, !names.isDisjoint(with: ["消息", "信息", "message", "imessage", "输入消息"]) {
        return .sendMessage
      }
      if !names.isDisjoint(with: ["移到废纸篓", "移至废纸篓", "清倒废纸篓", "删除文件", "替换文件", "保存文件",
                                   "move to trash", "empty trash", "delete file", "replace file", "save file"]) {
        return .fileChange
      }
      if (document || finder) && !names.isDisjoint(with: ["保存", "删除", "替换", "重命名", "移走", "还原",
                                                          "save", "delete", "replace", "rename", "move", "revert"]) {
        return .fileChange
      }
    }
    return .other
  }

  func canAutoPerform(_ plan: Plan) -> Bool {
    proposed == plan && effect == .other && !shouldStop()
  }

  private func writable(_ node: AXUIElement, _ attribute: String) -> Bool {
    var result = DarwinBoolean(false)
    return AXUIElementIsAttributeSettable(node, attribute as CFString, &result) == .success && result.boolValue
  }

  private func actionNames(_ node: AXUIElement) -> [String] {
    var raw: CFArray?
    AXUIElementCopyActionNames(node, &raw)
    return raw as? [String] ?? []
  }

  private func position(_ node: AXUIElement) -> CGPoint? {
    var point = CGPoint.zero
    guard let value = attr(node, "AXPosition"), CFGetTypeID(value) == AXValueGetTypeID(),
      AXValueGetValue(value as! AXValue, .cgPoint, &point), point.x.isFinite, point.y.isFinite else { return nil }
    return point
  }

  private func info(_ node: AXUIElement, role: String) -> Control? {
    let subrole = attr(node, "AXSubrole") as? String ?? ""
    let editor = ["AXTextField", "AXTextArea", "AXComboBox"].contains(role)
    if Self.protectedField(subrole, label: "") { return nil }
    let keys = editor ? ["AXDescription", "AXPlaceholderValue", "AXTitle"] :
      (role == "AXStaticText" ? ["AXValue", "AXDescription", "AXTitle"] : ["AXDescription", "AXTitle"])
    let labels = keys.compactMap { attr(node, $0) as? String }.filter { !$0.isEmpty }
    guard !Self.protectedField(subrole, label: labels.joined(separator: " ")) else { return nil }
    let label = String((labels.first ?? (subrole == "AXCloseButton" ? "关闭窗口" : "")).prefix(160)).split(whereSeparator: { $0.isNewline }).joined(separator: " ")
    var actions: [String] = []
    var usesReturn = false
    if attr(node, "AXEnabled") as? Bool != false {
      let supported = actionNames(node)
      if editor && writable(node, "AXValue") { actions.append("set_value") }
      if editor && supported.contains("AXConfirm") {
        actions.append("confirm")
      } else if actions.contains("set_value") && canReturn(node, role: role) {
        usesReturn = true
        actions.append("confirm")
      }
      if supported.contains("AXPress") && !editor { actions.append("press") }
      if !editor && !label.isEmpty {
        for direction in Direction.allCases where direction.native(in: supported) != nil {
          actions.append(direction.action)
        }
      }
      if writable(node, "AXSelected") { actions.append("select") }
    }
    guard !actions.isEmpty || !label.isEmpty else { return nil }
    let hints = actions.isEmpty ? [] : (labels + ["AXHelp", "AXIdentifier"].compactMap {
      attr(node, $0) as? String
    }).filter { !$0.isEmpty && $0.utf8.count <= 120 }
    return Control(role: role, subrole: subrole, label: label, actions: actions,
                   hints: hints, usesReturn: usesReturn)
  }

  // Read a bounded window tree. Never export editor values, secure controls or AX handles.
  private func scan(_ window: Window) throws -> [String: Any] {
    try check(window)
    Self.serial += 1
    let prefix = "n\(Self.serial)_"
    var queue: [(AXUIElement, String?)] = [(window.window, nil)]
    // Some windows expose the close button only as an attribute.
    if let close = element(window.window, "AXCloseButton") { queue.append((close, nil)) }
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
        if control.usesReturn { row["confirm_via"] = "return" }
        if control.actions.contains("confirm"), attr(node, "AXFocused") as? Bool == true {
          row["focused"] = true
        }
        if let parent { row["parent"] = parent }
        if let selected = attr(node, "AXSelected") as? Bool { row["selected"] = selected }
        if Direction.allCases.contains(where: { control.actions.contains($0.action) }),
          let point = position(node) {
          moveRows.append(MoveRow(id: id, label: control.label, role: role, snapshotIndex: rows.count, point: point))
        }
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
    // AX tree traversal need not match visual order. Export only relative positions.
    moveRows.sort { $0.point.y < $1.point.y }
    let columns = Dictionary(grouping: moveRows, by: \.column)
    for (group, key) in columns.keys.sorted().enumerated() {
      for (index, item) in columns[key, default: []].enumerated() {
        rows[item.snapshotIndex]["move_group"] = group + 1
        rows[item.snapshotIndex]["order"] = index + 1
      }
    }
    if !truncated {
      for (name, element) in Self.unique(names) {
        elements[name] = element
      }
    }
    try check(window)
    return ["app": window.app.localizedName ?? "", "controls": rows, "truncated": truncated,
            "title": attr(window.window, "AXTitle") as? String ?? ""]
  }

  func capture(includeApps: Bool = true, expectedPID: pid_t? = nil, inventory: [InstalledApp]? = nil,
               allowEmptyWindow: Bool = false) throws -> [String: Any] {
    revision += 1
    proposed = nil
    elements.removeAll()
    moveRows.removeAll()
    apps.removeAll()
    chosenApp = nil
    closing = nil
    guard AXIsProcessTrusted() else { throw Failure("请先授予辅助功能权限") }
    guard !shouldStop() else { throw Failure("已停止") }
    origin = NSWorkspace.shared.frontmostApplication
    processID = origin?.processIdentifier
    if let expectedPID, expectedPID != processID { throw Failure("前台应用已变化，已停止读取") }
    target = origin.flatMap(front)
    if includeApps {
      apps = inventory ?? InstalledApp.discover()
      for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
        guard let url = app.bundleURL,
          url.deletingLastPathComponent().path == "/System/Library/CoreServices",
          let name = app.localizedName, Self.validName(name), let bundle = app.bundleIdentifier else { continue }
        apps.append(InstalledApp(url: url, bundle: bundle, title: name))
      }
      return ["apps": apps.map(\.title).sorted()]
    }
    if allowEmptyWindow && target == nil { return ["controls": []] }
    guard let target else { throw Failure("没有可读取的前台窗口") }
    return try scan(target)
  }

  func checkSnapshot() throws {
    guard !shouldStop(), let origin, !origin.isTerminated,
      NSWorkspace.shared.frontmostApplication?.processIdentifier == origin.processIdentifier
    else { throw Failure("前台应用已变化") }
    if let target { try check(target) }
    else if front(origin) != nil { throw Failure("前台窗口已变化") }
  }

  func loadInventory(_ inventory: [InstalledApp]) {
    apps = inventory
  }

  private func resolve(_ id: String, _ action: String) throws -> Element {
    guard let target else { throw Failure("没有有效的界面快照，旧控件编号已失效") }
    guard let element = elements[id] else { throw Failure("当前快照中找不到该控件") }
    guard element.info.actions.contains(action) else {
      let available = element.info.actions.joined(separator: ", ")
      throw Failure("控件不支持 " + action + "，可用操作为 " + (available.isEmpty ? "无" : available))
    }
    try check(target)
    let node = element.node
    guard let role = attr(node, "AXRole") as? String else { throw Failure("无法读取原控件") }
    guard attr(node, "AXHidden") as? Bool != true else { throw Failure("原控件已隐藏") }
    guard info(node, role: role) == element.info else { throw Failure("控件属性或可用操作已变化") }
    guard let owner = attr(node, "AXWindow"), CFEqual(owner, target.window) else {
      throw Failure("无法核实控件仍属于原窗口")
    }
    return element
  }

  func describe(_ plan: Plan, effect declared: Effect = .other) throws -> String {
    proposed = nil
    let message: String
    func label(_ id: String, _ action: String) throws -> String {
      let info = try resolve(id, action).info
      return info.label.isEmpty ? info.role + " " + id : info.label
    }
    switch plan {
    case .open(let name):
      let found = matches(name)
      guard let app = found.first else { throw Failure("未找到本机应用「" + name + "」") }
      guard found.count == 1 else { throw Failure("存在多个匹配应用，请指定完整名称") }
      chosenApp = app
      message = "打开「" + app.title + "」"
    case .close(let name):
      let running = NSWorkspace.shared.runningApplications.filter {
        $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != getpid()
      }
      let available = running.compactMap { app -> InstalledApp? in
        guard let url = app.bundleURL, let id = app.bundleIdentifier, let label = app.localizedName else { return nil }
        return InstalledApp(url: url, bundle: id, title: label)
      }
      let found = InstalledApp.matches(name, in: available)
      guard found.count == 1, let match = found.first,
        let app = running.first(where: { $0.bundleURL == match.url && $0.bundleIdentifier == match.bundle })
      else { throw Failure(found.isEmpty ? "未找到正在运行的指定应用" : "多个应用匹配，无法确定关闭目标") }
      closing = app
      message = "关闭「" + match.title + "」"
    case .press(let ids):
      guard (1...48).contains(ids.count) else { throw Failure("按钮数量无效") }
      message = "按下 " + (try ids.map { try label($0, "press") }).joined(separator: " → ")
    case .move(let id, let direction):
      message = try direction.title + "「" + label(id, direction.action) + "」"
    case .setValue(let id, let text):
      message = try "在「" + label(id, "set_value") + "」填写「" + text + "」"
    case .select(let id):
      message = try "选择「" + label(id, "select") + "」"
    case .confirm(let id):
      let field = try resolve(id, "confirm").info
      message = field.usesReturn ? "在「" + field.label + "」按回车" : "确认「" + field.label + "」的输入"
    }
    effect = Self.confirmation(plan, declared: declared, controls: elements.mapValues { $0.info },
                               document: target?.file != nil, finder: target?.app.bundleIdentifier == "com.apple.finder")
    proposed = plan
    if case .open = plan { return message }
    if case .close = plan { return message }
    let prefix = effect == .other ? "" : effect.reason + " · "
    return prefix + (target?.app.localizedName ?? "当前应用") + " · " + message
  }

  func perform(_ plan: Plan, approved: Bool = false) async throws -> String {
    guard !shouldStop(), proposed == plan else { throw Failure("当前操作已失效") }
    guard approved || effect == .other else { throw Failure("本次操作需要确认") }
    proposed = nil
    let token = revision
    try Task.checkCancellation()
    switch plan {
    case .setValue, .confirm: break
    default: recent.clear()
    }
    switch plan {
    case .open(let name):
      guard let origin, !origin.isTerminated,
        NSWorkspace.shared.frontmostApplication?.processIdentifier == origin.processIdentifier
      else { throw Failure("前台应用已变化，请重新发出指令") }
      if let target { try check(target) }
      guard let app = chosenApp, app.url.standardizedFileURL.path == app.url.resolvingSymlinksInPath().path,
        Bundle(url: app.url)?.bundleIdentifier == app.bundle,
        try app.url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
      else { throw Failure("应用已变化") }
      if name == "浏览器", defaultBrowser()?.url != app.url { throw Failure("默认浏览器已变化") }
      try await launchInSpotlight(app, token: token)
      for _ in 0..<70 {
        try await Task.sleep(nanoseconds: 70_000_000)
        guard !shouldStop(), token == revision else { throw Failure("已停止") }
        if let active = NSWorkspace.shared.frontmostApplication,
          active.bundleIdentifier == app.bundle,
          active.bundleURL?.standardizedFileURL.path == app.url.standardizedFileURL.path,
          front(active) != nil {
          processID = active.processIdentifier
          return "已打开「" + app.title + "」"
        }
      }
      throw Failure("未检测到应用的前台窗口")
    case .close:
      guard let app = closing, !app.isTerminated, app.terminate() else {
        throw Failure("应用未接受正常退出请求")
      }
      processID = nil
      for _ in 0..<40 {
        try await Task.sleep(nanoseconds: 75_000_000)
        guard !shouldStop(), token == revision else { throw Failure("已停止") }
        if app.isTerminated { return "已关闭「" + (app.localizedName ?? "应用") + "」" }
      }
      throw Failure("退出尚未完成，请检查保存提示或未关闭的窗口，不要强制退出")
    case .press(let ids):
      var labels = [String]()
      for id in ids {
        try Task.checkCancellation()
        guard token == revision, target != nil else { throw Failure("已停止") }
        let item = try resolve(id, "press")
        guard AXUIElementPerformAction(item.node, kAXPressAction as CFString) == .success
        else { throw Failure("无法按下目标按钮") }
        labels.append(item.info.label)
        onPressed(item.info.label)
        if item.info.subrole == "AXCloseButton" { processID = nil }
        // AXPress is synchronous. Yield between controls for cancellation.
        if labels.count < ids.count { try await Task.sleep(nanoseconds: 15_000_000) }
      }
      return "已按下 " + labels.joined(separator: " → ")
    case .move(let id, let direction):
      return try await move(id, direction, token: token)
    case .setValue(let id, let text):
      let item = try resolve(id, "set_value")
      if writable(item.node, "AXFocused") {
        _ = AXUIElementSetAttributeValue(item.node, kAXFocusedAttribute as CFString, kCFBooleanTrue)
      }
      let field = try resolve(id, "set_value")
      recent.clear()
      guard AXUIElementSetAttributeValue(field.node, kAXValueAttribute as CFString, text as CFString) == .success
      else { throw Failure("应用不接受 AXValue 写入") }
      if let target, ["AXTextField", "AXComboBox"].contains(field.info.role) {
        recent.field = (field.node, target.window, text, ProcessInfo.processInfo.systemUptime)
      }
      return "已填写「" + item.info.label + "」"
    case .select(let id):
      let item = try resolve(id, "select")
      guard AXUIElementSetAttributeValue(item.node, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success
      else { throw Failure("应用未接受选择") }
      return "已选择「" + item.info.label + "」"
    case .confirm(let id):
      defer { recent.clear() }
      let item = try resolve(id, "confirm")
      if item.info.usesReturn {
        var pid: pid_t = 0
        guard let target, AXUIElementGetPid(item.node, &pid) == .success, pid == target.app.processIdentifier,
          let down = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: false),
          canReturn(item.node, role: item.info.role)
        else { throw Failure("焦点或输入内容已变化，未发送回车") }
        try check(target)
        for event in [down, up] {
          event.flags = []
          event.postToPid(pid)
        }
        return "已向「" + item.info.label + "」发送一次回车，请读取界面核实结果，不要重复提交"
      }
      guard AXUIElementPerformAction(item.node, kAXConfirmAction as CFString) == .success
      else { throw Failure("应用未接受确认") }
      return "已确认输入"
    }
  }

  private func move(_ id: String, _ direction: Direction, token: Int) async throws -> String {
    let item = try resolve(id, direction.action)
    guard let window = target, let row = moveRows.first(where: { $0.id == id }),
      position(item.node) == row.point else { throw Failure("无法核实原位置，请重新读取界面") }
    let column = moveRows.filter { $0.column == row.column }
    guard let index = column.firstIndex(where: { $0.id == id }),
      Set(column.map(\.point.y)).count == column.count,
      let expected = direction.reordered(column.map(\.label), at: index),
      let native = direction.native(in: actionNames(item.node))
    else { throw Failure("缺少相邻项、项目重名或方向不可用，请重新读取界面") }
    let neighbor = column[index + (direction == .up ? -1 : 1)]
    guard let adjacent = elements[neighbor.id], position(adjacent.node) == neighbor.point,
      info(adjacent.node, role: neighbor.role) == adjacent.info,
      attr(adjacent.node, "AXHidden") as? Bool != true,
      element(adjacent.node, "AXWindow") == window.window
    else { throw Failure("相邻项已变化，请重新读取界面") }
    try check(window)
    guard AXUIElementPerformAction(item.node, native as CFString) == .success
    else { throw Failure("应用未接受移动操作，请重新读取界面") }

    // Only observe during animation. Retrying a successful action could move twice.
    for delay in [150, 250, 400] {
      try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
      guard revision == token else { throw Failure("已停止") }
      try check(window)
      let fresh = AXCatalog()
      _ = try fresh.scan(window)
      let after = fresh.moveRows.filter { $0.column == row.column }
      if after.map(\.label) == expected, Set(after.map(\.point.y)).count == after.count {
        return "已核实" + direction.title + "「" + row.label + "」，当前顺序 " + expected.joined(separator: " → ")
      }
    }
    throw Failure("系统已接收移动，但未核实预期顺序。请重新读取界面，先核实再决定下一步")
  }
}

// Spotlight owns the search UI, but on newer macOS versions its host is Siri AI.
// Do not submit arbitrary search results or send text to the system-wide focus.
private extension AXCatalog {
  func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
    guard let value = attr(node, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
  }

  func spotlightField() -> AXUIElement? {
    guard let field = element(AXUIElementCreateSystemWide(), "AXFocusedUIElement"),
      attr(field, "AXIdentifier") as? String == "SpotlightSearchField",
      attr(field, "AXSubrole") as? String == "AXSearchField" else { return nil }
    var pid: pid_t = 0
    guard AXUIElementGetPid(field, &pid) == .success,
      let host = NSRunningApplication(processIdentifier: pid),
      ["com.apple.campo", "com.apple.Spotlight"].contains(host.bundleIdentifier ?? ""),
      host.bundleURL?.path.hasPrefix("/System/") == true else { return nil }
    return field
  }

  func spotlightSelection(_ field: AXUIElement, _ app: InstalledApp) -> Bool {
    guard let window = element(field, "AXWindow") else { return false }
    var queue = [window], index = 0
    while index < queue.count && index < 90 {
      let node = queue[index]
      index += 1
      if attr(node, "AXSelected") as? Bool == true,
         attr(node, "AXRole") as? String == "AXCell" {
        let identifier = attr(node, "AXIdentifier") as? String ?? ""
        let children = attr(node, "AXChildren") as? [AXUIElement] ?? []
        guard let text = children.first(where: { attr($0, "AXRole") as? String == "AXStaticText" }),
              let label = attr(text, "AXValue") as? String else { return false }
        return app.matchesSpotlightSelection(identifier: identifier, title: label)
      }
      if let children = attr(node, "AXChildren") as? [AXUIElement] {
        queue.append(contentsOf: children.prefix(max(0, 100 - queue.count)))
      }
    }
    return false
  }

  func launchInSpotlight(_ app: InstalledApp, token: Int) async throws {
    func pause(_ ms: UInt64) async throws {
      try await Task.sleep(nanoseconds: ms * 1_000_000)
      guard token == revision, !shouldStop() else { throw Failure("已停止") }
    }
    if spotlightField() == nil {
      guard CGPreflightPostEventAccess(),
        let down = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true),
        let up = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: false)
      else { throw Failure("无法调用聚焦搜索，请检查辅助功能权限") }
      for event in [down, up] {
        event.flags = .maskCommand
        event.post(tap: .cghidEventTap)
      }
    }
    for _ in 0..<30 {
      if spotlightField() != nil { break }
      try await pause(60)
    }
    guard let field = spotlightField() else { throw Failure("没有检测到聚焦搜索框，请检查 ⌘ 空格快捷键") }
    guard let bundle = Bundle(url: app.url) else { throw Failure("应用已变化") }
    let query = Self.appName(bundle, fallback: app.url.deletingPathExtension().lastPathComponent)
    guard !query.isEmpty else { throw Failure("无法确定聚焦搜索名称") }
    try await pause(180)
    guard spotlightField() == field, writable(field, "AXValue"),
      AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, query as CFString) == .success
    else { throw Failure("聚焦搜索框不可用") }
    try await pause(450)
    for _ in 0..<24 {
      guard spotlightField() == field, attr(field, "AXValue") as? String == query
      else { throw Failure("聚焦搜索已失去焦点或查询已变化") }
      if spotlightSelection(field, app) {
        try await pause(300)
        guard spotlightField() == field, attr(field, "AXValue") as? String == query,
          spotlightSelection(field, app), !shouldStop() else { throw Failure("聚焦选中项已变化") }
        // AXConfirm can report success without activating the selected result.
        // Send Return only to the verified Spotlight process.
        var pid: pid_t = 0
        guard AXUIElementGetPid(field, &pid) == .success,
          let down = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: false),
          spotlightField() == field else { throw Failure("聚焦未接受打开请求") }
        for event in [down, up] {
          event.flags = []
          event.postToPid(pid)
        }
        return
      }
      try await pause(110)
    }
    throw Failure("聚焦未选中匹配的应用，未提交搜索")
  }
}
