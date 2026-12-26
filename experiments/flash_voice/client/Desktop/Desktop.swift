import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Visual actions are bound to one target window and one specific image.
/// AX is used for local safety checks only, never for planning or coordinates.
@MainActor final class Desktop {
  typealias Approval = (String) async -> Bool

  static func diagnostic(_ result: Packet) -> String {
    if result["denied"] as? Bool == true { return "denied" }
    if result["ok"] as? Bool != true {
      let reason = result["error"] as? String ?? ""
      if reason.hasPrefix("未找到应用") { return "app-not-found" }
      if reason.hasPrefix("应用名不唯一") { return "ambiguous-app" }
      if reason.contains("没有可操作的前台窗口") { return "no-window" }
      if reason.contains("未响应窗口查询") { return "app-unresponsive" }
      if reason.hasPrefix("已找到应用，但系统未能打开") { return "launch-failed" }
      if reason.contains("切换到其他窗口") { return "different-window" }
      if reason.contains("前台应用已改变") { return "different-app" }
      if reason.contains("按键或拖动") || reason.contains("鼠标移动或按键") { return "user-input" }
      if reason.contains("遮挡") { return "obstructed" }
      if reason.contains("敏感输入区域") { return "protected-control" }
      if reason.contains("绘图区") { return "canvas-guard" }
      return "stopped"
    }
    if result["executed"] as? Bool == false { return "not-executed" }
    if result["penMenu"] as? Bool == true { return "pen-menu" }
    if result["popup"] as? Bool == true { return "popup" }
    if result["ink"] as? Bool == false { return "unverified-ink" }
    if result["drawn"] as? Int == 0 { return "no-strokes" }
    return result["unchanged"] as? Bool == true ? "unchanged" : "ok"
  }

  struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
  }

  struct Action {
    let frame: Int
    let effect: AXCatalog.Effect
    var x = 0, y = 0, factor = 1, lines = 0
    var dx = 0, dy = 0
    var route: [(Int, Int)] = []
    var text = ""
    var replace = false

    init(_ name: String, _ args: Packet) throws {
      func number(_ key: String) throws -> Int {
        guard let raw = args[key] as? NSNumber, CFGetTypeID(raw) != CFBooleanGetTypeID(),
          let value = raw as? Int
        else { throw Failure("缺少整数参数 " + key) }
        return value
      }
      frame = try number("frame")
      guard frame > 0, ["click", "type", "return", "zoom", "scroll", "draw", "drag_window", "move"].contains(name)
      else { throw Failure("无效的截图编号或桌面动作") }
      if ["click", "scroll", "zoom", "drag_window"].contains(name) {
        x = try number("x")
        y = try number("y")
        guard (0...999).contains(x), (0...999).contains(y) else { throw Failure("落点超出当前截图") }
      }
      if name == "drag_window" {
        dx = try number("dx")
        dy = try number("dy")
        effect = .other
        return
      }
      if name == "move" {
        guard let points = args["route"] as? [[NSNumber]], (2...74).contains(points.count)
        else { throw Failure("鼠标路线长度无效") }
        for pair in points {
          guard pair.count == 2, pair.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() }),
            let x = pair[0] as? Int, let y = pair[1] as? Int, (0...999).contains(x), (0...999).contains(y)
          else { throw Failure("鼠标路线坐标无效") }
          route.append((x,y))
        }
        effect = .other
        return
      }
      if name == "zoom" {
        factor = try number("factor")
        guard (2...8).contains(factor) else { throw Failure("请选择放大 2 到 8 倍") }
        effect = .other
        return
      }
      if name == "scroll" {
        lines = try number("lines")
        guard (-8...8).contains(lines), lines != 0 else { throw Failure("每次可上下滚动 1 到 8 行") }
        effect = .other
        return
      }
      guard let declared = args["effect"] as? String, declared != "other",
        let effect = AXCatalog.Effect(rawValue: declared == "ordinary" ? "other" : declared)
      else { throw Failure("无效的操作类型") }
      self.effect = effect
      if name == "type" {
        guard let value = args["text"] as? String, (1...512).contains(value.utf16.count),
          value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
          let replace = args["replace"] as? Bool
        else { throw Failure("仅可输入不含控制键的单行文字") }
        text = value
        self.replace = replace
      }
    }
  }

  var allowedBundle: String?
  var allowedRegion: [Int]?
  private var vision: WindowVision?
  var drawingProgress: (Int, Int) -> Void = { _, _ in }
  private var owner: NSRunningApplication?
  private var lastClick: CGPoint?
  private var capturedFocus: AXUIElement?
  private var document: String?
  private var recent: (node: AXUIElement, field: Field)?
  private let catalog = AXCatalog()

  static func allowed(_ bundle: String) -> Bool {
    let blocked = [
      "com.apple.Terminal", "com.googlecode.iterm2", "com.apple.ScriptEditor2",
      "com.apple.keychainaccess", "com.apple.Passwords", "com.apple.systempreferences",
      "com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox", "com.microsoft.edgemac",
    ]
    return !bundle.isEmpty && bundle != Bundle.main.bundleIdentifier
      && !blocked.contains(where: { bundle == $0 || bundle.hasPrefix($0 + ".") })
  }

  // Use local field metadata, never the task, text being typed or a model's
  // description of the target, to distinguish a search from a submission.
  static func isSearchField(_ info: AXCatalog.Control) -> Bool {
    guard ["AXTextField", "AXComboBox"].contains(info.role) else { return false }
    if info.subrole == "AXSearchField" { return true }
    let names = ["search", "searchfield", "search field", "搜索", "搜索框", "搜索城市", "搜索位置"]
    return info.hints.contains {
      names.contains($0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(
        CharacterSet(charactersIn: ".…"))))
    }
  }

  func run(_ name: String, args: Packet, approve: Approval) async throws -> Packet {
    try Task.checkCancellation()
    if name == "start" {
      try await start(args)
      vision?.allowedRegion = allowedRegion
    }
    guard let owner, !owner.isTerminated, let vision else { throw Failure("请先连接目标窗口") }
    if name == "start" || name == "read" {
      if name == "read" {
        try await Task.sleep(for: .milliseconds(300))
        if args["returnToWindow"] as? Bool == true {
          if vision.canDismiss {
            try checkInput()
            try vision.verifyMenu()
            try keyboard(pid: owner.processIdentifier, key: CGKeyCode(kVK_Escape))
            try await Task.sleep(for: .milliseconds(290))
          } else {
            try vision.returnFromPalette()
          }
        }
      }
      return try await snapshot(comparing: name == "read")
    }
    do {
      if name == "focus" {
        guard let id = args["frame"] as? Int, id == vision.frame,
          let edges = args["edges"] as? [NSNumber], edges.allSatisfy({
            CFGetTypeID($0) != CFBooleanGetTypeID() && $0 as? Int != nil
          }) else { throw Failure("无效的区域或截图已失效") }
        return try vision.focus(edges.isEmpty ? nil : edges.map(\.intValue))
      }
      let action = try Action(name, args)
      guard action.frame == vision.frame else { throw Failure("截图已失效，未操作") }
      if name == "move" || name == "drag_window" {
        return try await movePointer(name, action, owner: owner, vision: vision)
      }
      if name == "draw" {
        let batch = try StrokeBatch(args, in: vision.view)
        return try await draw(batch, effect: action.effect, owner: owner, vision: vision, approve: approve)
      }
      return try await perform(name, action, owner: owner, vision: vision, approve: approve)
    } catch is WindowVision.Changed where name != "type" {
      recent = nil
      lastClick = nil
      var updated = try await snapshot()
      updated["executed"] = false
      if name == "draw" { updated["drawn"] = 0 }
      updated["receipt"] = "布局已变化，本次动作未执行。已刷新截图，按新图重新定位。"
      return updated
    }
  }

  // Recover only before any input was dispatched. A failed guard after
  // mouse-down or typing must never be treated as permission to retry.
  private func refreshWithoutInput(_ reason: String) async throws -> Packet {
    recent = nil
    lastClick = nil
    var result = try await snapshot()
    result["executed"] = false
    result["receipt"] = reason
    return result
  }

  private func movePointer(_ name: String, _ action: Action, owner: NSRunningApplication,
                           vision: WindowVision) async throws -> Packet {
    try checkInput()
    let original = try vision.check()
    let dragging = name == "drag_window"
    let path: [CGPoint]
    if dragging {
      // Use a common integer Quartz anchor for mouse-down and mouse-up.
      // Fractional starts can be rounded differently by the window server.
      let pixel = vision.view.point(action.x, action.y)
      let start = CGPoint(x: pixel.x.rounded(), y: pixel.y.rounded())
      let target = try guardTarget(owner, at: start)
      guard !vision.showingPopup,
        let space = WindowSpace.current(original),
        start.y - original.minY >= 4, start.y - original.minY <= 38,
        start.x - original.minX > 74, original.maxX - start.x > 10,
        ["AXWindow", "AXToolbar", "AXGroup", "AXStaticText", "AXTitleBar"].contains(target.info.role)
      else {
        var retry = try await refreshWithoutInput("起点不在可拖动的标题栏空白处，未按下鼠标。请放大窗口顶部，避开按钮和图标，在空白处重新选点。")
        if let width = retry["width"] as? Int, let height = retry["height"] as? Int,
          let gap = vision.dragHint(excluding: start, width: width, height: height) {
          retry["receipt"] = "原位置不可拖动，未按下鼠标。新图的标题栏候选空隙中心像素 x=\(gap[0]), y=\(gap[1])，核实空白后可在此拖动。"
        }
        return retry
      }
      path = try space.dragPath(from: start, dx: action.dx, dy: action.dy)
    } else {
      path = action.route.map { vision.view.point($0.0, $0.1) }
      for point in path {
        try vision.check(at: point)
        _ = try guardTarget(owner, at: point)
      }
    }
    recent = nil
    lastClick = nil
    try await Pointer.move(path, in: vision, dragging: dragging)
    try await Task.sleep(for: .milliseconds(300))
    var result = try await snapshot()
    if dragging {
      let end = try vision.check()
      let dx = Int((end.minX-original.minX).rounded()), dy = Int((end.minY-original.minY).rounded())
      guard !vision.showingPopup, end.size == original.size, dx != 0 || dy != 0 else {
        throw Failure("未核实窗口位置变化，已停止拖动")
      }
      result["movedX"] = dx
      result["movedY"] = dy
      result["receipt"] = "窗口实际移动了横向 \(dx)、纵向 \(dy) 屏幕点，请按新图核对位置。"
    } else {
      result["receipt"] = "鼠标已沿规划路线移动到终点，未按下鼠标。"
    }
    return result
  }

  private func draw(
    _ batch: StrokeBatch, effect: AXCatalog.Effect, owner: NSRunningApplication,
    vision: WindowVision, approve: Approval
  ) async throws -> Packet {
    let attachment = vision.largeSheet && !vision.penMenu
    guard (!vision.showingPopup || attachment), owner.bundleIdentifier != "com.apple.finder",
      effect == .other || effect == .fileChange
    else { throw Failure("请先切到绘画应用的画布") }
    let blocked = ["AXButton", "AXMenuButton", "AXMenuItem", "AXLink", "AXCheckBox", "AXSlider",
                   "AXScrollBar", "AXTextArea", "AXTextField", "AXComboBox", "AXToolbar", "AXRow"]
    let surface = DrawingSurfaceGuard(owner)
    var canvas: AXUIElement?
    func checkStart(_ point: CGPoint) throws {
      try checkInput()
      try vision.check(at: point)
      let target = try guardTarget(owner, at: point)
      if target.info.role == "AXTextArea", let editor = target.node, !vision.showingPopup {
        guard (canvas == nil || canvas == editor), surface.allowsInk(in: editor, paths: batch.paths)
        else { throw Failure("未核实画笔或绘图区边界，未继续落笔") }
        canvas = editor
        return
      }
      guard !blocked.contains(target.info.role) else { throw Failure("绘图区包含控件，请重新选择空白画布") }
    }
    try checkStart(batch.paths[0][0])
    let covered = vision.obstructions()
    if batch.paths.joined().contains(where: { point in covered.contains { $0.contains(point) } }) {
      var result = try await snapshot()
      result["drawn"] = 0
      result["receipt"] = "部分轨迹被浮窗遮挡，未落笔。请在未遮挡的画布空白处重新选取绘图区。"
      return result
    }
    if attachment || document != nil || effect == .fileChange {
      guard await approve("在「\(owner.localizedName ?? "当前应用")」的文档上绘制 \(batch.paths.count) 笔？")
      else { return Self.denied }
    }
    lastClick = nil
    recent = nil
    try await batch.draw(in: vision, checkStart: checkStart, progress: drawingProgress)
    try await Task.sleep(for: .milliseconds(220))
    do {
      var result = try await snapshot(comparing: true, strokes: batch.paths)
      let matched = result["matchedStrokes"] as? Int ?? 0
      let verified = matched == batch.paths.count
      result["ink"] = verified
      result["drawn"] = batch.paths.count
      result["receipt"] = "已发送 \(batch.paths.count) 笔，沿轨迹检测到 \(matched) 笔变化。" +
        (verified ? "请从新截图核对实际图形。" : "未核实完整落笔，不可报告成功或重画整批。")
      return result
    } catch {
      throw Failure("已发送笔画，无法取得画后截图，请勿重复整批。\(error.localizedDescription)")
    }
  }

  private func perform(
    _ name: String, _ action: Action, owner: NSRunningApplication, vision: WindowVision,
    approve: Approval
  ) async throws -> Packet {
    let point = vision.view.point(action.x, action.y)
    if name == "zoom" { return try vision.zoom(at: point, factor: action.factor) }
    let pointer = name == "click" || name == "scroll"
    try vision.check(at: pointer ? point : nil)
    let target = try guardTarget(owner, at: pointer ? point : nil)
    if !pointer, target.node != capturedFocus {
      return try await refreshWithoutInput("截图后焦点已改变，未输入。请从新图核实焦点。")
    }
    let label = target.info.label
    let plan: AXCatalog.Plan
    switch name {
    case "type": plan = .setValue("target", action.text)
    case "return": plan = .confirm("target")
    default: plan = .press(["target"])
    }
    let effect: AXCatalog.Effect = name == "scroll" ? .other : AXCatalog.confirmation(
      plan, declared: action.effect, controls: ["target": target.info],
      document: document != nil, finder: owner.bundleIdentifier == "com.apple.finder")
    let search = Self.isSearchField(target.info)
    var input: Field?
    var reason = effect.reason
    if name == "type" {
      if let node = target.node,
        ["AXTextField", "AXTextArea", "AXComboBox"].contains(target.info.role)
      {
        input = try? field(node, focused: true)
      }
      if let input {
        if reason.isEmpty && !search
          && (action.replace ? !input.value.isEmpty : input.selection.length > 0)
        {
          reason = "替换已有文字"
        }
      } else {
        guard lastClick != nil, !action.replace,
          !["AXButton", "AXMenuItem", "AXLink", "AXCheckBox"].contains(target.info.role)
        else {
          return try await refreshWithoutInput("无法确认输入目标或选区，未输入。请放大输入区域，避开边缘按钮，在文字区重新定位并检查焦点。")
        }
        reason = "请核对光标位置，无法自动验证输入框" + (reason.isEmpty ? "" : " · " + reason)
      }
    } else if name == "return" {
      guard let recent, recent.node == target.node,
        ["AXTextField", "AXComboBox"].contains(target.info.role),
        try field(recent.node, focused: true) == recent.field
      else { throw Failure("请核实焦点及刚输入的文字，未回车") }
      if reason.isEmpty && !search { reason = "按回车提交" }
    }
    if !reason.isEmpty {
      let detail = name == "type" ? " · " + action.text : ""
      guard await approve(reason + " · " + (owner.localizedName ?? "") + " · " + label + detail)
      else { return Self.denied }
    }
    try Task.checkCancellation()
    let receipt: String
    if pointer {
      recent = nil
      try await vision.verifyTarget(at: point)
      try await mouse(point, lines: action.lines, vision: vision, owner: owner, target: target)
      lastClick = name == "click" ? point : nil
      receipt = name == "click" ? "已在截图目标处单击一次" : "已发送一次滚轮事件，需核实列表位置"
    } else {
      let current = try guardTarget(owner)
      guard target.node == current.node else { throw Failure("输入焦点已改变") }
      try vision.check()
      if name == "return" {
        guard let recent, try field(recent.node, focused: true) == recent.field else {
          throw Failure("输入内容已改变，未回车")
        }
        self.recent = nil
        try keyboard(pid: owner.processIdentifier, key: 36)
        receipt = "已发送一次回车，需核实结果"
      } else if let input, let node = target.node {
        try await type(action, into: node, before: input, owner: owner)
        receipt = "已输入并核对 \(action.text.count) 个字符"
      } else {
        recent = nil
        for chunk in try Self.chunks(action.text) {
          guard try guardTarget(owner).node == target.node else { throw Failure("焦点已改变，已停止输入") }
          try keyboard(pid: owner.processIdentifier, key: 0, text: chunk)
          try await Task.sleep(for: .milliseconds(90))
        }
        receipt = "已发送键盘事件，请从截图核实文字，勿重复输入"
      }
      lastClick = nil
    }
    // Native menu selections can take longer to dismiss than ordinary clicks.
    try await Task.sleep(for: .milliseconds(name == "click" && vision.showingPopup ? 440 : 220))
    do {
      var result = try await snapshot(comparing: name == "click")
      result["receipt"] = receipt
      return result
    } catch {
      return [
        "ok": false, "receipt": receipt, "stopped": true,
        "error": error.localizedDescription + "，请勿重复操作",
      ]
    }
  }

  private func snapshot(comparing: Bool = false, strokes: [[CGPoint]]? = nil) async throws -> Packet {
    guard let vision, let owner else { throw Failure("未连接目标窗口") }
    // A click can move focus between controls as the UI animates. Discard
    // unsettled captures and retry reads only. Compare the stable result to
    // the pre-action image, never to a discarded intermediate capture.
    let baseline = comparing ? vision.reference : nil
    for attempt in 0..<3 {
      let before = try guardTarget(owner)
      var result = try await vision.snapshot(comparingTo: baseline, strokes: strokes)
      let after = try guardTarget(owner)
      if before.node == after.node {
        capturedFocus = after.node
        result["app"] = owner.localizedName ?? ""
        return result
      }
      guard strokes == nil, attempt < 2 else { break }
      try await Task.sleep(for: .milliseconds(150))
    }
    throw Failure("截图时焦点持续变化，已停止")
  }

  private struct LocalTarget {
    let node: AXUIElement?
    let info: AXCatalog.Control
  }

  // Query just the current focus or the hit at the visual coordinate. Custom
  // canvases need no AX child, name, bounds, or press action to be clickable.
  private func guardTarget(_ app: NSRunningApplication, at point: CGPoint? = nil) throws
    -> LocalTarget
  {
    guard !IsSecureEventInputEnabled() else { throw Failure("系统安全输入已开启，已停止截图和操作") }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 0.15)
    func node(_ key: String) -> AXUIElement? {
      guard let raw = catalog.attr(root, key), CFGetTypeID(raw) == AXUIElementGetTypeID() else {
        return nil
      }
      return (raw as! AXUIElement)
    }
    let path = node("AXFocusedWindow").flatMap { catalog.attr($0, "AXDocument") as? String }
    if let document, path != document { throw Failure("文档已改变，已停止") }
    document = path
    var hit: AXUIElement?
    if let point {
      AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit)
    } else {
      hit = node("AXFocusedUIElement")
    }
    func text(_ key: String) -> String {
      guard let hit else { return "" }
      return catalog.attr(hit, key) as? String ?? ""
    }
    let role = text("AXRole")
    let subrole = text("AXSubrole")
    let hints = ["AXTitle", "AXDescription", "AXPlaceholderValue", "AXIdentifier"].map(text).filter
    { !$0.isEmpty }
    guard !AXCatalog.protectedField(role + subrole, label: hints.joined(separator: " ")),
      !hints.contains(where: SurfacePrivacy.protected), !SurfacePrivacy.protected(text("AXHelp")) else {
      throw Failure("敏感输入区域，已停止截图和操作")
    }
    let info = AXCatalog.Control(
      role: role, subrole: subrole,
      label: String((hints.first ?? "当前窗口").prefix(80)), actions: [], hints: hints)
    return LocalTarget(node: hit, info: info)
  }

  static var denied: Packet {
    ["ok": false, "denied": true, "error": "桌面操作未获确认，已停止"]
  }

  private enum Windows { case empty, present, unresponsive, unknown }

  private func windowState(_ app: NSRunningApplication) -> Windows {
    let root = DrawingSurfaceGuard(app).root
    var value: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &value)
    if status == .cannotComplete { return .unresponsive }
    guard status == .success, let windows = value as? [AXUIElement] else { return .unknown }
    return windows.isEmpty ? .empty : .present
  }

  private static let noResponse = Failure("应用未响应窗口查询。请检查应用是否卡住，恢复后重试。")

  private func windowFailure(_ app: NSRunningApplication) -> Failure {
    if app.isTerminated { return Failure("应用已退出，未连接到窗口。") }
    if windowState(app) == .unresponsive { return Self.noResponse }
    return Failure("应用已启动，但没有可操作的前台窗口。请先在应用中打开窗口。")
  }

  // Resolve and bind a window before capturing anything or sending input.
  func start(_ args: Packet) async throws {
    guard owner == nil, let name = args["app"] as? String,
      name.isEmpty || AXCatalog.validName(name),
      let task = args["task"] as? String, (1...2048).contains(task.count)
    else { throw Failure("请指定有效的应用和桌面任务") }
    let missing = SystemPermission.desktop.filter { !$0.granted }
    if !missing.isEmpty {
      let list = missing.map { "「\($0.rawValue)」" }.joined(separator: "和")
      throw Failure("请在 AntAct 设置 → 权限 中申请\(list)，按系统提示开启后重试")
    }
    let workspace = NSWorkspace.shared
    let front = workspace.frontmostApplication
    let app: InstalledApp
    if name.isEmpty {
      guard let front, front.activationPolicy == .regular, let url = front.bundleURL,
        let title = front.localizedName, let bundle = front.bundleIdentifier
      else { throw Failure("请先切到目标应用") }
      app = InstalledApp(url: url, bundle: bundle, title: title)
    } else {
      let apps = await Task.detached(priority: .userInitiated) { InstalledApp.discover() }.value
      try Task.checkCancellation()
      let matches = InstalledApp.matches(name, in: apps)
      guard matches.count == 1, let match = matches.first else {
        throw Failure(matches.isEmpty ? "未找到应用「\(name)」" : "应用名不唯一，请指定完整名称")
      }
      app = match
    }
    guard allowedBundle == nil || allowedBundle == app.bundle else { throw Failure("超出本次允许的应用范围") }
    guard Self.allowed(app.bundle) else { throw Failure("此应用不支持桌面控制，网页请使用专用浏览器") }
    try Task.checkCancellation()
    // A running application can have zero windows after the last one was
    // closed. Activation alone then just brings its menu bar to the front.
    // Only an explicitly named app may get a reopen event. Never create a
    // window for an implicit "current window" task or on a failed AX read.
    let instances = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundle)
    let configuration = NSWorkspace.OpenConfiguration()
    if !name.isEmpty, instances.count == 1, let existing = instances.first,
      existing.bundleURL == app.url, !existing.isTerminated, windowState(existing) == .empty {
      configuration.appleEvent = NSAppleEventDescriptor(
        eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEReopenApplication),
        targetDescriptor: NSAppleEventDescriptor(processIdentifier: existing.processIdentifier),
        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    }
    if configuration.appleEvent == nil, let front, front.bundleIdentifier == app.bundle, front.bundleURL == app.url {
      do { vision = try WindowVision(front) }
      catch where workspace.frontmostApplication == front { throw windowFailure(front) }
      owner = front
    } else {
      guard InstalledApp.allowed(app.url), Bundle(url: app.url)?.bundleIdentifier == app.bundle,
        workspace.frontmostApplication == front
      else { throw Failure("应用或前台窗口已变化，未打开应用") }
      try Task.checkCancellation()
      let running: NSRunningApplication
      do {
        running = try await workspace.openApplication(at: app.url, configuration: configuration)
      } catch {
        try Task.checkCancellation()
        if let existing = instances.first, existing.bundleURL == app.url,
          windowState(existing) == .unresponsive { throw Self.noResponse }
        throw Failure("已找到应用，但系统未能打开「\(app.title)」。请检查应用是否正常响应。")
      }
      guard running.bundleIdentifier == app.bundle, running.bundleURL == app.url else {
        throw Failure("打开的应用与目标不一致")
      }
      for _ in 0..<40 {
        try await Task.sleep(for: .milliseconds(100))
        if let capture = try? WindowVision(running) {
          vision = capture
          owner = running
          return
        }
      }
      guard workspace.frontmostApplication == running else { throw Failure("前台应用已改变，已停止") }
      throw windowFailure(running)
    }
  }

  private func mouse(
    _ center: CGPoint, lines: Int, vision: WindowVision, owner: NSRunningApplication,
    target: LocalTarget
  ) async throws {
    func event(_ type: CGEventType) throws -> CGEvent {
      guard
        let event = CGEvent(
          mouseEventSource: nil, mouseType: type, mouseCursorPosition: center, mouseButton: .left)
      else { throw Failure("无法创建鼠标事件") }
      event.flags = []
      return event
    }
    try checkInput()
    try event(.mouseMoved).post(tap: .cghidEventTap)
    try await Task.sleep(for: .milliseconds(100))
    try vision.check(at: center)
    let current = try guardTarget(owner, at: center)
    guard current.info == target.info, let cursor = CGEvent(source: nil)?.location,
      abs(cursor.x - center.x) <= 1, abs(cursor.y - center.y) <= 1
    else { throw Failure("鼠标或控件已移动，已停止") }
    try checkInput()
    if lines != 0 {
      guard let wheel = CGEvent(
        scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: Int32(-lines),
        wheel2: 0, wheel3: 0)
      else { throw Failure("无法创建滚轮事件") }
      wheel.location = center
      wheel.flags = []
      wheel.post(tap: .cghidEventTap)
      return
    }
    let down = try event(.leftMouseDown)
    let up = try event(.leftMouseUp)
    try vision.willClick(at: center)
    for event in [down, up] {
      event.setIntegerValueField(.mouseEventClickState, value: 1)
      event.post(tap: .cghidEventTap)
    }
  }

  private func checkInput() throws {
    try Task.checkCancellation()
    guard let vision else { throw Failure("目标窗口已失效") }
    try vision.check()
    let flags = CGEventSource.flagsState(.combinedSessionState)
    guard flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty,
      !CGEventSource.buttonState(.combinedSessionState, button: .left)
    else { throw Failure("检测到用户正在按键或拖动，已停止") }
  }

  private func keyboard(pid: pid_t, key: CGKeyCode, text: String? = nil) throws {
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
      let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)
    else { throw Failure("无法创建键盘事件") }
    try checkInput()
    for event in [down, up] {
      event.flags = []
      if let text {
        let units = Array(text.utf16)
        event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
      }
      event.postToPid(pid)
    }
  }

  struct Field: Equatable {
    let value: String
    let selection: NSRange
  }

  private func field(_ node: AXUIElement, focused: Bool) throws -> Field {
    var range = CFRange()
    guard focused, let value = catalog.attr(node, "AXValue") as? String,
      let raw = catalog.attr(node, "AXSelectedTextRange"), CFGetTypeID(raw) == AXValueGetTypeID(),
      AXValueGetValue(raw as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0,
      range.location <= value.utf16.count, range.length <= value.utf16.count - range.location
    else { throw Failure("请先点击普通输入框，无法核实焦点或光标位置") }
    return Field(value: value, selection: NSRange(location: range.location, length: range.length))
  }

  static func chunks(_ text: String) throws -> [String] {
    var result = [String]()
    var chunk = ""
    for character in text {
      let unit = String(character)
      guard unit.utf16.count <= 20 else { throw Failure("单个字符过长，无法安全输入") }
      if chunk.utf16.count + unit.utf16.count > 20 {
        result.append(chunk)
        chunk = ""
      }
      chunk += unit
    }
    if !chunk.isEmpty { result.append(chunk) }
    return result
  }

  private func type(
    _ action: Action, into node: AXUIElement, before: Field, owner: NSRunningApplication
  )
    async throws
  {
    let chunks = try Self.chunks(action.text)
    func verify(_ expected: Field) throws {
      let item = try guardTarget(owner)
      let actual = try field(node, focused: item.node == node)
      guard item.node == node, actual == expected else {
        throw Failure("焦点、选区或输入内容已变化，请核实已输入的部分，勿重复输入")
      }
    }
    recent = nil
    var expected = before
    try verify(expected)
    if action.replace && !before.value.isEmpty {
      // Select only this editor. A global Select All could reach a document or list.
      try checkInput()
      var range = CFRange(location: 0, length: before.value.utf16.count)
      guard let selection = AXValueCreate(.cfRange, &range),
        AXUIElementSetAttributeValue(node, kAXSelectedTextRangeAttribute as CFString, selection)
          == .success
      else { throw Failure("此输入框不支持选中原文，未替换") }
      expected = Field(
        value: before.value, selection: NSRange(location: 0, length: before.value.utf16.count))
    }
    for chunk in chunks {
      try verify(expected)
      try keyboard(pid: owner.processIdentifier, key: 0, text: chunk)
      let value = (expected.value as NSString).replacingCharacters(
        in: expected.selection, with: chunk)
      expected = Field(
        value: value,
        selection: NSRange(location: expected.selection.location + chunk.utf16.count, length: 0))
      try await Task.sleep(for: .milliseconds(90))
    }
    try verify(expected)
    recent = (node, expected)
  }
}
