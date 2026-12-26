import AppKit

/// Draw only what reaches an AppKit view through mouse events. This view
/// never receives the model's paths, so a missing drag is visible in the test.
private final class TestPad: NSView {
  let ink = NSBezierPath()
  override func mouseDown(with event: NSEvent) {
    ink.move(to: convert(event.locationInWindow, from: nil))
  }
  override func mouseDragged(with event: NSEvent) {
    ink.line(to: convert(event.locationInWindow, from: nil))
    needsDisplay = true
  }
  override func mouseUp(with event: NSEvent) {
    FileHandle.standardOutput.write(Data([1]))
  }
  override func draw(_ dirtyRect: NSRect) {
    NSColor(srgbRed: 1, green: 0.985, blue: 0.94, alpha: 1).setFill()
    bounds.fill()
    NSColor(srgbRed: 0.13, green: 0.18, blue: 0.24, alpha: 1).setStroke()
    ink.lineWidth = 3.5
    ink.lineCapStyle = .round
    ink.lineJoinStyle = .round
    ink.stroke()
  }
}

/// Deliberately no AX button or label. Only its pixels reveal the target.
private final class PaintedTarget: NSView {
  var hits = 0
  var submitted = false
  var scrolled = false
  override func draw(_ dirtyRect: NSRect) {
    (scrolled ? NSColor.green : submitted ? NSColor.blue : hits == 2 ? NSColor.green : NSColor.red).setFill()
    bounds.fill()
  }
  override func mouseDown(with event: NSEvent) {
    hits += 1
    needsDisplay = true
  }
  override func scrollWheel(with event: NSEvent) {
    scrolled = event.scrollingDeltaY != 0
    needsDisplay = true
  }
}

/// This test only operates on its own short-lived AppKit window. Ordinary
/// actions must succeed even when all approval requests are rejected.
@main @MainActor final class TestDesktop: NSObject {
  private let result = NSTextField(labelWithString: "等待输入")
  private let field = NSSearchField()
  private let button = PaintedTarget(frame: NSRect(x: 64, y: 158, width: 16, height: 16))
  private let currency = NSPopUpButton(frame: NSRect(x: 210, y: 150, width: 180, height: 32))
  private let popover = NSPopover()

  @objc func showPopover(_ sender: NSButton) {
    let choice = NSButton(title: "美元", target: self, action: #selector(closePopover))
    choice.frame = NSRect(x: 20, y: 25, width: 120, height: 30)
    let content = NSViewController()
    content.view = NSView(frame: NSRect(x: 0, y: 0, width: 160, height: 80))
    content.view.addSubview(choice)
    popover.contentViewController = content
    popover.animates = false
    popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
  }

  @objc func closePopover() {
    popover.close()
    button.scrolled = false
    button.needsDisplay = true
  }

  @objc func selectedCurrency() {
    guard currency.indexOfSelectedItem == 2 else { return }
    currency.item(at: 2)?.image = nil
    button.window?.setContentSize(NSSize(width: 510, height: 230))
  }

  @objc func entered() {
    result.stringValue = "收到" + field.stringValue
    button.submitted = field.stringValue == "杭州 Héllo" && button.hits == 2
    button.needsDisplay = true
  }

  func show(canvas: Bool) {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 450, height: 230),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.title = "AntAct Desktop Fixture"
    if canvas {
      window.title = "AntAct · 画笔测试"
      window.setContentSize(NSSize(width: 410, height: 410))
      window.contentView = TestPad()
      if let area = NSScreen.main?.visibleFrame {
        window.setFrameOrigin(CGPoint(x: area.minX + 20, y: area.minY + 20))
      }
      window.makeKeyAndOrderFront(nil)
      app.activate(ignoringOtherApps: true)
      DispatchQueue.main.asyncAfter(deadline: .now() + 45) { NSApp.terminate(nil) }
      withExtendedLifetime(window) { app.run() }
      return
    }
    button.setAccessibilityElement(false)
    window.contentView?.addSubview(button)
    currency.addItems(withTitles: ["日元", "美元", "人民币", "其他币种"])
    currency.item(at: 2)?.image = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { rect in
      NSColor.red.setFill()
      rect.fill()
      return true
    }
    currency.target = self
    currency.action = #selector(selectedCurrency)
    window.contentView?.addSubview(currency)
    let source = NSButton(title: "源币种", target: self, action: #selector(showPopover))
    source.frame = NSRect(x: 104, y: 150, width: 96, height: 32)
    window.contentView?.addSubview(source)
    field.frame = NSRect(x: 50, y: 90, width: 340, height: 28)
    field.placeholderString = "目的地"
    field.sendsSearchStringImmediately = false
    field.sendsWholeSearchString = true
    field.target = self
    field.action = #selector(entered)
    window.contentView?.addSubview(field)
    result.frame = NSRect(x: 50, y: 35, width: 340, height: 30)
    window.contentView?.addSubview(result)
    window.center()
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    // A pinned user panel can obscure the center. Move only the fixture and
    // keep the rest of the desktop untouched.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [self] in
      guard let area = window.screen?.visibleFrame else { return }
      for origin in [
        CGPoint(x: area.minX + 12, y: area.minY + 12),
        CGPoint(x: area.maxX - 530, y: area.minY + 12),
        CGPoint(x: area.minX + 12, y: area.maxY - 330),
        CGPoint(x: area.maxX - 530, y: area.maxY - 330), window.frame.origin,
      ] {
        window.setFrameOrigin(origin)
        let points = [button, field, currency, source].map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
        if points.allSatisfy({
          NSWindow.windowNumber(at: window.convertPoint(toScreen: $0),
            belowWindowWithWindowNumber: 0) == window.windowNumber
        }) { break }
      }
    }
    // A crashed test driver must not leave a fixture running.
    DispatchQueue.main.asyncAfter(deadline: .now() + 35) { NSApp.terminate(nil) }
    withExtendedLifetime(window) { app.run() }
  }

  static func offline() async throws {
    precondition(SurfacePrivacy.protected("Create Signature"))
    precondition(SurfacePrivacy.protected("签 名"))
    precondition(!SurfacePrivacy.protected("菜单选项"))
    let good: Packet = ["frame": 1, "effect": "ordinary", "x": 500, "y": 500]
    for name in ["click", "return"] { _ = try Desktop.Action(name, good) }
    for name in ["press", "shell", "type", "click_at", "zoom"] {
      precondition((try? Desktop.Action(name, good)) == nil)
    }
    for bad in [-1, 1000, 1.5, true, "1"] as [Any] {
      var args = good
      args["x"] = bad
      precondition((try? Desktop.Action("click", args)) == nil)
    }
    precondition((try? Desktop.Action("click", ["ref": "n1_1", "effect": "ordinary"])) == nil)
    let full = WindowViewport(rect: CGRect(x: -1600, y: 72, width: 1200, height: 800))
    let space = WindowSpace(bounds: full.rect, screen: CGRect(x: -1700, y: 40, width: 1650, height: 920))
    precondition(space.room == [100, 32, 350, 88])
    let nudge = try space.dragPath(from: CGPoint(x: 10, y: 10), dx: 1, dy: -1)
    precondition(nudge.count == 3 && nudge.last == CGPoint(x: 11, y: 9))
    let moved = try space.destination(dx: -100, dy: 88)
    precondition(moved == full.rect.offsetBy(dx: -100, dy: 88))
    precondition((try? space.destination(dx: -101, dy: 88)) == nil)
    precondition((try? space.destination(dx: 0, dy: 0)) == nil)
    precondition((try? Desktop.Action("drag_window", good)) == nil)
    let drag = try Desktop.Action("drag_window", good.merging(["dx": -80, "dy": 0]) { _, value in value })
    precondition(drag.dx == -80 && drag.dy == 0)
    let move = try Desktop.Action("move", ["frame": 9, "route": [[50, 200], [300, 500]]])
    precondition(move.route.count == 2)
    for bad in [[[1,2]], [[1,2],[3,1000]], [[1,true],[3,4]], [[10,-1],[3,4]]] as [Any] {
      precondition((try? Desktop.Action("move", ["frame": 9, "route": bad])) == nil)
    }
    let outer = try full.selected([250, 0, 1000, 1000])
    let focused = try outer.selected([0, 250, 500, 750])
    precondition(focused.rect == CGRect(x: -1300, y: 272, width: 450, height: 400))
    precondition(focused.point(500, 500) == CGPoint(x: -1075, y: 472))
    let detail = focused.magnified(at: focused.point(0, 0), by: 4)
    precondition(focused.rect.contains(detail.rect))
    precondition(detail.point(0, 0) == focused.rect.origin)
    for edges in [[1,2], [-1,0,400,400], [300,0,200,400], [0,0,1001,1000], [10,10,11,100]] {
      precondition((try? full.selected(edges)) == nil)
    }
    let badge = CGRect(x: -1584, y: 88, width: 66, height: 20)
    precondition(WindowVision.titleBadge(badge, parent: full.rect))
    precondition(!WindowVision.titleBadge(badge.offsetBy(dx: 0, dy: 120), parent: full.rect))
    precondition(full.normalized(CGRect(x: -1000, y: 72, width: 720, height: 200)) == [500, 0, 1000, 250])
    precondition(full.normalized(CGRect(x: 0, y: 0, width: 50, height: 50)) == nil)
    let ctx = CGContext(data: nil, width: 200, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 160))
    let blank = ctx.makeImage()!
    let small = CGRect(x: -321, y: 80, width: 100, height: 80)
    let baseline = WindowVision.Reference(image: blank, surface: 7, bounds: small)
    precondition(baseline.matching(8, in: small) == nil)
    precondition(baseline.matching(7, in: small.offsetBy(dx: 1, dy: 0)) == nil)
    precondition(baseline.matching(7, in: small) === blank)
    let local = WindowViewport(rect: small).magnified(at: CGPoint(x: -223, y: 81), by: 3)
    let limit = WindowViewport.captureLimit([401, 101, 999, 999], in: blank)
    precondition(limit == CGRect(x: 81, y: 17, width: 118, height: 142))
    let aligned = local.aligned(to: blank, bounds: small, crop: local.pixels(in: blank, bounds: small))
    precondition(aligned.rect == CGRect(x: -254.5, y: 80, width: 33.5, height: 27))
    precondition(aligned.point(500, 500) == CGPoint(x: -237.75, y: 93.5))
    let focus = aligned.pixel(at: CGPoint(x: -223, y: 81), width: 201, height: 162)
    precondition(focus == [189, 6])
    let bar = WindowSpace(bounds: CGRect(x: 0, y: 0, width: 200, height: 160), screen: full.rect)
    let gap = bar.titleGap(in: blank, excluding: CGPoint(x: 98, y: 22))
    precondition(gap != nil && gap!.x > 116 && gap!.y == 22)
    ctx.setFillColor(CGColor(gray: 0, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 10))
    let screen = CGRect(x: -210, y: 80, width: 100, height: 80)
    let paths = [100, 120].map { y in (-195 ... -130).map { CGPoint(x: $0, y: y) } }
    precondition(InkCheck.matched(paths, before: blank, after: ctx.makeImage()!, in: screen) == 0)
    ctx.fill(CGRect(x: 30, y: 119, width: 130, height: 2))
    precondition(InkCheck.matched(paths, before: blank, after: ctx.makeImage()!, in: screen) == 1)
    ctx.fill(CGRect(x: 30, y: 79, width: 130, height: 2))
    precondition(InkCheck.matched(paths, before: blank, after: ctx.makeImage()!, in: screen) == 2)
    ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 160))
    precondition(InkCheck.matched(paths, before: blank, after: ctx.makeImage()!, in: screen) == 0)
    precondition(Desktop.diagnostic(["error": "敏感输入区域，已停止截图和操作"]) == "protected-control")
    precondition(Desktop.diagnostic(["error": "未找到应用「测试」"]) == "app-not-found")
    precondition(Desktop.diagnostic(["error": "应用名不唯一，请指定完整名称"]) == "ambiguous-app")
    precondition(Desktop.diagnostic(["error": "应用已启动，但没有可操作的前台窗口"]) == "no-window")
    precondition(Desktop.diagnostic(["error": "应用未响应窗口查询。"]) == "app-unresponsive")
    precondition(Desktop.diagnostic(["error": "已找到应用，但系统未能打开「测试」。"]) == "launch-failed")
    precondition(Desktop.diagnostic(["error": "已切换到其他窗口，已停止，请勿重复操作"]) == "different-window")
    precondition(Desktop.diagnostic(["error": "检测到用户正在按键或拖动，已停止"]) == "user-input")
    precondition(Desktop.diagnostic(["ok": true, "popup": true, "penMenu": true]) == "pen-menu")
    var sketch: Packet = ["left": 250, "top": 250, "right": 750, "bottom": 750,
                          "paths": [[[0, 0], [1000, 1000]]]]
    let line = try StrokeBatch(sketch, in: full).paths[0]
    precondition(line.first == CGPoint(x: -1200, y: 272) && line.last == CGPoint(x: -800, y: 672))
    precondition(zip(line, line.dropFirst()).allSatisfy { hypot($0.x - $1.x, $0.y - $1.y) <= 4.01 })
    for bad in [[], [[[0, 0]]], [[[0, 0], [-1, 300]]], [[[1, 1], [1001, 200]]],
                [[[0, 0], [true, 1]]], [[[0, 0], [0, 0]]]] as [Any] {
      sketch["paths"] = bad
      precondition((try? StrokeBatch(sketch, in: full)) == nil)
    }
    let left = full.magnified(at: full.point(10, 10), by: 2)
    precondition(left.point(500, 500) == full.point(250, 250))
    let inner = left.magnified(at: left.point(999, 999), by: 4)
    precondition(inner.point(0, 0) == full.point(375, 375))
    let detailed = inner.magnified(at: inner.point(400, 400), by: 8)
    precondition(detailed.zoom == 32 && detailed.rect.width == full.rect.width / 32)
    precondition(detailed.magnified(at: detailed.point(500, 500), by: 2) == detailed)
    for lines in [-9, 0, 9] {
      var scroll = good
      scroll["lines"] = lines
      precondition((try? Desktop.Action("scroll", scroll)) == nil)
    }
    for text in ["", "a\nb", "\u{1b}", "abc\tdef", String(repeating: "张", count: 513)] {
      var args: Packet = good
      args["text"] = text
      args["replace"] = false
      precondition((try? Desktop.Action("type", args)) == nil)
    }
    let input = String(repeating: "杭州👩🏻‍💻abc", count: 8)
    let chunks = try Desktop.chunks(input)
    precondition(chunks.joined() == input && chunks.allSatisfy { $0.utf16.count <= 20 })
    precondition(!Desktop.allowed("com.google.Chrome") && !Desktop.allowed("com.apple.Terminal"))
    precondition(AXCatalog.protectedField("", label: "One-time code"))
    precondition(SystemPermission.desktop == [.accessibility, .screen])
    precondition(SystemPermission.accessibility.settingsURL.query == "Privacy_Accessibility")
    precondition(SystemPermission.screen.settingsURL.query == "Privacy_ScreenCapture")
    precondition(Set(SystemPermission.allCases.map(\.settingsURL)).count == 4)
    func field(_ hint: String, role: String = "AXTextField", subrole: String = "") -> AXCatalog.Control {
      .init(role: role, subrole: subrole, label: hint, actions: [], hints: [hint])
    }
    for hint in ["搜索", "搜索城市…", "Search...", "SearchField"] {
      precondition(Desktop.isSearchField(field(hint)))
    }
    precondition(Desktop.isSearchField(field("", subrole: "AXSearchField")))
    precondition(!Desktop.isSearchField(field("")))
    precondition(!Desktop.isSearchField(field("消息")))
    precondition(!Desktop.isSearchField(field("搜索", role: "AXTextArea")))
    for (label, effect) in [("发送", AXCatalog.Effect.sendMessage), ("发送邮件", .sendEmail),
                            ("删除文件", .fileChange)] {
      let target = field(label, role: "AXButton")
      precondition(AXCatalog.confirmation(.press(["id"]), declared: .other,
        controls: ["id": target], document: false, finder: false) == effect)
    }
    var dialogue = Dialogue()
    dialogue.receive(["seq": 1, "kind": "message"])
    dialogue.receive(["seq": 1, "approval": "允许本次任务？", "id": 7])
    dialogue.receive(["seq": 1, "delta": "我正在查看。"])
    precondition(dialogue.approval?.id == 7)
    _ = dialogue.request("cancel")
    precondition(dialogue.approval == nil)
    print(
      "PASS desktop command validation, Unicode chunks, protected fields and concurrent approval")
  }

  static func live(_ path: String, drawing: String? = nil) async throws {
    guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
      throw Desktop.Failure("测试进程没有辅助功能权限")
    }
    let cursor = CGEvent(source: nil)?.location
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    let penUps = Pipe()
    if drawing != nil { process.standardOutput = penUps }
    process.arguments = [drawing == nil ? "--fixture" : "--canvas"]
    try process.run()
    defer {
      if process.isRunning { process.terminate() }
      if let cursor { CGWarpMouseCursorPosition(cursor) }
    }
    func isFixture() -> Bool {
      let front = NSWorkspace.shared.frontmostApplication
      return process.isRunning && front?.processIdentifier == process.processIdentifier
        && front?.bundleIdentifier == "com.antact.test.desktop"
    }
    for _ in 0..<50 where !isFixture() { try await Task.sleep(for: .milliseconds(100)) }
    try await Task.sleep(for: .milliseconds(400))
    let desktop = Desktop()
    func perform(_ name: String, _ args: Packet) async throws -> Packet {
      guard isFixture() else { throw Desktop.Failure("测试窗口不在前台") }
      print("Fixture action", name, args["frame"] ?? 0)
      var unexpected = ""
      let packet = try await desktop.run(name, args: args) { prompt in
        unexpected = prompt
        return false
      }
      if !isFixture() {
        print("Fixture lost focus, running:", process.isRunning)
      }
      guard unexpected.isEmpty else { throw Desktop.Failure("普通操作意外要求确认 " + unexpected) }
      guard packet["ok"] as? Bool == true, packet["controls"] == nil,
        packet["frame"] is Int, let jpeg = packet["jpeg"] as? String,
        let data = Data(base64Encoded: jpeg), let image = NSBitmapImageRep(data: data),
        image.pixelsWide == packet["width"] as? Int, image.pixelsHigh == packet["height"] as? Int
      else { throw Desktop.Failure(packet["error"] as? String ?? "没有真正的窗口截图") }
      return packet
    }
    var shot = try await perform("start", ["app": "", "task": "测试"])
    if let drawing {
      shot = try await perform("read", [:])
      guard shot["unchanged"] as? Bool == true else {
        throw Desktop.Failure("重复截取空白画布时未识别静止画面")
      }
      let file = URL(fileURLWithPath: drawing)
      let paths = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [[[Int]]]
      var batch: Packet = [
        "frame": shot["frame"]!, "effect": "file_change", "left": 30, "top": 85,
        "right": 970, "bottom": 975, "paths": paths,
      ]
      let denied = try await desktop.run("draw", args: batch) { _ in false }
      precondition(denied["denied"] as? Bool == true)
      batch["effect"] = "ordinary"
      let before = shot["jpeg"] as! String
      shot = try await perform("draw", batch)
      guard isFixture(), shot["drawn"] as? Int == paths.count, shot["unchanged"] as? Bool == false,
        shot["ink"] as? Bool == true, shot["matchedStrokes"] as? Int == paths.count,
        let jpeg = shot["jpeg"] as? String, before != jpeg,
        let data = Data(base64Encoded: jpeg) else { throw Desktop.Failure("画布没有更新") }
      try data.write(to: file.deletingPathExtension().appendingPathExtension("jpg"))
      // Cancel a long stroke only after observing a real mouse-down. There
      // should be exactly one more mouse-up and no second line started.
      batch["frame"] = shot["frame"]!
      batch["paths"] = [[[50, 50], [950, 50]], [[50, 950], [950, 950]]]
      let drawingTask = Task { @MainActor in
        try await desktop.run("draw", args: batch) { _ in false }
      }
      func penDown() -> Bool { CGEventSource.buttonState(.combinedSessionState, button: .left) }
      for _ in 0..<300 where !penDown() { try await Task.sleep(for: .milliseconds(5)) }
      let started = penDown()
      drawingTask.cancel()
      _ = await drawingTask.result
      try await Task.sleep(for: .milliseconds(140))
      guard started && !penDown() else { throw Desktop.Failure("中断画笔测试失败") }
      process.terminate()
      let events = penUps.fileHandleForReading.readDataToEndOfFile()
      guard events.count == paths.count + 1 else {
        throw Desktop.Failure("收到 \(events.count) 次抬笔，期望 \(paths.count + 1) 次")
      }
      print("PASS real drawing, \(paths.count) strokes, document refusal, final image and mid-stroke cancellation")
      return
    }
    func args(_ x: Int = 0, _ y: Int = 0) -> Packet {
      ["frame": shot["frame"]!, "x": x, "y": y, "effect": "ordinary"]
    }
    // Find the painted square solely by its color in the actual transmitted JPEG.
    func locate(_ color: Int) throws -> (Int, Int) {
      let image = NSBitmapImageRep(data: Data(base64Encoded: shot["jpeg"] as! String)!)!
      var sx = 0
      var sy = 0
      var n = 0
      for y in stride(from: 0, to: image.pixelsHigh, by: 4) {
        for x in stride(from: 0, to: image.pixelsWide, by: 4) {
          guard let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
          let rgb = [pixel.redComponent, pixel.greenComponent, pixel.blueComponent]
          if rgb[color] > 0.7 && rgb[(color + 1) % 3] < 0.45 && rgb[(color + 2) % 3] < 0.45 {
            sx += x
            sy += y
            n += 1
          }
        }
      }
      guard n > 0 else { throw Desktop.Failure("截图没找到预期色块 \(color)") }
      return (1000 * sx / n / image.pixelsWide, 1000 * sy / n / image.pixelsHigh)
    }
    shot = try await perform("click", args(338, 355))
    guard shot["popup"] as? Bool == true else { throw Desktop.Failure("未找到弹出的面板") }
    shot = try await perform("click", args(500, 500))
    guard shot["popup"] as? Bool == false else { throw Desktop.Failure("未能选中弹出面板的选项") }
    _ = try locate(0)
    print("PASS attached popover outside the original bounds and return to parent")
    let oldWidth = shot["width"] as! Int
    shot = try await perform("click", args(675, 355))
    if shot["popup"] as? Bool != true { shot = try await perform("read", [:]) }
    guard shot["popup"] as? Bool == true else {
      let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], 0) as? [Packet] ?? []
      for row in rows where row[kCGWindowOwnerPID as String] as? pid_t == process.processIdentifier {
        print("Fixture layer", row[kCGWindowLayer as String] ?? "", row[kCGWindowBounds as String] ?? "")
      }
      throw Desktop.Failure("没有截到弹出币种列表")
    }
    let (mx, my) = try locate(0)
    var zoom = args(mx, my)
    zoom["factor"] = 3
    shot = try await perform("zoom", zoom)
    let (itemX, itemY) = try locate(0)
    shot = try await perform("click", args(itemX, itemY))
    if shot["popup"] as? Bool == true { shot = try await perform("read", [:]) }
    guard shot["popup"] as? Bool == false, (shot["width"] as! Int) > oldWidth else {
      throw Desktop.Failure("选择后未返回尺寸已变化的主窗口")
    }
    print("PASS currency menu capture, zoomed selection and resized main window")
    let (x, y) = try locate(0)
    print("Visual target", x, y)
    let stale = args(x, y)
    for factor in [2, 4, 4] {
      let (cx, cy) = try locate(0)
      var zoom = args(cx, cy)
      zoom["factor"] = factor
      shot = try await perform("zoom", zoom)
    }
    precondition(shot["zoom"] as? Int == 32)
    do {
      _ = try await perform("click", stale)
      throw Desktop.Failure("错误接受过期截图")
    } catch  where error.localizedDescription.contains("截图已失效") {}
    let (u, v) = try locate(0)
    print("Zoomed target", u, v)
    shot = try await perform("click", args(u, v))
    precondition(shot["zoom"] as? Int == 1)
    let (x2, y2) = try locate(0)
    shot = try await perform("click", args(x2, y2))
    _ = try locate(1)
    shot = try await perform("click", args(450, 600))
    for (text, replace) in [("第一次输入English123456789012345", false), ("杭州 Héllo", true)] {
      var input = args()
      input["text"] = text
      input["replace"] = replace
      shot = try await perform("type", input)
    }
    var sensitive = args()
    sensitive["effect"] = "send_message"
    var asked = false
    let denied = try await desktop.run("return", args: sensitive) { prompt in
      asked = prompt.contains("发送社交消息")
      return false
    }
    precondition(asked && denied["denied"] as? Bool == true)
    shot = try await perform("return", args())
    _ = try locate(2)
    print(
      "PASS no prompts for screenshot, zoom, painted clicks, search replacement and Return. Sensitive action blocked")
    let (sx, sy) = try locate(2)
    var scroll = args(sx, sy)
    scroll["lines"] = 3
    shot = try await perform("scroll", scroll)
    _ = try locate(1)
    print("PASS real mouse wheel")
  }

  // Opt-in smoke test. Only bind the system Maps window, without taking
  // screenshots, sending input or contacting a model.
  static func checkMaps() async throws {
    for name in ["Apple Maps", "苹果地图", "地图"] {
      let desktop = Desktop()
      desktop.allowedBundle = "com.apple.Maps"
      try await desktop.start(["app": name, "task": "打开地图"])
      precondition(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.Maps")
      print("PASS Maps foreground window via", name)
    }
  }

  static func main() async {
    let canvas = CommandLine.arguments.last == "--canvas"
    if canvas || CommandLine.arguments.last == "--fixture" {
      let fixture = TestDesktop()
      withExtendedLifetime(fixture) { fixture.show(canvas: canvas) }
      return
    }
    do {
      try await offline()
      if CommandLine.arguments.last == "--maps" {
        try await checkMaps()
        return
      }
      if CommandLine.arguments.count == 2 { try await live(CommandLine.arguments[1]) }
      if CommandLine.arguments.count == 3 {
        try await live(CommandLine.arguments[1], drawing: CommandLine.arguments[2])
      }
    } catch {
      print("FAIL", error.localizedDescription)
      exit(1)
    }
  }
}
