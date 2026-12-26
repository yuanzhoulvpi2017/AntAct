import AppKit
import ScreenCaptureKit

/// All coordinates are relative to the exact image the agent last saw. The
/// viewport stays in Quartz screen points, independent of Retina pixel scale.
struct WindowViewport: Equatable {
  static let maximumZoom = 32
  let rect: CGRect
  var zoom = 1

  func point(_ x: Int, _ y: Int) -> CGPoint {
    CGPoint(
      x: rect.minX + rect.width * CGFloat(x) / 1000,
      y: rect.minY + rect.height * CGFloat(y) / 1000)
  }

  func pixel(at focus: CGPoint, width: Int, height: Int) -> [Int] {
    [min(width-1, max(0, Int(((focus.x-rect.minX)*CGFloat(width)/rect.width).rounded()))),
     min(height-1, max(0, Int(((focus.y-rect.minY)*CGFloat(height)/rect.height).rounded())))]
  }

  func selected(_ edges: [Int]) throws -> Self {
    guard edges.count == 4, edges.allSatisfy({ (0...1000).contains($0) }),
      edges[0] < edges[2], edges[1] < edges[3] else { throw Desktop.Failure("区域边界无效") }
    let origin = point(edges[0], edges[1])
    let end = point(edges[2], edges[3])
    let crop = CGRect(x: origin.x, y: origin.y, width: end.x - origin.x, height: end.y - origin.y)
    guard crop.width >= 16 && crop.height >= 16 else { throw Desktop.Failure("区域过小") }
    return Self(rect: crop)
  }

  func magnified(at focus: CGPoint, by factor: Int) -> Self {
    let next = min(Self.maximumZoom, zoom * factor)
    guard next > zoom else { return self }
    let w = rect.width * CGFloat(zoom) / CGFloat(next)
    let h = rect.height * CGFloat(zoom) / CGFloat(next)
    let x = min(max(rect.minX, focus.x - w / 2), rect.maxX - w)
    let y = min(max(rect.minY, focus.y - h / 2), rect.maxY - h)
    return Self(rect: CGRect(x: x, y: y, width: w, height: h), zoom: next)
  }

  func pixels(in image: CGImage, bounds: CGRect) -> CGRect {
    let sx = CGFloat(image.width) / bounds.width
    let sy = CGFloat(image.height) / bounds.height
    return CGRect(
      x: (rect.minX - bounds.minX) * sx, y: (rect.minY - bounds.minY) * sy,
      width: rect.width * sx, height: rect.height * sy
    ).integral
  }

  // Unlike a zoom, the outer capture limit must round inward. Never include
  // an extra row or column from an area excluded by the caller.
  static func captureLimit(_ edges: [Int], in image: CGImage) -> CGRect {
    let left = (edges[0] * image.width + 999) / 1000
    let top = (edges[1] * image.height + 999) / 1000
    let right = edges[2] * image.width / 1000
    let bottom = edges[3] * image.height / 1000
    return CGRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
  }

  // Use the actual integral Retina crop to map subsequent input back to Quartz.
  func aligned(to image: CGImage, bounds: CGRect, crop box: CGRect) -> Self {
    let sx = bounds.width / CGFloat(image.width), sy = bounds.height / CGFloat(image.height)
    let actual = CGRect(x: bounds.minX + box.minX * sx, y: bounds.minY + box.minY * sy,
                        width: box.width * sx, height: box.height * sy)
    return Self(rect: actual.intersection(bounds), zoom: zoom)
  }

  func normalized(_ obstacle: CGRect) -> [Int]? {
    let covered = rect.intersection(obstacle)
    guard !covered.isEmpty else { return nil }
    return [Int(floor((covered.minX - rect.minX) * 1000 / rect.width)),
            Int(floor((covered.minY - rect.minY) * 1000 / rect.height)),
            Int(ceil((covered.maxX - rect.minX) * 1000 / rect.width)),
            Int(ceil((covered.maxY - rect.minY) * 1000 / rect.height))]
  }
}

/// Bind once to a main window. A menu/popover opened by our click gets its
/// own tightly cropped image and coordinate system, even outside the main
/// window. Never capture the display, a different app or an adjacent document.
@MainActor final class WindowVision {
  typealias Failure = Desktop.Failure
  struct Changed: LocalizedError {
    var errorDescription: String? { "目标位置已变化，需要重新定位" }
  }
  private struct PrivateSurface: LocalizedError {
    var errorDescription: String? { "浮层包含敏感控件或未通过本机检查，未发送该截图" }
  }
  private struct PendingSurface: LocalizedError {
    var errorDescription: String? { "原窗口上方仍有未核实的浮窗，已停止" }
  }
  private let pid: pid_t
  private let windowID: CGWindowID
  private let surface: DrawingSurfaceGuard
  private(set) var penMenu = false
  private var surfaceID: CGWindowID
  var showingPopup: Bool { surfaceID != windowID }
  private var surfaceLayer = 0
  var canDismiss: Bool {
    showingPopup && (penMenu || surfaceLayer == Int(CGWindowLevelForKey(.popUpMenuWindow)))
  }
  // A sheet is already bound to a same-process, newly opened untitled
  // surface. Never reinterpret a menu or small floating palette as a canvas.
  var largeSheet: Bool {
    showingPopup && surfaceLayer == 0 && min(bounds.width, bounds.height) >= 240
  }

  func returnFromPalette() throws {
    guard showingPopup, surfaceLayer > 0,
      surfaceLayer < Int(CGWindowLevelForKey(.popUpMenuWindow)) else { return }
    try check()
    opening = nil
    surfaceID = windowID
    filter = nil
    image = nil
  }
  private var opening: (point: CGPoint, existing: Set<CGWindowID>, time: TimeInterval)?
  private var filter: SCContentFilter?
  private var image: CGImage?
  private var bounds = CGRect.zero
  // The caller may constrain the root view. A model-selected work area
  // can narrow it further, but can never expand that outer boundary.
  var allowedRegion: [Int]?
  private var rootSize: CGSize?
  private var workArea: [Int]?
  private(set) var view = WindowViewport(rect: .zero)

  private func baseView() throws -> WindowViewport {
    let whole = WindowViewport(rect: bounds)
    guard !showingPopup else { return whole }
    let base = try allowedRegion.map { try whole.selected($0) } ?? whole
    return try workArea.map { try base.selected($0) } ?? base
  }

  func focus(_ edges: [Int]?) throws -> Packet {
    try check()
    guard !showingPopup, edges == nil || (view.zoom == 1 && workArea == nil) else {
      throw Failure("请在主窗口全图上选择区域")
    }
    let old = workArea, oldView = view
    do {
      workArea = edges
      view = try baseView()
      return try encode()
    } catch {
      workArea = old
      view = oldView
      throw error
    }
  }
  private(set) var frame = 0
  private static var serial = 0

  private struct Window {
    let pid: pid_t
    let id: CGWindowID
    let layer: Int
    let rect: CGRect
    let titled: Bool

    init?(_ row: Packet) {
      guard let pid = row[kCGWindowOwnerPID as String] as? pid_t,
        let id = row[kCGWindowNumber as String] as? CGWindowID,
        let layer = row[kCGWindowLayer as String] as? Int,
        let box = row[kCGWindowBounds as String] as? Packet,
        let rect = CGRect(dictionaryRepresentation: box as CFDictionary),
        rect.width > 0, rect.height > 0,
        (row[kCGWindowAlpha as String] as? Double ?? 1) > 0
      else { return nil }
      self.pid = pid
      self.id = id
      self.layer = layer
      self.rect = rect
      titled = !(row[kCGWindowName as String] as? String ?? "").isEmpty
    }
  }

  private static func visible(_ pid: pid_t) throws -> [Window] {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
      let rows = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [Packet]
    else { throw Failure("前台应用已改变，已停止") }
    return rows.filter { $0[kCGWindowOwnerPID as String] as? pid_t == pid }.compactMap(Window.init)
  }

  // A single-window screenshot excludes the floating assistant panel.
  // Report only covered rectangles, never another window's content or title.
  func obstructions() -> [CGRect] {
    let rows = CGWindowListCopyWindowInfo(
      [.optionOnScreenAboveWindow, .excludeDesktopElements], surfaceID) as? [Packet] ?? []
    return rows.compactMap { row in
      guard let window = Window(row), window.pid != pid, window.rect.intersects(bounds),
        window.layer >= 0, window.layer <= Int(CGWindowLevelForKey(.popUpMenuWindow))
      else { return nil }
      let overlap = bounds.intersection(window.rect)
      guard Self.hit(CGPoint(x: overlap.midX, y: overlap.midY)) == Int(window.id) else { return nil }
      return overlap
    }
  }

  private static func hit(_ point: CGPoint) -> Int {
    let screenPoint = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
    return NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0)
  }

  func willClick(at point: CGPoint) throws {
    let ids = try Self.visible(pid).map(\.id)
    opening = (point, Set(ids), ProcessInfo.processInfo.systemUptime)
  }

  private func current() throws -> Window {
    let windows = try Self.visible(pid)
    guard let root = windows.firstIndex(where: { $0.id == windowID }) else {
      throw Failure("原目标窗口已关闭或隐藏，已停止")
    }
    for window in windows[..<root] {
      let parent = windows[root].rect
      // Capture/sharing badges are separate normal-level surfaces over
      // the title bar. They never become the target of an input event.
      if Self.titleBadge(window.rect, parent: parent) && surface.focusedBounds == parent { continue }
      if window.id == surfaceID { return window }
      if isSystemMenu(window, parent: parent) || isPenMenu(window, parent: parent) { return window }
      // AppKit menus can be separate, elevated windows. A popover may
      // instead be an untitled window at the same level as its parent.
      if let opening, ProcessInfo.processInfo.systemUptime - opening.time < 2,
        !opening.existing.contains(window.id),
        (window.layer > 0 || (window.layer == 0 && !window.titled)),
        window.layer <= Int(CGWindowLevelForKey(.popUpMenuWindow)),
        window.rect.insetBy(dx: -64, dy: -64).contains(opening.point),
        Self.hit(CGPoint(x: window.rect.midX, y: window.rect.midY)) == Int(window.id)
      {
        return window
      }
      if window.layer == 0 {
        // During an animation a same-owner overlay can briefly obscure its
        // parent. Do not bind to or capture it. A new focused window is final.
        if let opening, !opening.existing.contains(window.id),
          ProcessInfo.processInfo.systemUptime - opening.time < 2,
          surface.focusedBounds == parent {
          throw PendingSurface()
        }
        throw Failure("已切换到其他窗口，已停止")
      }
    }
    return windows[root]
  }

  static func titleBadge(_ rect: CGRect, parent: CGRect) -> Bool {
    rect.width <= 96 && rect.height <= 32 && rect.minY >= parent.minY &&
      rect.maxY <= parent.minY + 50 && parent.contains(rect)
  }

  // An NSMenu can already be open when a task starts or resumes. Bind
  // only the frontmost, untitled menu over the same focused parent.
  private func isSystemMenu(_ window: Window, parent: CGRect) -> Bool {
    window.layer == Int(CGWindowLevelForKey(.popUpMenuWindow)) &&
      !window.titled && window.rect.intersects(parent) && surface.focusedBounds == parent &&
      Self.hit(CGPoint(x: window.rect.midX, y: window.rect.midY)) == Int(window.id)
  }

  private func isPenMenu(_ window: Window, parent: CGRect) -> Bool {
    guard window.layer == 0, !window.titled,
      (110...300).contains(window.rect.width), window.rect.height > 150,
      parent.intersects(window.rect), surface.focusedBounds == parent else { return false }
    return surface.hasPen(at: CGPoint(x: window.rect.midX, y: window.rect.maxY + 8))
  }

  func verifyMenu() throws {
    let visible = try Self.visible(pid)
    guard canDismiss, let root = visible.first(where: { $0.id == windowID }),
      let menu = visible.first(where: { $0.id == surfaceID }),
      isSystemMenu(menu, parent: root.rect) || isPenMenu(menu, parent: root.rect) else { throw Changed() }
    try check()
  }

  init(_ app: NSRunningApplication) throws {
    pid = app.processIdentifier
    surface = DrawingSurfaceGuard(app)
    let focused = surface.focusedBounds
    let windows = try Self.visible(pid)
    guard let front = windows.first(where: { $0.layer == 0 && (focused == nil || $0.rect == focused) }) else {
      throw Failure("没有可操作的前台窗口")
    }
    windowID = front.id
    surfaceID = front.id
  }

  @discardableResult
  func check(at point: CGPoint? = nil) throws -> CGRect {
    try Task.checkCancellation()
    let front = try current()
    guard front.id == surfaceID, bounds.isEmpty || front.rect == bounds else { throw Changed() }
    if let point {
      guard front.rect.contains(point), Self.hit(point) == Int(front.id) else {
        throw Failure("鼠标落点被遮挡，请移开遮挡后重试")
      }
    }
    return front.rect
  }

  @discardableResult
  func checkDragging(start: CGPoint, cursor: CGPoint) throws -> CGPoint {
    try Task.checkCancellation()
    let current = try current()
    let expected = bounds.offsetBy(dx: cursor.x - start.x, dy: cursor.y - start.y)
    guard !showingPopup, current.id == windowID, current.rect.size == bounds.size,
      abs(current.rect.minX - expected.minX) <= 36, abs(current.rect.minY - expected.minY) <= 36
    else { throw Failure("窗口未跟随鼠标或窗口已切换，已停止拖动") }
    return CGPoint(x: expected.minX - current.rect.minX, y: expected.minY - current.rect.minY)
  }

  private func capture() async throws -> CGImage {
    let rect = try check()
    if filter == nil {
      let content = try await SCShareableContent.excludingDesktopWindows(
        true, onScreenWindowsOnly: true)
      guard
        let window = content.windows.first(where: {
          $0.windowID == surfaceID && $0.owningApplication?.processID == pid && $0.isOnScreen
        })
      else {
        try check()
        throw Failure("找不到目标窗口，请在 AntAct 设置 → 权限 中检查屏幕录制权限")
      }
      filter = SCContentFilter(desktopIndependentWindow: window)
    }
    guard let filter, try check() == rect else { throw Failure("截图前窗口已变化") }
    let config = SCStreamConfiguration()
    let scale = min(max(1, CGFloat(filter.pointPixelScale)), 4096 / max(rect.width, rect.height))
    config.width = max(1, Int((rect.width * scale).rounded()))
    config.height = max(1, Int((rect.height * scale).rounded()))
    config.ignoreShadowsSingleWindow = true
    config.includeChildWindows = false
    config.showsCursor = false
    config.shouldBeOpaque = true
    let shot = try await SCScreenshotManager.captureImage(
      contentFilter: filter, configuration: config)
    guard try check() == rect else { throw Failure("截图时窗口已变化") }
    return shot
  }

  // A small comparison tolerates a blinking caret or minor antialiasing.
  // No thumbnail is retained or sent to either model.
  static func similar(_ previous: CGImage, _ next: CGImage) -> Bool {
    guard previous.width == next.width, previous.height == next.height else { return false }
    let size = 96
    func sample(_ image: CGImage) -> [UInt8]? {
      var bytes = [UInt8](repeating: 0, count: size * size * 4)
      let ok = bytes.withUnsafeMutableBytes { ptr -> Bool in
        guard let ctx = CGContext(data: ptr.baseAddress, width: size, height: size,
          bitsPerComponent: 8, bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return true
      }
      return ok ? bytes : nil
    }
    guard let a = sample(previous), let b = sample(next) else { return false }
    var changes = 0
    for i in a.indices where abs(Int(a[i]) - Int(b[i])) > 14 {
      changes += 1
      if changes > 18 { return false }
    }
    return true
  }

  struct Reference {
    let image: CGImage
    let surface: CGWindowID
    let bounds: CGRect

    func matching(_ id: CGWindowID, in rect: CGRect) -> CGImage? {
      surface == id && bounds == rect ? image : nil
    }
  }

  var reference: Reference? {
    image.map { Reference(image: $0, surface: surfaceID, bounds: bounds) }
  }

  func snapshot(comparingTo baseline: Reference? = nil, strokes: [[CGPoint]]? = nil) async throws -> Packet {
    // A click can open/close a menu or animate the same window to a new
    // size. Only a fresh snapshot may adopt that geometry. Never replay input.
    for attempt in 0..<5 {
      try Task.checkCancellation()
      do {
        let next = try current()
        if surfaceID != next.id || bounds.size != next.rect.size { filter = nil }
        surfaceID = next.id
        surfaceLayer = next.layer
        penMenu = showingPopup && surface.focusedBounds.map { isPenMenu(next, parent: $0) } == true
        bounds = next.rect
        let shot = try await capture()
        if showingPopup {
          let allowed = await Task.detached { SurfacePrivacy.permitsPopup(shot) }.value
          guard allowed else { throw PrivateSurface() }
          try check()
        }
        if !showingPopup {
          if let rootSize, rootSize != bounds.size {
            guard allowedRegion == nil else { throw Failure("限定区域的窗口尺寸已变化，已停止") }
            workArea = nil
          }
          rootSize = bounds.size
        }
        image = shot
        view = try baseView()
        var result = try encode()
        if let previous = baseline?.matching(surfaceID, in: bounds) {
          result["unchanged"] = Self.similar(previous, shot)
          if let strokes {
            result["matchedStrokes"] = InkCheck.matched(strokes, before: previous, after: shot, in: bounds)
          }
        }
        return result
      } catch {
        try Task.checkCancellation()
        // ScreenCaptureKit can lose a window while a menu is fading out.
        // Re-evaluate only this app's bound surfaces before another capture.
        guard !(error is PrivateSurface), attempt < 4, error is Changed || error is PendingSurface || showingPopup else { throw error }
        filter = nil
        try await Task.sleep(for: .milliseconds(90))
      }
    }
    throw Changed()
  }

  func dragHint(excluding point: CGPoint, width: Int, height: Int) -> [Int]? {
    guard !showingPopup, let image, let space = WindowSpace.current(bounds),
      let gap = space.titleGap(in: image, excluding: point),
      view.rect.contains(gap), Self.hit(gap) == Int(windowID) else { return nil }
    return view.pixel(at: gap, width: width, height: height)
  }

  func zoom(at point: CGPoint, factor: Int) throws -> Packet {
    try check()
    view = view.magnified(at: point, by: factor)
    var result = try encode()
    if let w = result["width"] as? Int, let h = result["height"] as? Int {
      result["focusPixel"] = view.pixel(at: point, width: w, height: h)
    }
    return result
  }

  private func encode() throws -> Packet {
    guard let image else { throw Failure("缺少窗口截图") }
    var box = view.pixels(in: image, bounds: bounds)
    if let allowedRegion, !showingPopup {
      box = box.intersection(WindowViewport.captureLimit(allowedRegion, in: image))
    }
    guard !box.isEmpty, let crop = image.cropping(to: box) else {
      throw Failure("无法读取窗口截图")
    }
    view = view.aligned(to: image, bounds: bounds, crop: box)
    // Crop from the original pixels, never from a previously compressed JPEG.
    let longest = CGFloat(max(crop.width, crop.height))
    let scale = min(CGFloat(view.zoom), 1440 / longest)
    let w = max(1, Int((CGFloat(crop.width) * scale).rounded()))
    let h = max(1, Int((CGFloat(crop.height) * scale).rounded()))
    guard
      let context = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw Failure("无法准备窗口截图") }
    context.interpolationQuality = .high
    context.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
    guard let resized = context.makeImage() else { throw Failure("无法缩放窗口截图") }
    let bitmap = NSBitmapImageRep(cgImage: resized)
    for quality in [0.88, 0.68, 0.5] {
      if let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality]),
        jpeg.count <= 1_450_000
      {
        Self.serial += 1
        frame = Self.serial
        return [
          "ok": true, "frame": frame, "zoom": view.zoom, "width": w, "height": h,
          "viewport": WindowViewport(rect: bounds).normalized(view.rect) ?? [0, 0, 1000, 1000],
          "focusedRegion": !showingPopup && workArea != nil,
          "covered": obstructions().compactMap(view.normalized),
          "windowSpace": WindowSpace.current(bounds)?.room ?? [],
          "titleGap": dragHint(excluding: bounds.origin, width: w, height: h) ?? [],
          "popup": showingPopup, "penMenu": penMenu, "canDismiss": canDismiss, "jpeg": jpeg.base64EncodedString(),
        ]
      }
    }
    throw Failure("截图太大，未发送")
  }

  /// Detect a replaced button between inference and dispatch without sending
  /// another image. Small variations from a blinking caret are tolerated.
  func verifyTarget(at point: CGPoint) async throws {
    try check(at: point)
    let current = try await capture()
    let patch = WindowViewport(
      rect: CGRect(x: point.x - 14, y: point.y - 14, width: 28, height: 28).intersection(bounds))
    func sample(_ source: CGImage) throws -> [UInt8] {
      var bytes = [UInt8](repeating: 0, count: 16 * 16 * 4)
      guard let crop = source.cropping(to: patch.pixels(in: source, bounds: bounds)) else {
        throw Failure("无法核对点击位置")
      }
      try bytes.withUnsafeMutableBytes { buffer in
        guard
          let ctx = CGContext(
            data: buffer.baseAddress, width: 16, height: 16, bitsPerComponent: 8,
            bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Failure("无法核对点击位置") }
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 16, height: 16))
      }
      return bytes
    }
    guard let image else { throw Failure("截图已失效") }
    let before = try sample(image)
    let after = try sample(current)
    let changed = zip(before, after).filter { abs(Int($0) - Int($1)) > 35 }.count
    guard changed < 72 else { throw Changed() }
    try check(at: point)
  }
}
