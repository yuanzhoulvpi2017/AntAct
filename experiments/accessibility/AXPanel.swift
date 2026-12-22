import AppKit

private final class ActionWindow: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

private final class Canvas: NSView {
  override var isFlipped: Bool { true }
}

private extension NSColor {
  convenience init(_ rgb: Int) {
    self.init(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
              blue: CGFloat(rgb & 255) / 255, alpha: 1)
  }
}

/// Keep native checkbox interaction and accessibility. The selected recording
/// mode must stay legible even while the capture session locks both switches.
private final class ModeToggle: NSButton {
  override func draw(_ dirtyRect: NSRect) {
    let on = state == .on
    let track = NSRect(x: bounds.maxX - 26, y: bounds.midY - 7, width: 26, height: 14)
    let attributes: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 12, weight: .medium),
      .foregroundColor: NSColor(on ? 0xE4F7F1 : 0xBDC5D2)
    ]
    let text = title as NSString
    let size = text.size(withAttributes: attributes)
    text.draw(at: NSPoint(x: track.minX - 7 - ceil(size.width), y: floor(bounds.midY - size.height / 2)),
              withAttributes: attributes)
    NSColor(on ? 0x6DE3C3 : 0x414958).withAlphaComponent(isHighlighted ? 0.7 : 1).setFill()
    NSBezierPath(roundedRect: track, xRadius: 7, yRadius: 7).fill()
    NSColor(on ? 0x163731 : 0xD5DBE5).setFill()
    NSBezierPath(ovalIn: NSRect(x: track.minX + (on ? 14 : 2), y: track.minY + 2,
                               width: 10, height: 10)).fill()
  }
}

@MainActor
final class AXPanel: NSObject, NSTextFieldDelegate {
  var onText: (String) -> Void = { _ in }
  var onMic: () -> Void = {}
  var onConfirm: () -> Void = {}
  var onCancel: () -> Void = {}
  var onQuit: () -> Void = {}
  var continuous: Bool { continuousToggle.state == .on }
  var withScreen: Bool { screenToggle.state == .on }
  var windowID: CGWindowID { CGWindowID(clamping: panel.windowNumber) }
  private var ready = false, listening = false, active = false
  private let panel: ActionWindow
  private let root = Canvas()
  private let input = Canvas(), entry = NSTextField()
  private let send = NSButton(), mic = NSButton(), cancel = NSButton(), confirm = NSButton()
  private let screenToggle = ModeToggle(), continuousToggle = ModeToggle()
  private let modeLock = NSImageView()
  private let left = Canvas(), right = Canvas()
  private let leftScroll = NSScrollView(), rightScroll = NSScrollView()
  private let alert = Canvas()
  private var note: NSTextField!, leftState: NSTextField!, rightState: NSTextField!, clock: NSTextField!
  private let ink = NSColor(0xF3F5FA), muted = NSColor(0xA2AAB9), dim = NSColor(0x8792A5)
  private let teal = NSColor(0x6DE3C3), violet = NSColor(0xBAACFF), amber = NSColor(0xF9C57C)
  private let red = NSColor(0xFF9397), card = NSColor(0x1C2029), line = NSColor(0x313642)
  private var timeline = AXTimeline()
  private var timer: Timer?
  private var aConnected = false
  private var resumeObservation = false
  private let width: CGFloat, col: CGFloat, height: CGFloat

  @discardableResult
  private func add<T: NSView>(_ parent: NSView, _ view: T, _ x: CGFloat, _ y: CGFloat,
      _ w: CGFloat, _ h: CGFloat, _ fill: NSColor? = nil, _ radius: CGFloat = 0) -> T {
    view.frame = NSRect(x: x, y: y, width: w, height: h)
    if let fill {
      view.wantsLayer = true
      view.layer?.backgroundColor = fill.cgColor
      view.layer?.cornerRadius = radius
      view.layer?.cornerCurve = .continuous
    }
    parent.addSubview(view)
    return view
  }

  @discardableResult
  private func label(_ parent: NSView, _ text: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat,
    _ size: CGFloat, _ color: NSColor, _ weight: NSFont.Weight = .regular,
    align: NSTextAlignment = .left, lines: Int = 1, mono: Bool = false) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = mono ? .monospacedDigitSystemFont(ofSize: size, weight: weight) :
      .systemFont(ofSize: size, weight: weight)
    field.textColor = color
    field.alignment = align
    field.maximumNumberOfLines = lines
    field.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
    field.cell?.wraps = lines > 1
    field.toolTip = text.isEmpty ? nil : text
    let h = lines == 1 ? ceil(size + 6) : min(CGFloat(lines) * ceil(size + 6),
      ceil(field.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: w, height: 500)).height) + 2)
    return add(parent, field, x, y, w, h)
  }

  private func icon(_ view: NSView, _ name: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat,
                    _ color: NSColor) {
    let image = NSImageView()
    image.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
    image.symbolConfiguration = .init(pointSize: size - 2, weight: .medium)
    image.contentTintColor = color
    add(view, image, x, y, size, size)
  }

  private func button(_ parent: NSView, _ view: NSButton, _ title: String, _ symbol: String,
                      _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ color: NSColor,
                      _ fill: NSColor, _ action: Selector) {
    view.isBordered = false
    view.setButtonType(.momentaryChange)
    view.font = .systemFont(ofSize: 13, weight: .semibold)
    view.title = title
    view.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    view.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
    view.imageHugsTitle = true
    view.imageScaling = .scaleProportionallyDown
    view.contentTintColor = color
    view.target = self
    view.action = action
    add(parent, view, x, y, w, 30, fill, 7)
  }

  override init() {
    let area = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
    width = min(820, area.width - 24)
    col = floor((width - 28) / 2)
    height = min(328, area.height - 24)
    panel = ActionWindow(contentRect: NSRect(x: area.midX - width / 2, y: area.minY + 18,
      width: width, height: height), styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
      backing: .buffered, defer: false)
    super.init()
    panel.title = "AntAct"
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.becomesKeyOnlyIfNeeded = true
    panel.hidesOnDeactivate = false
    panel.isMovableByWindowBackground = true
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.appearance = NSAppearance(named: .darkAqua)
    panel.backgroundColor = NSColor(0x12151C)
    panel.contentView = root
    root.frame = NSRect(x: 0, y: 0, width: width, height: height)
    root.wantsLayer = true
    root.layer?.backgroundColor = panel.backgroundColor.cgColor
    root.layer?.cornerRadius = 16
    let header: CGFloat = 36
    let logo = add(root, Canvas(), 12, 7, 22, 22, NSColor(0x203D3B), 7)
    icon(logo, "waveform", 2, 2, 18, teal)
    label(root, "AntAct", 39, 8, 58, 15, ink, .bold)
    add(root, Canvas(), 103, 12, 1, 12, line)
    clock = label(root, AXTimeline.timestamp(Date()), 113, 10, 74, 12, muted, .medium, mono: true)
    clock.toolTip = "本地时间"
    modeLock.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "聆听时设置已锁定")
    modeLock.contentTintColor = dim
    modeLock.toolTip = "停止聆听后可修改设置"
    add(root, modeLock, width - 247, 11, 14, 14)
    for (i, toggle) in [continuousToggle, screenToggle].enumerated() {
      toggle.setButtonType(.switch)
      toggle.title = i == 0 ? "连续聆听" : "带屏幕"
      toggle.target = self
      toggle.action = #selector(changeMode)
      add(root, toggle, width - (i == 0 ? 229 : 126), 4, i == 0 ? 86 : 74, 28)
    }
    add(root, Canvas(), width - 39, 11, 1, 14, line)
    let close = NSButton()
    button(root, close, "", "xmark", width - 35, 3, 30, muted, .clear, #selector(quit))
    close.setAccessibilityLabel("退出")
    close.toolTip = "退出"
    for isA in [true, false] {
      let box = add(root, Canvas(), isA ? 10 : 18 + col, header, col, height - header - 58, card, 11)
      box.layer?.borderColor = NSColor(0x292F3A).cgColor
      box.layer?.borderWidth = 1
      icon(box, isA ? "text.bubble" : "checklist", 12, 9, 18, isA ? teal : violet)
      label(box, isA ? "指令记录" : "执行计划", 35, 8, 116, 15, ink, .semibold)
      let state = label(box, "", col - 157, 10, 145, 12, muted, .medium, align: .right)
      if isA { leftState = state } else { rightState = state }
      add(box, Canvas(), 11, 36, col - 22, 1, line)
      let scroll = isA ? leftScroll : rightScroll
      add(box, scroll, 2, 38, col - 4, box.bounds.height - 43)
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = true
      scroll.autohidesScrollers = true
      scroll.scrollerStyle = .overlay
      scroll.documentView = isA ? left : right
    }

    add(root, input, 10, height - 50, width - 20, 40, card, 10)
    input.layer?.borderWidth = 1
    input.layer?.borderColor = NSColor(0x383F4E).cgColor
    button(input, mic, "说一句", "mic.fill", 5, 5, 96, teal, NSColor(0x203D3B), #selector(toggleMic))
    entry.delegate = self
    entry.isBordered = false
    entry.drawsBackground = false
    entry.usesSingleLineMode = true
    entry.font = .systemFont(ofSize: 15)
    entry.textColor = ink
    entry.setAccessibilityLabel("文字指令")
    add(input, entry, 111, 10, 1, 22)
    button(input, send, "发送", "arrow.up", input.bounds.width - 77, 5, 72, ink, NSColor(0x5B51CC), #selector(submit))
    button(input, cancel, "中断", "stop.fill", send.frame.minX - 77, 5, 72, red,
           NSColor(0x3B262F), #selector(cancelRequest))
    add(root, alert, 10, 0, width - 20, 40, NSColor(0x3A3226), 10)
    note = label(alert, "", 12, 6, width - 158, 13, amber, .medium, lines: 3)
    button(alert, confirm, "确认执行", "checkmark", width - 134, 5, 104, ink,
           NSColor(0x70512F), #selector(approve))
    alert.isHidden = true
    controls(a: false, b: false, listening: false, active: false)
    drawTimeline()
    updateTasks([])
    status("正在连接")
  }

  func show() {
    panel.orderFrontRegardless()
    timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
  }

  private func tick() {
    clock.stringValue = AXTimeline.timestamp(Date())
    if listening && resumeObservation { status("观测中") }
  }

  func status(_ title: String, _ detail: String = "") {
    leftState.stringValue = title
    leftState.textColor = aConnected ? teal : muted
    resumeObservation = !detail.isEmpty || title == "开始聆听"
    if timeline.record(title, detail) { drawTimeline() }
  }

  private func emptyState(_ view: NSView, _ scroll: NSScrollView, _ symbol: String, _ text: String) {
    let y = max(6, scroll.contentSize.height / 2 - 25)
    icon(view, symbol, col / 2 - 16, y, 28, dim)
    label(view, text, 0, y + 32, col - 4, 14, muted, .medium, align: .center)
  }

  private func drawTimeline() {
    let atTop = leftScroll.contentView.bounds.minY < 3
    left.subviews.forEach { $0.removeFromSuperview() }
    if timeline.rows.isEmpty { emptyState(left, leftScroll, "text.bubble", "暂无指令") }
    var y: CGFloat = 8
    for (index, row) in timeline.rows.reversed().enumerated() {
      let tone: NSColor
      switch row.title {
      case "已下发", "已补充": tone = teal
      case "已中断": tone = amber
      case "未下发": tone = muted
      default: tone = red
      }
      let top = y
      add(left, Canvas(), 12, y + 6, 7, 7, tone, 3.5)
      let status = label(left, row.title, 26, y, 80, 13, tone, .semibold)
      status.sizeToFit()
      let stamp = label(left, AXTimeline.timestamp(row.time), col - 86, y + 1, 69,
                        12, dim, .medium, align: .right, mono: true)
      let x = status.frame.maxX + 6
      let available = stamp.frame.minX - 4 - x
      let detail = label(left, row.detail, 26, y + 18, col - 44, 14,
                         row.title == "未下发" ? muted : ink, lines: 4)
      if !row.detail.contains("\n") && detail.cell!.cellSize.width <= available {
        detail.frame = NSRect(x: x, y: top - 1, width: available, height: 21)
      }
      y = detail.frame.maxY + 7
      if index + 1 < timeline.rows.count {
        add(left, Canvas(), 15, top + 15, 1, y - top - 11, line)
      }
    }
    left.setFrameSize(NSSize(width: col - 4, height: max(leftScroll.contentSize.height, y)))
    if atTop { left.scroll(.zero) }
  }

  func updateTasks(_ tasks: [[String: Any]]) {
    let atTop = rightScroll.contentView.bounds.minY < 3
    right.subviews.forEach { $0.removeFromSuperview() }
    let phases: [String: (String, NSColor)] = [
      "planning": ("规划中", violet), "running": ("执行中", violet), "proposed": ("待确认", amber),
      "completed": ("已完成", teal), "interrupted": ("已中断", amber), "failed": ("失败", red),
      "pending": ("待执行", dim), "wait": ("未完成", amber), "recovering": ("调整中", amber)
    ]
    if tasks.isEmpty { emptyState(right, rightScroll, "checklist", "等待指令") }
    var y: CGFloat = 9
    for (index, row) in tasks.reversed().enumerated() {
      let state = row["state"] as? String ?? ""
      let (status, tint) = phases[state] ?? ("等待", muted)
      if index > 0 { add(right, Canvas(), 10, y, col - 24, 1, line); y += 9 }
      let title = index == 0 ? "本轮" : (index == 1 ? "上一轮" : "历史")
      let turn = label(right, title, 9, y + 1, 48, 12, index == 0 ? violet : dim, .semibold)
      turn.sizeToFit()
      let badge = add(right, Canvas(), col - 73, y - 1, 57, 20, tint.withAlphaComponent(0.10), 7)
      label(badge, status, 0, 2, 57, 12, tint, .semibold, align: .center)
      let x = turn.frame.maxX + 6
      let goal = label(right, row["text"] as? String ?? "", x, y - 1, badge.frame.minX - x - 6,
                       15, index == 0 ? ink : muted, .semibold, lines: 3)
      y = max(goal.frame.maxY, badge.frame.maxY) + 4
      if state == "recovering", let reason = row["detail"] as? String {
        y += label(right, reason, 9, y, col - 26, 12, amber, lines: 2).frame.height + 4
      }
      if state == "completed", let answer = row["answer"] as? String, !answer.isEmpty {
        y += label(right, answer, 9, y, col - 26, 14, teal, .medium, lines: 5).frame.height + 4
      }
      let items = row["items"] as? [[String: Any]] ?? []
      for item in items {
        let key = item["state"] as? String ?? "pending"
        let (name, color) = phases[key] ?? ("待执行", muted)
        let symbol = ["completed": "checkmark.circle.fill", "running": "circle.dotted",
                      "failed": "xmark.circle", "interrupted": "pause.circle",
                      "proposed": "exclamationmark.circle"][key] ?? "circle"
        icon(right, symbol, 11, y + 1, 15, color)
        let field = label(right, item["title"] as? String ?? "", 30, y, col - 105,
                          13, key == "pending" ? dim : muted, lines: 3)
        label(right, name, col - 78, y, 62, 12, color, align: .right)
        y += field.frame.height + 2
      }
      if let steps = row["steps"] as? [String], !steps.isEmpty && state != "completed" {
        y += label(right, "已按下   " + steps.joined(separator: " · "), 9, y, col - 26, 12, teal, lines: 2).frame.height + 6
      }
      if ["failed","wait"].contains(state), let reason = row["detail"] as? String {
        y += label(right, reason, 9, y, col - 26, 12, tint, lines: 3).frame.height + 5
      }
      y += 6
    }
    right.setFrameSize(NSSize(width: col - 4, height: max(rightScroll.contentSize.height, y)))
    if atTop { right.scroll(.zero) }
  }

  func controls(a: Bool, b: Bool, listening: Bool, active: Bool) {
    ready = a && b
    self.listening = listening
    self.active = active
    if a != aConnected || leftState.stringValue.isEmpty {
      leftState.stringValue = a ? "已就绪" : "加载中"
      leftState.textColor = a ? teal : muted
    }
    aConnected = a
    rightState.stringValue = b ? "已连接" : "连接中"
    rightState.textColor = b ? violet : muted
    refreshControls()
  }

  func approval(_ text: String?) {
    alert.isHidden = text == nil
    note.stringValue = text ?? ""
    note.toolTip = text
    confirm.isEnabled = text != nil
    if text != nil {
      let bounds = NSRect(x: 0, y: 0, width: note.frame.width, height: 100)
      let linesHeight = min(59, ceil(note.cell!.cellSize(forBounds: bounds).height) + 2)
      let h = max(40, linesHeight + 12)
      alert.frame.size.height = h
      alert.frame.origin.y = input.frame.minY - h - 7
      note.frame.size.height = linesHeight
      note.frame.origin.y = floor((h - linesHeight) / 2)
      confirm.frame.origin.y = floor((h - confirm.frame.height) / 2)
    }
    // Keep the current plan and the latest observation visible above approval.
    for scroll in [leftScroll, rightScroll] {
      guard let box = scroll.superview else { continue }
      let bottom = text == nil ? box.bounds.height : alert.frame.minY - box.frame.minY
      scroll.frame.size.height = max(0, bottom - scroll.frame.minY - 5)
    }
  }

  private func refreshControls() {
    entry.isEnabled = ready
    entry.placeholderString = ready ? (active ? "补充要求，或输入新的指令…" : "输入指令，按回车发送…") : "正在连接…"
    send.isEnabled = ready
    mic.isEnabled = ready || listening
    mic.title = listening ? "停止聆听" : (continuous ? "开始聆听" : "说一句")
    mic.contentTintColor = listening ? red : teal
    modeLock.isHidden = !listening
    for toggle in [continuousToggle, screenToggle] {
      toggle.isEnabled = !listening
      toggle.toolTip = listening ? modeLock.toolTip : nil
    }
    cancel.isHidden = !active && !listening
    let trailing = cancel.isHidden ? send : cancel
    entry.frame.size.width = max(0, trailing.frame.minX - entry.frame.minX - 8)
  }
  private func releaseFocus() {
    panel.makeFirstResponder(nil)
    if panel.isKeyWindow { panel.resignKey() }
  }

  // Handle Return only in the editor. Neither confirmation nor cancellation is a default button.
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard control === entry, selector == #selector(NSResponder.insertNewline(_:)),
          !textView.hasMarkedText() else { return false }
    submit()
    return true
  }

  @objc private func submit() {
    guard entry.isEnabled else { return }
    releaseFocus()
    let text = entry.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    entry.stringValue = ""
    onText(text)
  }

  @objc private func changeMode() { refreshControls() }
  @objc private func toggleMic() {
    guard ready || listening else { return }
    releaseFocus()
    onMic()
  }
  @objc private func approve() {
    guard confirm.isEnabled && !alert.isHidden else { return }
    confirm.isEnabled = false
    releaseFocus()
    onConfirm()
  }
  @objc private func cancelRequest() { releaseFocus(); onCancel() }
  @objc private func quit() { releaseFocus(); onQuit() }
}
