import AppKit
import ScreenCaptureKit

/// Every real operation is bound to the very AX catalog used to plan it.
@MainActor final class MacDesktop: PilotDesktop {
    private var catalog = AXCatalog()
    private let recent = AXCatalog.RecentInput()
    private var inventory: [InstalledApp]?
    private let vision: Bool
    var pressed: (String) -> Void = { _ in }
    init(vision: Bool) { self.vision = vision }
    func reset() { recent.clear() }

    func observe() async throws -> Surface {
        let ax = AXCatalog(recent: recent)
        ax.shouldStop = { Task.isCancelled }
        guard let active = NSWorkspace.shared.frontmostApplication, active.processIdentifier != getpid()
        else { throw PilotIssue("请先切到目标应用") }
        let pid = active.processIdentifier
        let packet = try ax.capture(includeApps: false, expectedPID: pid, allowEmptyWindow: true)
        let app = active.localizedName ?? ""
        let title = packet["title"] as? String ?? ""
        let rows = packet["controls"] as? [[String: Any]] ?? []
        var surface = Surface(title: clean(app, limit: 50), items: [])
        var evidence = [title == app ? "" : title]
        for row in rows {
            guard let id = row["id"] as? String, let label = row["label"] as? String,
                  let actions = row["actions"] as? [String] else { continue }
            let name = clean(label, limit: 70).trimmingCharacters(in: .whitespacesAndNewlines)
            if actions.isEmpty {
                if row["role"] as? String == "AXStaticText" && !name.isEmpty { evidence.append(name) }
                continue
            }
            let alias = name.isEmpty ? id : name
            surface.items.append(.init(id: id, name: alias, actions: actions, focused: row["focused"] as? Bool == true))
            if let order = row["order"] as? Int { evidence.append("\(order) \(alias)") }
        }
        // Do not let inference choose an arbitrary instance of a repeated label.
        let counts = Dictionary(grouping: surface.items, by: \.name).mapValues(\.count)
        surface.items.removeAll { counts[$0.name] != 1 }
        surface.evidence = clean(evidence.filter { !$0.isEmpty }.joined(separator: " "), limit: 220)
        if vision {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let choices = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 }
            let matching = choices.filter { !($0.title ?? "").isEmpty && $0.title == title }
            guard let window = matching.count == 1 ? matching.first : (choices.count == 1 ? choices.first : nil),
                  window.frame.width > 1, window.frame.height > 1 else { throw PilotIssue("无法唯一确定前台窗口") }
            try Task.checkCancellation()
            try ax.checkSnapshot()
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let config = SCStreamConfiguration()
            let scale = min(1, 1152 / max(window.frame.width, window.frame.height))
            config.width = Int(window.frame.width * scale)
            config.height = Int(window.frame.height * scale)
            config.showsCursor = false
            let picture = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            try Task.checkCancellation()
            try ax.checkSnapshot()
            guard let png = NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:])
            else { throw PilotIssue("无法编码窗口图像") }
            let root = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let temp = root.appendingPathComponent("temp", isDirectory: true)
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let file = temp.appendingPathComponent("pilot-" + UUID().uuidString + ".png")
            guard FileManager.default.createFile(atPath: file.path, contents: png, attributes: [.posixPermissions: 0o600])
            else { throw PilotIssue("无法写入临时图像") }
            surface.image = file
        }
        catalog = ax
        return surface
    }

    func prepare(_ plan: AXCatalog.Plan, effect: AXCatalog.Effect) throws -> (title: String, approval: Bool) {
        try catalog.checkSnapshot()
        if case .open = plan {
            if inventory == nil { inventory = InstalledApp.discover() }
            catalog.loadInventory(inventory ?? [])
        }
        let text = try catalog.describe(plan, effect: effect)
        return (text, !catalog.canAutoPerform(plan))
    }

    func perform(_ plan: AXCatalog.Plan, approved: Bool) async throws -> String {
        try catalog.checkSnapshot()
        catalog.onPressed = pressed
        return try await catalog.perform(plan, approved: approved)
    }
}

/// A deterministic environment, not an alternate planner. All decisions still come from Skyfall.
@MainActor final class PracticeDesktop: PilotDesktop {
    var pressed: (String) -> Void = { _ in }
    private(set) var app = "桌面"
    private(set) var draft = ""
    private(set) var result = ""
    func reset() { app = "桌面"; draft = ""; result = "" }
    func observe() async throws -> Surface {
        var surface = Surface(title: app, items: [])
        if app == "Google Chrome" {
            let filled = !draft.isEmpty && result.isEmpty
            surface.items = [
                .init(id: "back", name: "返回", actions: ["press"]),
                .init(id: "bar", name: "地址和搜索栏", actions: filled ? ["set_value","confirm"] : ["set_value"], focused: filled),
                .init(id: "go", name: "搜索图标", actions: ["press"])
            ]
            if !result.isEmpty { surface.evidence = result + " - Google 搜索" }
        }
        return surface
    }
    func prepare(_ plan: AXCatalog.Plan, effect: AXCatalog.Effect) throws -> (title: String, approval: Bool) {
        switch plan {
        case .open(let name): return ("打开 " + name, false)
        case .setValue("bar", let text): return ("填写 " + text, false)
        case .confirm("bar"): return ("回车", false)
        case .press(["go"]): return ("点击搜索图标", false)
        default: throw PilotIssue("演练仅支持打开应用、填写地址栏和提交")
        }
    }
    func perform(_ plan: AXCatalog.Plan, approved: Bool) async throws -> String {
        switch plan {
        case .open(let name):
            app = ["浏览器", "Chrome", "Google Chrome", "Safari"].contains(name) ? "Google Chrome" : name
            draft = ""; result = ""
            return "已打开 " + app
        case .setValue("bar", let text): draft = text; result = ""; return "已填写 " + text
        case .confirm("bar"), .press(["go"]):
            guard !draft.isEmpty else { throw PilotIssue("输入框为空") }
            result = draft
            return "模拟提交 " + result
        default: throw PilotIssue("演练环境不支持该操作")
        }
    }
}
