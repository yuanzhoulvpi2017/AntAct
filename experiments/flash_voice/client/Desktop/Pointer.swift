import AppKit

/// Relative room on the current display, expressed in Quartz points.
struct WindowSpace {
  let bounds: CGRect
  let screen: CGRect

  @MainActor static func current(_ bounds: CGRect) -> Self? {
    let h = CGDisplayBounds(CGMainDisplayID()).height
    let screens = NSScreen.screens.map { screen -> CGRect in
      let area = screen.visibleFrame
      return CGRect(x: area.minX, y: h - area.maxY, width: area.width, height: area.height)
    }
    guard let screen = screens.first(where: { $0.contains(CGPoint(x: bounds.midX, y: bounds.midY)) })
    else { return nil }
    return Self(bounds: bounds, screen: screen)
  }

  var room: [Int] {
    [bounds.minX - screen.minX, bounds.minY - screen.minY,
     screen.maxX - bounds.maxX, screen.maxY - bounds.maxY].map { max(0, Int(floor($0))) }
  }

  // Find a visually quiet gap in the title bar. The caller still has to
  // verify the chosen point against the active window before pressing.
  func titleGap(in image: CGImage, excluding p: CGPoint) -> CGPoint? {
    let w = Int(bounds.width)
    guard w > 105, bounds.height >= 38 else { return nil }
    let band = CGRect(x: bounds.minX, y: bounds.minY + 11, width: bounds.width, height: 22)
    let crop = WindowViewport(rect: band).pixels(in: image, bounds: bounds)
    guard let strip = image.cropping(to: crop), let context = CGContext(data: nil, width: w,
      height: 12, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
      bitmapInfo: CGImageAlphaInfo.none.rawValue), let data = context.data else { return nil }
    context.draw(strip, in: CGRect(x: 0, y: 0, width: w, height: 12))
    let gray = data.assumingMemoryBound(to: UInt8.self)
    var run = 0, longest = 0, middle = 0
    for x in 76..<(w - 10) {
      let flat = (0..<12).allSatisfy { row in
        let i = row*w + x
        return abs(Int(gray[i])-Int(gray[i-1])) < 9 && abs(Int(gray[i])-Int(gray[x])) < 15
      }
      run = flat && abs(CGFloat(x) + bounds.minX - p.x) > 18 ? run + 1 : 0
      if run > longest {
        longest = run
        middle = x - run / 2
      }
    }
    guard longest >= 16 else { return nil }
    return CGPoint(x: bounds.minX + CGFloat(middle), y: band.midY)
  }

  func dragPath(from start: CGPoint, dx: Int, dy: Int) throws -> [CGPoint] {
    _ = try destination(dx: dx, dy: dy)
    let end = CGPoint(x: start.x + CGFloat(dx), y: start.y + CGFloat(dy))
    // Tiny moves need to cross the platform drag threshold before settling.
    guard max(abs(dx), abs(dy)) < 5 else { return [start, end] }
    for (x, y) in [(8,0), (-8,0), (0,8), (0,-8)] {
      if (try? destination(dx: x, dy: y)) != nil {
        return [start, CGPoint(x: start.x + CGFloat(x), y: start.y + CGFloat(y)), end]
      }
    }
    throw Desktop.Failure("标题栏周围没有足够的拖动空间")
  }

  func destination(dx: Int, dy: Int) throws -> CGRect {
    let space = room
    guard (-space[0]...space[2]).contains(dx), (-space[1]...space[3]).contains(dy),
      dx != 0 || dy != 0
    else { throw Desktop.Failure("拖动距离为零或超出当前可用屏幕范围") }
    return bounds.offsetBy(dx: CGFloat(dx), dy: CGFloat(dy))
  }
}

@MainActor enum Pointer {
  typealias Failure = Desktop.Failure

  static func move(_ path: [CGPoint], in vision: WindowVision, dragging: Bool) async throws {
    guard let start = path.first, path.count >= 2 else { throw Failure("缺少鼠标路线") }
    let distance = zip(path, path.dropFirst()).reduce(CGFloat.zero) {
      $0 + hypot($1.0.x - $1.1.x, $1.0.y - $1.1.y)
    }
    guard distance.isFinite && distance <= 12000 else { throw Failure("鼠标路线过长") }
    func event(_ type: CGEventType, _ p: CGPoint) throws -> CGEvent {
      guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
      else { throw Failure("无法创建鼠标事件") }
      e.flags = []
      e.setIntegerValueField(.mouseEventClickState, value: 1)
      return e
    }
    var last = start
    func verify() throws {
      try Task.checkCancellation()
      guard let cursor = CGEvent(source: nil)?.location, abs(cursor.x - last.x) <= 2,
        abs(cursor.y - last.y) <= 2,
        CGEventSource.flagsState(.combinedSessionState)
          .intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty,
        !CGEventSource.buttonState(.combinedSessionState, button: .right),
        CGEventSource.buttonState(.combinedSessionState, button: .left) == dragging
      else { throw Failure("检测到鼠标移动或按键，已停止") }
    }
    try await vision.verifyTarget(at: start)
    try event(.mouseMoved, start).post(tap: .cghidEventTap)
    try await Task.sleep(for: .milliseconds(80))
    try vision.check(at: start)
    guard let cursor = CGEvent(source: nil)?.location, abs(cursor.x - start.x) <= 2,
      abs(cursor.y - start.y) <= 2, !CGEventSource.buttonState(.combinedSessionState, button: .left),
      CGEventSource.flagsState(.combinedSessionState)
        .intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
    else { throw Failure("检测到鼠标移动或按键，已停止") }
    let up = try event(.leftMouseUp, start)
    if dragging { try event(.leftMouseDown, start).post(tap: .cghidEventTap) }
    defer {
      if dragging {
        up.location = last
        up.post(tap: .cghidEventTap)
      }
    }
    for (a,b) in zip(path, path.dropFirst()) {
      let steps = max(1, Int(ceil(hypot(b.x-a.x,b.y-a.y) / 8)))
      for i in 1...steps {
        try await Task.sleep(for: .milliseconds(10))
        let f = CGFloat(i) / CGFloat(steps)
        let p = CGPoint(x: a.x + f*(b.x-a.x), y: a.y + f*(b.y-a.y))
        try verify()
        if dragging { try vision.checkDragging(start: start, cursor: last) }
        else { try vision.check(at: p) }
        try event(dragging ? .leftMouseDragged : .mouseMoved, p).post(tap: .cghidEventTap)
        last = p
      }
    }
    try await Task.sleep(for: .milliseconds(35))
    try verify()
    guard dragging else {
      try vision.check(at: last)
      return
    }
    // AppKit may consume part of the first movement. Correct only small
    // measured tracking errors, before releasing the same mouse press.
    let error = try vision.checkDragging(start: start, cursor: last)
    let delta = max(abs(error.x), abs(error.y))
    if delta >= 0.5 && delta <= 4 {
      let corrected = CGPoint(x: last.x + error.x, y: last.y + error.y)
      try verify()
      try event(.leftMouseDragged, corrected).post(tap: .cghidEventTap)
      last = corrected
      try await Task.sleep(for: .milliseconds(60))
      try verify()
      try vision.checkDragging(start: start, cursor: last)
    }
  }
}
