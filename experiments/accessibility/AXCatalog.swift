import AppKit
import ApplicationServices

/// One proposal belongs to one capture. The caller presents describe() for approval
/// and only passes that same string to perform() after the user explicitly agrees.
@MainActor
final class AXCatalog {
  var shouldStop: () -> Bool = { false }
  var onPressed: (String) -> Void = { _ in }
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
  }
  enum Plan: Equatable {
    case open(String)
    case press([String])
  }
  private var target: Window?
  private var apps: [String: App] = [:]
  private var buttons: [String: Button] = [:]
  private var revision = 0
  private var proposed: String?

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

  static func parse(_ plan: String, apps: Set<String>, buttons: Set<String>) throws -> Plan {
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
        var children: CFArray?
        let status = AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0,
                                                   361 - queue.count, &children)
        if status == .success { queue += children as? [AXUIElement] ?? [] }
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
      items.append((label, Button(node: node, role: role)))
    }
    return Self.unique(items)
  }

  func capture(includeApps: Bool = true) throws -> [String: Any] {
    revision += 1
    proposed = nil
    target = nil
    buttons = [:]
    apps = [:]
    guard AXIsProcessTrusted() else { throw Failure("请先授予辅助功能权限") }
    guard !shouldStop() else { throw Failure("已停止") }
    if includeApps { apps = installed() }
    let app = NSWorkspace.shared.frontmostApplication
    target = app.flatMap(front)
    if let target { buttons = (try? scan(target)) ?? [:] }
    return ["app": app?.localizedName ?? "", "apps": apps.keys.sorted(), "buttons": buttons.keys.sorted()]
  }

  private func validated(_ plan: String) throws -> Plan {
    try Self.parse(plan, apps: Set(apps.keys), buttons: Set(buttons.keys))
  }

  func describe(_ plan: String) throws -> String {
    proposed = nil
    let message: String
    switch try validated(plan) {
    case .open(let name): message = "打开「" + name + "」"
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
    proposed = nil
    let token = revision
    switch try validated(plan) {
    case .open(let name):
      guard let app = apps[name], Bundle(url: app.url)?.bundleIdentifier == app.bundle,
        try app.url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
      else { throw Failure("应用已变化") }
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
          before.role == current.role else { throw Failure("按钮已变化或不再唯一：" + name) }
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
