import AppKit
import SkyfallCore

private final class PilotWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor final class PilotPanel: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    private let panel = PilotWindow(contentRect: NSRect(x: 0, y: 0, width: 610, height: 252),
                                    styleMask: [.nonactivatingPanel, .titled, .closable],
                                    backing: .buffered, defer: false)
    private let engine: PilotEngine
    private let voice = PilotVoice()
    private var pilot: Pilot!
    private var ready = false
    private let modes = NSSegmentedControl(labels: ["演练","预览","控制"], trackingMode: .selectOne, target: nil, action: nil)
    private let vision = NSButton(checkboxWithTitle: "看窗口", target: nil, action: nil)
    private let mic = NSButton()
    private let state = NSTextField(labelWithString: "")
    private let goal = NSTextField(labelWithString: "")
    private let transcript = NSTextView()
    private let input = NSTextField()
    private let send = NSButton(), ask = NSButton(), hold = NSButton(), stop = NSButton(), confirm = NSButton()
    private let mint = NSColor(srgbRed: 0.42, green: 0.88, blue: 0.76, alpha: 1)
    private var voiceState = ""
    private var monitor: Any?
    private var lastEscape: TimeInterval = 0

    static func launch(_ model: FfiModel) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = PilotPanel(model)
        controller.show()
        withExtendedLifetime(controller) { app.run() }
    }

    init(_ model: FfiModel) { engine = PilotEngine(model); super.init() }

    func windowWillClose(_ notification: Notification) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        voice.stop()
        pilot.cancel()
        NSApp.terminate(nil)
    }

    private func show() {
        panel.title = "AntAct    ·    Pilot"
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = NSColor(srgbRed: 0.075, green: 0.086, blue: 0.114, alpha: 1)
        let root = panel.contentView!
        func add(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            root.addSubview(view)
            view.frame = NSRect(x: x, y: y, width: w, height: h)
        }
        func button(_ view: NSButton, _ title: String, _ action: Selector, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat) {
            view.title = title
            view.bezelStyle = .rounded
            view.target = self
            view.action = action
            add(view, x, y, w, 32)
        }
        modes.selectedSegment = 0
        modes.target = self
        modes.action = #selector(configure)
        add(modes, 12, 215, 186, 28)
        vision.target = self
        vision.action = #selector(configure)
        add(vision, 207, 217, 82, 24)
        state.alignment = .right
        state.font = .systemFont(ofSize: 12, weight: .medium)
        state.textColor = mint
        add(state, 293, 219, 300, 19)
        goal.font = .systemFont(ofSize: 15, weight: .semibold)
        goal.lineBreakMode = .byTruncatingMiddle
        add(goal, 17, 187, 576, 22)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 9
        add(scroll, 15, 83, 580, 98)
        transcript.isEditable = false
        transcript.isSelectable = true
        transcript.backgroundColor = NSColor(white: 1, alpha: 0.06)
        transcript.textContainerInset = NSSize(width: 7, height: 6)
        transcript.frame = NSRect(origin: .zero, size: scroll.contentSize)
        transcript.isVerticallyResizable = true
        transcript.autoresizingMask = [.width]
        transcript.textContainer?.widthTracksTextView = true
        scroll.documentView = transcript
        scroll.drawsBackground = false
        input.placeholderString = "输入指令或改口，回车提交"
        input.bezelStyle = .roundedBezel
        input.font = .systemFont(ofSize: 14)
        input.target = self
        input.action = #selector(submit)
        input.delegate = self
        add(input, 15, 45, 421, 30)
        button(ask, "只问", #selector(question), 439, 44, 72)
        button(send, "运行", #selector(submit), 511, 44, 89)
        send.bezelColor = .systemIndigo
        button(mic, "开始聆听", #selector(listen), 10, 7, 102)
        button(confirm, "确认本次操作", #selector(approve), 264, 7, 145)
        confirm.bezelColor = .systemOrange
        button(hold, "暂停", #selector(toggle), 414, 7, 92)
        button(stop, "取消", #selector(cancel), 508, 7, 92)
        stop.contentTintColor = .systemRed
        let hint = NSTextField(labelWithString: "Skyfall  ·  本机推理")
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 12)
        add(hint, 121, 14, 138, 18)
        configure()
        voice.status = { [weak self] note in
            guard let self else { return }
            self.voiceState = note
            if !self.voice.active && self.pilot.phase == .listening { self.pilot.pause() }
            self.render()
        }
        voice.onset = { [weak self] in self?.pilot.onset() ?? -1 }
        voice.final = { [weak self] text, id in self?.pilot.transcript(text, token: id) }
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - 305, y: frame.minY + 24))
        }
        panel.orderFrontRegardless()
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 && !event.isARepeat { self?.escape() }
        }
        Task {
            do {
                _ = try await engine.warm()
                ready = true
                render()
            } catch { state.stringValue = "加载失败"; transcript.string = error.localizedDescription }
        }
    }

    @objc private func configure() {
        if voice.active { voice.stop() }
        voiceState = ""
        pilot?.cancel()
        let mode: Pilot.Mode = [.sandbox, .preview, .control][modes.selectedSegment]
        if mode == .sandbox { vision.state = .off }
        vision.isEnabled = mode != .sandbox
        let desk: PilotDesktop = mode == .sandbox ? PracticeDesktop() : MacDesktop(vision: vision.state == .on)
        pilot = Pilot(mode: mode, desktop: desk, settle: mode == .sandbox ? 60_000_000 : 350_000_000,
                      interpret: { [engine] text in try await engine.interpret(text) },
                      effect: { [engine] in try await engine.effect(goal: $0, action: $1, app: $2) }) {
            [engine] turn in try await engine.next(turn)
        }
        pilot.changed = { [weak self] in self?.render() }
        input.stringValue = mode == .sandbox ? "打开浏览器，然后搜索芒果TV" : ""
        render()
    }

    private func render() {
        guard let pilot else { return }
        let p = pilot.phase
        let tips = ["离线演练  ·  模拟浏览器，不操作真实应用", "预览  ·  只读前台窗口，显示下一步",
                    "控制  ·  将在前台应用中执行操作"]
        let help = ["直接运行示例，观察每一步。执行中可以随时输入新的要求。", "切到目标应用，在此处输入任务。需要辅助功能权限。",
                    "切到目标应用后提交任务。Esc 暂停，连续按两次取消。"]
        let i = modes.selectedSegment
        goal.stringValue = pilot.goal.isEmpty ? tips[i] : pilot.goal
        let lines = pilot.events.isEmpty ? [help[i]] : pilot.events
        let trace = NSMutableAttributedString()
        for (index, line) in lines.enumerated() {
            let current = index == lines.count - 1
            let color: NSColor = current ? (p == .confirmation ? .systemOrange : mint) : .secondaryLabelColor
            let style = NSMutableParagraphStyle()
            style.paragraphSpacing = 3
            trace.append(NSAttributedString(string: (index == 0 ? "" : "\n") + line, attributes: [
                .font:NSFont.systemFont(ofSize: 13, weight: current ? .medium : .regular),
                .foregroundColor:color, .paragraphStyle:style]))
        }
        transcript.textStorage?.setAttributedString(trace)
        transcript.scrollToEndOfDocument(nil)
        state.stringValue = ready ? [voiceState, p.rawValue].filter { !$0.isEmpty }.joined(separator: "  ·  ") : "正在加载本机模型…"
        state.textColor = p == .confirmation || p == .paused ? .systemOrange : mint
        send.title = i == 1 ? "预览" : "运行"
        mic.title = voice.active ? "停止聆听" : "开始聆听"
        hold.title = pilot.isActive || p == .confirmation || p == .listening ? "暂停" : "继续"
        hold.isEnabled = pilot.isActive || p == .confirmation || p == .listening || (p == .paused && !pilot.goal.isEmpty)
        stop.isEnabled = pilot.isActive || !pilot.goal.isEmpty || p == .listening
        confirm.isHidden = p != .confirmation
        for control in [input as NSControl, send, mic, ask] { control.isEnabled = ready }
    }

    func controlTextDidChange(_ notification: Notification) {
        if pilot.isActive || pilot.phase == .confirmation || pilot.phase == .listening {
            voice.discard()
            pilot.pause()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) { escape(); return true }
        return false
    }

    private func escape() {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastEscape < 1 { cancel() }
        else if pilot.isActive || pilot.phase == .confirmation || pilot.phase == .listening {
            voice.discard()
            pilot.pause()
        }
        lastEscape = now
    }

    private func dispatch(_ question: Bool) {
        let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ready, !text.isEmpty else { return }
        input.stringValue = ""
        panel.makeFirstResponder(nil)
        panel.resignKey()
        voice.discard()
        pilot.submit(text, readOnly: question)
    }
    @objc private func question() { dispatch(true) }
    @objc private func submit() { dispatch(false) }
    @objc private func approve() { pilot.approve() }
    @objc private func cancel() { voice.discard(); pilot.cancel() }
    @objc private func toggle() {
        voice.discard()
        if hold.title == "暂停" { pilot.pause() } else { pilot.resume() }
    }
    @objc private func listen() {
        if voice.active { voice.stop() }
        else { Task { await voice.start() } }
    }
}
