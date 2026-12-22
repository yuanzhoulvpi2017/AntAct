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
  private let entry = NSTextField()
  private let send = NSButton(), mic = NSButton(), cancel = NSButton(), confirm = NSButton()
  private let screenToggle = NSButton(), continuousToggle = NSButton()
  private let left = Canvas(), right = Canvas()
  private let leftScroll = NSScrollView(), rightScroll = NSScrollView()
  private let alert = Canvas()
  private var note: NSTextField!, leftState: NSTextField!, rightState: NSTextField!, elapsed: NSTextField!
  private let ink = NSColor(0xF3F5FA), muted = NSColor(0xA2AAB9), dim = NSColor(0x8792A5)
  private let teal = NSColor(0x6DE3C3), violet = NSColor(0xBAACFF), amber = NSColor(0xF9C57C)
  private let red = NSColor(0xFF9397), card = NSColor(0x1C2029), line = NSColor(0x313642)
  private let start = ProcessInfo.processInfo.systemUptime
  private var timeline = AXTimeline()
  private var timer: Timer?
  private var aConnected = false
  private var lastStatus = ""
  private var second: Int { Int(ProcessInfo.processInfo.systemUptime - start) }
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
    add(parent, view, x, y, w, 34, fill, 9)
  }

  override init() {
    let area = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
    width = min(872, area.width - 24)
    col = floor((width - 48) / 2)
    height = min(532, area.height - 24)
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
    let logo = add(root, Canvas(), 20, 15, 30, 30, NSColor(0x203D3B), 9)
    icon(logo, "waveform", 4, 4, 22, teal)
    label(root, "AntAct", 59, 17, 102, 19, ink, .bold)
    elapsed = label(root, "00:00", width - 161, 21, 80, 13, muted, .medium, align: .right, mono: true)
    add(root, Canvas(), width - 66, 20, 1, 19, line)
    let close = NSButton()
    button(root, close, "", "xmark", width - 56, 13, 36, muted, .clear, #selector(quit))
    close.setAccessibilityLabel("退出")
    close.toolTip = "退出"
    for isA in [true, false] {
      let box = add(root, Canvas(), isA ? 18 : 30 + col, 60, col, height - 183, card, 16)
      box.layer?.borderColor = NSColor(0x292F3A).cgColor
      box.layer?.borderWidth = 1
      let accent = isA ? teal : violet
      let tag = add(box, Canvas(), 16, 15, 26, 26, accent.withAlphaComponent(0.12), 8)
      label(tag, isA ? "A" : "B", 0, 4, 26, 14, accent, .bold, align: .center)
      label(box, isA ? "观察时间线" : "共享计划", 50, 17, 140, 16, ink, .semibold)
      let state = label(box, "", col - 166, 20, 147, 12, muted, .medium, align: .right)
      if isA { leftState = state } else { rightState = state }
      add(box, Canvas(), 16, 55, col - 32, 1, line)
      let scroll = isA ? leftScroll : rightScroll
      add(box, scroll, 2, 60, col - 4, box.bounds.height - 70)
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = true
      scroll.autohidesScrollers = true
      scroll.scrollerStyle = .overlay
      scroll.documentView = isA ? left : right
    }

    let input = add(root, Canvas(), 18, height - 109, width - 36, 52, card, 13)
    input.layer?.borderWidth = 1
    input.layer?.borderColor = NSColor(0x383F4E).cgColor
    icon(input, "text.cursor", 15, 16, 20, muted)
    entry.delegate = self
    entry.isBordered = false
    entry.drawsBackground = false
    entry.usesSingleLineMode = true
    entry.font = .systemFont(ofSize: 15)
    entry.textColor = ink
    entry.setAccessibilityLabel("文字指令")
    add(input, entry, 44, 15, width - 195, 25)
    button(input, send, "发送", "arrow.up", width - 127, 9, 81, ink, NSColor(0x5B51CC), #selector(submit))
    button(root, mic, "说一句", "mic.fill", 18, height - 46, 112, teal, NSColor(0x203D3B), #selector(toggleMic))
    for (i, toggle) in [continuousToggle, screenToggle].enumerated() {
      toggle.setButtonType(.switch)
      toggle.title = i == 0 ? "连续聆听" : "带屏幕"
      toggle.font = .systemFont(ofSize: 13, weight: .medium)
      toggle.target = self
      toggle.action = #selector(changeMode)
      add(root, toggle, 150 + CGFloat(i) * 108, height - 41, 102, 24)
    }
    button(root, cancel, "中断", "stop.fill", width - 111, height - 46, 93, red,
           NSColor(0x3B262F), #selector(cancelRequest))
    add(root, alert, 18, height - 201, width - 36, 77, NSColor(0x3A3226), 12)
    note = label(alert, "", 14, 10, width - 192, 13, amber, .medium, lines: 3)
    note.frame.size.height = 59
    button(alert, confirm, "确认执行", "checkmark", width - 167, 21, 116, ink,
           NSColor(0x70512F), #selector(approve))
    alert.isHidden = true
    controls(a: false, b: false, listening: false, active: false)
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
    elapsed.stringValue = AXTimeline.timestamp(second)
    if listening && !["正在听", "听写中", "理解中", "观察画面"].contains(lastStatus) {
      status("观测中")
    }
  }

  func status(_ title: String, _ detail: String = "", transient: Bool = false) {
    lastStatus = title
    leftState.stringValue = title
    leftState.textColor = aConnected ? teal : muted
    if transient { return }
    timeline.record(title, detail, at: second, interval: detail.isEmpty)
    drawTimeline()
  }

  private func drawTimeline() {
    let atTop = leftScroll.contentView.bounds.minY < 3
    left.subviews.forEach { $0.removeFromSuperview() }
    var y: CGFloat = 12
    for row in timeline.rows.reversed() {
      let tone = ["已下发", "已补充"].contains(row.title) ? teal :
        (row.title == "已中断" ? amber : muted)
      let time = AXTimeline.timestamp(row.start) +
        (row.end > row.start ? " – " + AXTimeline.timestamp(row.end) : "")
      add(left, Canvas(), 22, y + 5, 8, 8, tone, 4)
      label(left, row.title, 42, y - 1, 130, 13, tone, .semibold)
      label(left, time, col - 166, y, 143, 12, dim, .medium, align: .right, mono: true)
      let top = y
      y += 22
      if !row.detail.isEmpty {
        let field = label(left, row.detail, 42, y, col - 68, 14, ink, lines: 4)
        y += field.frame.height + 4
      }
      if row != timeline.rows.first { add(left, Canvas(), 25.5, top + 17, 1, y - top + 3, line) }
      y += 18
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
      "pending": ("待执行", dim), "wait": ("未完成", amber)
    ]
    if tasks.isEmpty {
      let y = max(35, rightScroll.contentSize.height / 2 - 49)
      icon(right, "checklist", col / 2 - 19, y, 34, dim)
      label(right, "等待指令", 0, y + 47, col - 4, 15, muted, .medium, align: .center)
    }
    var y: CGFloat = 11
    for (index, row) in tasks.reversed().enumerated() {
      let state = row["state"] as? String ?? ""
      let (status, tint) = phases[state] ?? ("等待", muted)
      let id = row["id"] as? Int ?? 0
      let parent = row["supersedes"] as? Int ?? 0
      if index > 0 { add(right, Canvas(), 16, y, col - 36, 1, line); y += 16 }
      let title = (index == 0 ? "本轮" : (index == 1 ? "上一轮" : "历史")) + "  B\(id)"
        + (parent > 0 ? "  ·  接手 B\(parent)" : "")
      label(right, title, 15, y, col - 127, 12, index == 0 ? violet : dim, .semibold)
      let badge = add(right, Canvas(), col - 88, y - 3, 66, 23, tint.withAlphaComponent(0.10), 7)
      label(badge, status, 0, 3, 66, 12, tint, .semibold, align: .center)
      y += 26
      let goal = label(right, row["text"] as? String ?? "", 15, y, col - 38, 15,
                       index == 0 ? ink : muted, .semibold, lines: 3)
      y += goal.frame.height + 8
      let items = row["items"] as? [[String: Any]] ?? []
      for item in items {
        let key = item["state"] as? String ?? "pending"
        let (name, color) = phases[key] ?? ("待执行", muted)
        let symbol = ["completed": "checkmark.circle.fill", "running": "circle.dotted",
                      "failed": "xmark.circle", "interrupted": "pause.circle",
                      "proposed": "exclamationmark.circle"][key] ?? "circle"
        icon(right, symbol, 17, y + 1, 16, color)
        let field = label(right, item["title"] as? String ?? "", 39, y, col - 127,
                          13, key == "pending" ? dim : muted, lines: 3)
        label(right, name, col - 85, y, 62, 12, color, align: .right)
        y += field.frame.height + 7
      }
      if let steps = row["steps"] as? [String], !steps.isEmpty && state != "completed" {
        y += label(right, "已按下   " + steps.joined(separator: " · "), 16, y, col - 42, 12, teal, lines: 2).frame.height + 6
      }
      if ["failed","wait"].contains(state), let reason = row["detail"] as? String {
        y += label(right, reason, 16, y, col - 42, 12, tint, lines: 3).frame.height + 5
      }
      y += 12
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
    // Keep the current plan and the latest observation visible above approval.
    for scroll in [leftScroll, rightScroll] {
      scroll.frame.size.height = height - 253 - (text == nil ? 0 : 83)
    }
    note.stringValue = text ?? ""
    note.toolTip = text
    confirm.isEnabled = text != nil
  }

  private func refreshControls() {
    entry.isEnabled = ready
    entry.placeholderString = ready ? (active ? "补充要求，或输入新的指令…" : "输入指令，按回车发送…") : "正在连接 A 和 B…"
    send.isEnabled = ready
    mic.isEnabled = ready || listening
    mic.title = listening ? "停止聆听" : (continuous ? "开始聆听" : "说一句")
    mic.contentTintColor = listening ? red : teal
    continuousToggle.isEnabled = !listening
    screenToggle.isEnabled = !listening
    cancel.isHidden = !active && !listening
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
