import AppKit
import SkyfallCore

private struct Suggestion: Sendable {
    let route: String
    let score: Double
    let milliseconds: Int
    let limited: Bool
    let detail: String
}

// Serialize the blocking API calls without blocking the AppKit event loop.
private actor PreviewEngine {
    private let model: FfiModel
    init(_ model: FfiModel) { self.model = model }

    func warm() throws -> Int { Int(try model.ensureReady()) }

    func suggest(_ request: Request) throws -> Suggestion {
        let fields = try predict(request, model: model)
        var detail = fields["reply"] as? String ?? "当前没有可用的操作目标。"
        if let label = fields["label"] as? String {
            let verified = fields["verify"] as? String == "yes" ? "模型复核通过" : "模型复核未通过"
            detail = "「\(label)」   \(fields["target_id"] as? String ?? "")   ·   \(verified)"
        }
        return Suggestion(route: fields["route"] as? String ?? "none",
                          score: fields["route_p"] as? Double ?? 0,
                          milliseconds: fields["ms"] as? Int ?? 0,
                          limited: fields["limited"] as? Bool == true, detail: detail)
    }
}

// Keep the user's application in front when typing a request in the floating panel.
private final class PreviewWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor final class PreviewPanel: NSObject, NSWindowDelegate {
    private let panel = PreviewWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 202),
                                      styleMask: [.nonactivatingPanel, .titled, .closable],
                                      backing: .buffered, defer: false)
    private let input = NSTextField()
    private let mode = NSPopUpButton()
    private let go = NSButton()
    private let status = NSTextField(labelWithString: "正在加载本机模型…")
    private let action = NSTextField(labelWithString: "输入指令，查看模型建议的下一步")
    private let detail = NSTextField(wrappingLabelWithString: "首次加载会编译模型，请稍候。")
    private let engine: PreviewEngine
    private let accent = NSColor(srgbRed: 0.41, green: 0.86, blue: 0.78, alpha: 1)

    static func launch(_ model: FfiModel) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = PreviewPanel(model)
        controller.show()
        withExtendedLifetime(controller) { app.run() }
    }

    init(_ model: FfiModel) {
        engine = PreviewEngine(model)
        super.init()
    }

    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }

    private func show() {
        panel.title = "AntAct   /   Skyfall     ·     仅预览"
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = NSColor(srgbRed: 0.094, green: 0.11, blue: 0.14, alpha: 1)
        let root = panel.contentView!
        func add(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            root.addSubview(view)
            view.frame = NSRect(x: x, y: y, width: w, height: h)
        }
        mode.addItems(withTitles: ["示例界面", "前台控件", "仅文字"])
        mode.target = self
        mode.action = #selector(modeChanged)
        add(mode, 14, 161, 117, 27)
        status.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        status.textColor = accent
        status.alignment = .right
        add(status, 137, 166, 383, 17)
        input.placeholderString = "输入指令，回车预览"
        input.stringValue = "点击重新加载按钮"
        input.font = .systemFont(ofSize: 15)
        input.bezelStyle = .roundedBezel
        input.target = self
        input.action = #selector(submit)
        add(input, 16, 120, 417, 32)
        go.title = "预览"
        go.bezelStyle = .rounded
        go.controlSize = .large
        go.target = self
        go.action = #selector(submit)
        go.bezelColor = NSColor(srgbRed: 0.26, green: 0.27, blue: 0.7, alpha: 1)
        add(go, 439, 116, 87, 39)
        let box = NSBox()
        box.boxType = .custom
        box.borderWidth = 0
        box.cornerRadius = 10
        box.fillColor = .white.withAlphaComponent(0.06)
        add(box, 16, 14, 508, 94)
        action.font = .systemFont(ofSize: 16, weight: .semibold)
        action.lineBreakMode = .byTruncatingTail
        add(action, 29, 74, 482, 22)
        detail.textColor = .secondaryLabelColor
        detail.font = .systemFont(ofSize: 13)
        detail.maximumNumberOfLines = 3
        detail.isSelectable = true
        add(detail, 29, 19, 482, 49)
        setEnabled(false)
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - 270, y: frame.minY + 24))
        }
        panel.orderFrontRegardless()
        Task {
            do {
                let ms = try await engine.warm()
                status.stringValue = "Gemma 4 E2B  ·  本机就绪  ·  加载 \(ms) ms"
                setEnabled(true)
                modeChanged()
            } catch { fail(error) }
        }
    }

    private func setEnabled(_ ready: Bool) {
        input.isEnabled = ready
        mode.isEnabled = ready
        go.isEnabled = ready
    }

    @objc private func modeChanged() {
        action.stringValue = ["模拟浏览器", "读取当前应用的辅助功能控件", "仅使用本次输入"][mode.indexOfSelectedItem]
        detail.stringValue = [
            "可用控件有返回、前进、重新加载、地址和搜索栏、搜索图标和新建标签页。试试「按回车键」。",
            "切到目标应用，再在此浮窗提交。仅在提交时读取控件，模型在本机预测，不会操作应用。",
            "不读取屏幕或控件。试试「打开计算器」或「输入芒果TV」。"
        ][mode.indexOfSelectedItem]
    }

    @objc private func submit() {
        guard go.isEnabled else { return }
        let task = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { return }
        var request = Request(task: task)
        switch mode.indexOfSelectedItem {
        case 0:
            request.app = "Google Chrome"
            request.controls = ["返回", "前进", "重新加载", "地址和搜索栏", "搜索图标", "新建标签页"]
                .enumerated().map { i, label in
                    Node(id: "n1_\(i + 1)", role: i == 3 ? "AXTextField" : "AXButton", label: label)
                }
        case 1:
            do { request = try Request.front(task) }
            catch { fail(error); return }
        default: break
        }
        setEnabled(false)
        status.stringValue = "正在推理…"
        Task {
            defer { setEnabled(true) }
            do {
                let result = try await engine.suggest(request)
                render(result, app: request.app ?? "纯文本")
            } catch { fail(error) }
        }
    }

    private func fail(_ error: Error) {
        status.stringValue = "未生成建议"
        action.stringValue = "请检查输入或运行环境"
        detail.stringValue = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }

    private func render(_ result: Suggestion, app: String) {
        let names = ["open":"打开应用", "type":"输入", "press":"按键", "scroll":"滚动", "answer":"回答",
                     "ask":"需要澄清", "decline":"无法完成", "click":"点击"]
        let limited = result.limited ? " · 部分控件" : ""
        status.stringValue = "\(app)  ·  \(result.milliseconds) ms  ·  仅预览" + limited
        let warning = result.score < ROUTE_THRESHOLD ? " · 低置信度" : ""
        action.stringValue = "\(names[result.route] ?? result.route)   ·   动作得分 \(Int(result.score*100))%" + warning
        detail.stringValue = result.detail
    }
}
