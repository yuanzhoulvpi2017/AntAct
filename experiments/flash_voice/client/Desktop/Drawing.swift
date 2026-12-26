import AppKit

// An embedded drawing surface and the ordinary text editor may share an
// AX role. Use only local window/point checks to guard the visual proposal.
// No AX text, document identifier or bounds are sent to the agent.
@MainActor struct DrawingSurfaceGuard {
  let root: AXUIElement

  init(_ app: NSRunningApplication) {
    root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 0.15)
  }

  private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(element, name as CFString, &value)
    return value
  }

  private func bounds(_ element: AXUIElement) -> CGRect? {
    var position = CGPoint.zero, size = CGSize.zero
    guard let p = attribute(element, "AXPosition"), CFGetTypeID(p) == AXValueGetTypeID(),
      let s = attribute(element, "AXSize"), CFGetTypeID(s) == AXValueGetTypeID(),
      AXValueGetValue(p as! AXValue, .cgPoint, &position),
      AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
    return CGRect(origin: position, size: size)
  }

  var focusedBounds: CGRect? {
    guard let window = attribute(root, "AXFocusedWindow"),
      CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
    return bounds(window as! AXUIElement)
  }

  // The chevron sits immediately below its popover, including when a
  // paused task is resumed without any remembered opening click.
  func hasPen(at point: CGPoint) -> Bool {
    var hit: AXUIElement?
    AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit)
    guard let hit, let id = attribute(hit, "AXIdentifier") as? String else { return false }
    return id == "drawing-tools-chevron-button" || id == "drawing-tools-button"
  }

  func allowsInk(in editor: AXUIElement, paths: [[CGPoint]]) -> Bool {
    guard let window = focusedBounds, let body = bounds(editor),
      let id = attribute(editor, "AXIdentifier") as? String, !id.isEmpty,
      hasPen(at: CGPoint(x: body.midX - 49, y: window.maxY - 28)) else { return false }
    let safe = body.intersection(window).insetBy(dx: 6, dy: 6)
    return paths.allSatisfy { $0.allSatisfy { safe.contains($0) && $0.y < window.maxY - 58 } }
  }
}

// Compare along the requested trajectories in window coordinates, not the
// entire frame. A blinking caret, closing palette or changed toolbar isn't ink.
enum InkCheck {
  static func matched(_ paths: [[CGPoint]], before: CGImage, after: CGImage, in bounds: CGRect) -> Int {
    guard !bounds.isEmpty, before.width == after.width, before.height == after.height else { return 0 }
    let width = after.width, height = after.height
    func pixels(_ image: CGImage) -> [UInt8]? {
      var bytes = [UInt8](repeating: 0, count: width * height * 4)
      let ok = bytes.withUnsafeMutableBytes { ptr -> Bool in
        guard let ctx = CGContext(data: ptr.baseAddress, width: width, height: height,
          bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
      }
      return ok ? bytes : nil
    }
    guard let a = pixels(before), let b = pixels(after) else { return 0 }
    let sx = CGFloat(width) / bounds.width, sy = CGFloat(height) / bounds.height
    let radius = max(2, Int(ceil(2 * max(sx, sy))))
    func differs(_ x: Int, _ y: Int) -> Bool {
      let offset = 4 * (y * width + x)
      for k in offset..<(offset + 3) where abs(Int(a[k]) - Int(b[k])) >= 36 { return true }
      return false
    }
    // A whole canvas disappearing or changing colour also touches every
    // trajectory. Treat a broad scene change as unverified.
    var samples = 0, changedSamples = 0
    for y in stride(from: 0, to: height, by: max(height / 48, 1)) {
      for x in stride(from: 0, to: width, by: max(width / 48, 1)) {
        samples += 1
        if differs(x, y) { changedSamples += 1 }
      }
    }
    guard changedSamples * 2 < samples else { return 0 }
    func changed(_ p: CGPoint) -> Bool {
      guard bounds.contains(p) else { return false }
      let x = Int((p.x - bounds.minX) * sx), y = Int((p.y - bounds.minY) * sy)
      for j in max(0, y - radius)...min(height - 1, y + radius) {
        for i in max(0, x - radius)...min(width - 1, x + radius) {
          if differs(i, j) { return true }
        }
      }
      return false
    }
    return paths.filter { path in
      !path.isEmpty && path.filter(changed).count * 5 >= path.count * 3
    }.count
  }
}

/// The child proposes paths in a local square. Resolve their geometry against
/// the last visual viewport here, before emitting any input events.
struct StrokeBatch {
  let paths: [[CGPoint]]

  init(_ args: Packet, in view: WindowViewport) throws {
    func integer(_ value: Any?, through limit: Int) throws -> Int {
      guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
        let n = number as? Int, (0...limit).contains(n)
      else { throw Desktop.Failure("绘图坐标无效，未落笔") }
      return n
    }
    let start = try view.point(integer(args["left"], through: 999), integer(args["top"], through: 999))
    let end = try view.point(integer(args["right"], through: 999), integer(args["bottom"], through: 999))
    let side = min(end.x - start.x, end.y - start.y)
    guard side >= 8, let strokes = args["paths"] as? [[[NSNumber]]],
      (1...24).contains(strokes.count), strokes.reduce(0, { $0 + $1.count }) <= 2048
    else { throw Desktop.Failure("绘图区太小或笔画数量无效，未落笔") }
    let left = (start.x + end.x - side) / 2
    let top = (start.y + end.y - side) / 2
    var resolved = [[CGPoint]]()
    var samples = 0
    for stroke in strokes {
      guard (2...512).contains(stroke.count) else { throw Desktop.Failure("笔画长度无效") }
      var path = [CGPoint]()
      for pair in stroke {
        guard pair.count == 2 else { throw Desktop.Failure("笔画坐标缺失") }
        let x = try integer(pair[0], through: 1000)
        let y = try integer(pair[1], through: 1000)
        let p = CGPoint(x: left + side * CGFloat(x) / 1000, y: top + side * CGFloat(y) / 1000)
        guard let last = path.last else {
          path.append(p)
          continue
        }
        let dx = p.x - last.x, dy = p.y - last.y
        let distance = hypot(dx, dy)
        if distance < 0.5 { continue }
        // A long line also needs intermediate drags for raster brushes.
        let count = Int(ceil(distance / 4))
        samples += count
        guard samples <= 3000 else { throw Desktop.Failure("笔画过长，请分批绘制") }
        for step in 1...count {
          let t = CGFloat(step) / CGFloat(count)
          path.append(CGPoint(x: last.x + dx * t, y: last.y + dy * t))
        }
      }
      guard path.count >= 2 else { throw Desktop.Failure("笔画过小，请扩大绘图区") }
      resolved.append(path)
    }
    paths = resolved
  }

  @MainActor func draw(
    in vision: WindowVision, checkStart: (CGPoint) throws -> Void, progress: (Int, Int) -> Void
  ) async throws {
    // Check every pen-down site before starting the batch, then check each
    // drag point against the live foreground window, including after a pause.
    for path in paths { try checkStart(path[0]) }
    try await vision.verifyTarget(at: paths[0][0])
    var completed = 0
    do {
      for path in paths {
        try checkStart(path[0])
        try await stroke(path, in: vision, checkStart: checkStart)
        completed += 1
        progress(completed, paths.count)
        try await Task.sleep(for: .milliseconds(30))
      }
    } catch {
      throw Desktop.Failure("绘图已停止，完成 \(completed) 笔，最后一笔可能只画了一部分。请看图核实，勿重复整批。\(error.localizedDescription)")
    }
  }

  @MainActor private func stroke(
    _ path: [CGPoint], in vision: WindowVision, checkStart: (CGPoint) throws -> Void
  ) async throws {
    func event(_ type: CGEventType, _ point: CGPoint) throws -> CGEvent {
      guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point,
                            mouseButton: .left)
      else { throw Desktop.Failure("无法创建画笔事件") }
      e.flags = []
      e.setIntegerValueField(.mouseEventClickState, value: 1)
      if type == .leftMouseDown || type == .leftMouseDragged {
        e.setDoubleValueField(.mouseEventPressure, value: 1)
      }
      return e
    }
    func checkCursor(_ expected: CGPoint) throws {
      guard let cursor = CGEvent(source: nil)?.location,
        abs(cursor.x - expected.x) <= 2, abs(cursor.y - expected.y) <= 2,
        CGEventSource.flagsState(.combinedSessionState)
          .intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
      else { throw Desktop.Failure("检测到鼠标移动或按键") }
    }
    var last = path[0]
    try event(.mouseMoved, last).post(tap: .cghidEventTap)
    try await Task.sleep(for: .milliseconds(45))
    try checkStart(last)
    try checkCursor(last)
    let up = try event(.leftMouseUp, last)
    try event(.leftMouseDown, last).post(tap: .cghidEventTap)
    defer {
      // Cancellation, focus loss and rejected drag points must all lift the pen.
      up.location = last
      up.post(tap: .cghidEventTap)
    }
    for p in path.dropFirst() {
      try await Task.sleep(for: .milliseconds(5))
      try vision.check(at: p)
      try checkCursor(last)
      try event(.leftMouseDragged, p).post(tap: .cghidEventTap)
      last = p
    }
  }
}
