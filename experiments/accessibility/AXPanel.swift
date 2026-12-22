import AppKit

// Allow the text field to take keyboard focus without activating AntAct.
private final class ActionWindow: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

@MainActor
final class AXPanel: NSObject, NSTextFieldDelegate {
  var onText: (String) -> Void = { _ in }
  var onMic: () -> Void = {}
  var onConfirm: () -> Void = {}
  var onCancel: () -> Void = {}
  var onQuit: () -> Void = {}
  var ready = true { didSet { refreshControls() } }
  var continuous: Bool { continuousToggle.state == .on }
  var withScreen: Bool { screenToggle.state == .on }
  var windowID: CGWindowID { CGWindowID(clamping: panel.windowNumber) }

  private var listening = false
  var pendingSpeech = false { didSet { refreshControls() } }
  private var busy = false
  private var confirmation = false
  private let panel: ActionWindow
  private let state = NSTextField(labelWithString: "")
  private let entry = NSTextField()
  private let send = NSButton(title: "提交", target: nil, action: nil)
  private let mic = NSButton(title: "说一句", target: nil, action: nil)
  private let continuousToggle = NSButton(checkboxWithTitle: "连续聆听", target: nil, action: nil)
  private let screenToggle = NSButton(checkboxWithTitle: "带屏幕", target: nil, action: nil)
  private let hint = NSTextField(labelWithString: "")
  private let confirm = NSButton(title: "确认执行", target: nil, action: nil)
  private let cancel = NSButton(title: "取消", target: nil, action: nil)
  private let report = NSTextView()
  private let taskSummary = NSTextField(labelWithString: "")
  private let taskList = NSTextView()
  private let teal = NSColor(calibratedRed: 0.46, green: 0.92, blue: 0.82, alpha: 1)

  override init() {
    let area = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
    panel = ActionWindow(
      contentRect: NSRect(x: area.midX - 300, y: area.minY + 32, width: 600, height: 454),
      styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
      backing: .buffered, defer: false)
    super.init()
    panel.title = "AntAct · 辅助功能"
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.becomesKeyOnlyIfNeeded = true
    panel.hidesOnDeactivate = false
    panel.isMovableByWindowBackground = true
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.appearance = NSAppearance(named: .darkAqua)
    panel.backgroundColor = NSColor(calibratedRed: 0.055, green: 0.09, blue: 0.14, alpha: 0.98)

    func add(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
      view.frame = NSRect(x: x, y: y, width: w, height: h)
      panel.contentView?.addSubview(view)
    }
    func button(_ view: NSButton, _ action: Selector, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat) {
      view.target = self
      view.action = action
      view.bezelStyle = .rounded
      view.keyEquivalent = ""
      add(view, x, y, w, 32)
    }
    func scrollingText(_ view: NSTextView, _ label: String, _ y: CGFloat, _ h: CGFloat) {
      let scroll = NSScrollView()
      add(scroll, 20, y, 560, h)
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = true
      scroll.autohidesScrollers = true
      view.setAccessibilityLabel(label)
      view.drawsBackground = false
      view.isEditable = false
      view.isSelectable = false
      view.isVerticallyResizable = true
      view.isHorizontallyResizable = false
      view.frame = scroll.contentView.bounds
      view.autoresizingMask = [.width]
      view.textContainer?.widthTracksTextView = true
      view.textContainer?.lineFragmentPadding = 0
      scroll.documentView = view
    }

    let brand = NSTextField(labelWithString: "AntAct   /   AX")
    brand.font = .systemFont(ofSize: 15, weight: .semibold)
    brand.textColor = teal
    add(brand, 20, 415, 119, 22)
    state.font = .systemFont(ofSize: 13, weight: .medium)
    state.lineBreakMode = .byTruncatingTail
    add(state, 143, 414, 362, 22)
    button(NSButton(title: "退出", target: nil, action: nil), #selector(quit), 513, 409, 73)

    entry.delegate = self
    entry.bezelStyle = .roundedBezel
    entry.usesSingleLineMode = true
    entry.font = .systemFont(ofSize: 15)
    entry.setAccessibilityLabel("文字指令")
    add(entry, 20, 372, 339, 29)
    button(send, #selector(submit), 362, 370, 108)
    button(mic, #selector(toggleMic), 470, 370, 116)

    // Long commands must remain inspectable before confirmation.
    scrollingText(report, "当前指令与操作预览", 270, 92)
    let divider = NSBox()
    divider.boxType = .separator
    add(divider, 20, 262, 560, 1)
    let taskTitle = NSTextField(labelWithString: "共享计划")
    taskTitle.font = .systemFont(ofSize: 14, weight: .semibold)
    taskTitle.textColor = teal
    add(taskTitle, 20, 234, 90, 21)
    taskSummary.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
    taskSummary.alignment = .right
    add(taskSummary, 116, 234, 464, 21)
    scrollingText(taskList, "本次会话最近 12 项任务与执行记录", 104, 123)
    updateTasks([])

    continuousToggle.state = .off
    continuousToggle.target = self
    continuousToggle.action = #selector(changeMode)
    continuousToggle.toolTip = "持续收音，收到新要求才会打断。说「停止执行」可以取消任务。"
    add(continuousToggle, 18, 69, 100, 22)
    screenToggle.state = .off
    screenToggle.toolTip = "开启后，每句语音会附带停顿时的主屏画面，自动排除本浮窗。"
    add(screenToggle, 120, 69, 80, 22)
    hint.font = .systemFont(ofSize: 12)
    hint.textColor = .secondaryLabelColor
    add(hint, 205, 69, 185, 20)
    button(cancel, #selector(cancelRequest), 396, 64, 80)
    button(confirm, #selector(approve), 477, 64, 109)
    confirm.bezelColor = .systemTeal
    let notice = NSTextField(wrappingLabelWithString:
      "打开应用、网页和站内搜索、普通按钮自动执行。高风险或不确定的操作需确认。\n语音和可选主屏发往 Ubuntu，指令、界面摘要和控件名发往 DeepSeek。本机记录保留两天。")
    notice.font = .systemFont(ofSize: 12)
    notice.textColor = .secondaryLabelColor
    add(notice, 20, 11, 560, 42)
    update(status: "准备就绪", heard: "", detail: "切到目标应用，再输入指令。",
           confirmation: false, listening: false, busy: false)
  }

  func show() { panel.orderFrontRegardless() }

  /// Render plans and completed steps independently. A proposal is never an execution receipt.
  func updateTasks(_ tasks: [[String: Any]]) {
    let states: [String: (String, NSColor)] = [
      "planning": ("规划中", .systemBlue), "proposed": ("已提议", .systemYellow),
      "running": ("执行中", teal), "completed": ("已完成", .systemGreen),
      "interrupted": ("已中断", .systemOrange), "failed": ("失败", .systemRed),
      "wait": ("无操作", .secondaryLabelColor),
    ]
    let recent = tasks.suffix(12)
    let content = NSMutableAttributedString()
    func append(_ text: String, _ color: NSColor, _ weight: NSFont.Weight = .regular) {
      content.append(NSAttributedString(string: text, attributes: [
        .foregroundColor: color, .font: NSFont.systemFont(ofSize: 13, weight: weight)]))
    }
    func line(_ text: String) -> String { text.split(whereSeparator: \.isNewline).joined(separator: " ") }
    if recent.isEmpty {
      taskSummary.stringValue = "暂无任务"
      taskSummary.textColor = .secondaryLabelColor
      append("提交指令后，这里会显示计划和实际执行的步骤。", .secondaryLabelColor)
    }
    for (index, task) in recent.enumerated() {
      let id = task["id"] as? Int ?? 0
      let key = task["state"] as? String ?? ""
      let (status, color) = states[key] ?? ("状态未知", .secondaryLabelColor)
      let plan = line(task["plan"] as? String ?? "")
      let steps = task["steps"] as? [String] ?? []
      if content.length > 0 { append("\n\n", .clear) }
      append("#\(id)   \(status)    ", color, .semibold)
      if let previous = task["supersedes"] as? Int, previous > 0 {
        append("接手 #\(previous)    ", .secondaryLabelColor)
      }
      append(line(task["text"] as? String ?? ""), .labelColor, .medium)
      if !plan.isEmpty && plan != "WAIT" && (key != "completed" || steps.isEmpty) {
        let action: String
        if plan.hasPrefix("OPEN ") { action = "打开「" + plan.dropFirst(5) + "」" }
        else if plan.hasPrefix("SEARCH ") { action = "搜索「" + plan.dropFirst(7) + "」" }
        else if plan.hasPrefix("SITE_SEARCH ") {
          let parts = plan.dropFirst(12).split(separator: "|", maxSplits: 1)
          action = parts.count == 2 ? "在" + parts[0] + "搜索「" + parts[1] + "」" : plan
        }
        else if plan.hasPrefix("PRESS ") {
          action = "按下 " + plan.dropFirst(6).replacingOccurrences(of: "|", with: " → ")
        } else { action = plan }
        if key == "completed" { append("\n    已执行   " + action, teal) }
        else {
          let label = (key == "interrupted" || key == "failed") ? "原计划" : "计划"
          append("\n    " + label + "   " + action, .secondaryLabelColor)
        }
      }
      if !steps.isEmpty {
        append("\n    已按下   " + steps.map(line).joined(separator: " → "), teal)
      }
      if index == recent.count - 1 {
        taskSummary.stringValue = "最近 \(recent.count) 项    ·    #\(id)  \(status)"
        taskSummary.textColor = color
      }
    }
    guard taskList.string != content.string else { return }
    taskList.textStorage?.setAttributedString(content)
    taskList.scrollRangeToVisible(NSRange(location: content.length, length: 0))
  }

  func updateMic(listening: Bool, note: String? = nil) {
    self.listening = listening
    refreshControls()
    if let note { hint.stringValue = note }
  }

  func update(status: String, heard: String, detail: String, confirmation: Bool,
              listening: Bool, busy: Bool) {
    state.stringValue = status
    state.toolTip = status
    state.textColor = listening ? teal : (confirmation ? .systemYellow : .labelColor)
    let content = NSMutableAttributedString()
    if !heard.isEmpty {
      content.append(NSAttributedString(string: "指令   " + heard + "\n", attributes: [
        .foregroundColor: teal, .font: NSFont.systemFont(ofSize: 14, weight: .medium)]))
    }
    content.append(NSAttributedString(string: detail, attributes: [
      .foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 17, weight: .medium)]))
    if report.string != content.string {
      report.textStorage?.setAttributedString(content)
      report.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }
    self.listening = listening
    self.busy = busy
    self.confirmation = confirmation
    refreshControls()
  }

  private func refreshControls() {
    let interrupt = busy || confirmation
    entry.isEnabled = ready
    entry.placeholderString = !ready ? "等待模型就绪…" :
      (interrupt ? "输入新指令，按回车打断当前任务" : "输入指令后按回车，或用语音")
    send.isEnabled = ready
    send.title = interrupt ? "打断并提交" : "提交"
    mic.isEnabled = ready || listening
    mic.title = listening ? (continuous ? "停止聆听" : "停止录音") :
      (continuous ? "开始聆听" : (interrupt ? "语音补充" : "说一句"))
    mic.bezelColor = listening ? .systemRed : nil
    continuousToggle.isEnabled = !listening
    screenToggle.isEnabled = !listening
    if continuous {
      hint.stringValue = listening ? "持续收音中，可随时改口" : "点开始聆听后持续收音"
    } else {
      hint.stringValue = interrupt ? "可用新指令打断" : "说一句后自动停麦"
    }
    cancel.isHidden = !interrupt && !listening && !pendingSpeech
    confirm.isHidden = !confirmation
    confirm.isEnabled = ready && confirmation && !busy && (!listening || continuous)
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
    guard confirm.isEnabled && !confirm.isHidden else { return }
    confirm.isEnabled = false
    releaseFocus()
    onConfirm()
  }
  @objc private func cancelRequest() { releaseFocus(); onCancel() }
  @objc private func quit() { releaseFocus(); onQuit() }
}
