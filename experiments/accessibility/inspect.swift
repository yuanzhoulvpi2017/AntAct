// Read-only AX probe. Run with swift inspect.swift [app name or bundle ID] [--menus].
// Prints JSON Lines. IDs only identify nodes within this run. No AXValue is read.
import AppKit
import ApplicationServices

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data((reason + "\n").utf8))
    exit(1)
}

func attr(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
    return value
}

func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
    guard let item = attr(node, key), CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
    return (item as! AXUIElement)
}

func emit(_ fields: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

guard AXIsProcessTrusted() else { fail("Accessibility permission missing") }
let args = CommandLine.arguments.dropFirst()
let target = args.first { $0 != "--menus" }
let workspace = NSWorkspace.shared
let selected = target == nil ? workspace.frontmostApplication : workspace.runningApplications.first {
    $0.bundleIdentifier == target || $0.localizedName == target
}
guard let app = selected else { fail("No matching running application") }
let root = AXUIElementCreateApplication(app.processIdentifier)
AXUIElementSetMessagingTimeout(root, 0.35)
let dock = app.bundleIdentifier == "com.apple.dock"
let calculator = app.bundleIdentifier == "com.apple.calculator"
let windows = attr(root, kAXWindowsAttribute) as? [AXUIElement]
var queue: [(AXUIElement, String)] = []
if dock {
    queue.append((root, "dock"))
} else if let window = element(root, kAXFocusedWindowAttribute) ?? windows?.first {
    queue.append((window, "window"))
    // Some apps expose title bar controls as attributes only.
    for key in [kAXCloseButtonAttribute, kAXMinimizeButtonAttribute, kAXZoomButtonAttribute] {
        if let button = element(window, key) { queue.append((button, "window")) }
    }
}
if args.contains("--menus"), let bar = element(root, kAXMenuBarAttribute) {
    queue.append((bar, "menu"))
}

// Menu titles can contain document names. Only show selected standard labels.
let labels: Set<String> = [
    "Apple", "ChatGPT", "文件", "编辑", "视图", "窗口", "帮助", "剪切", "复制", "粘贴", "全选",
    "撤销", "重做", "最小化", "关闭窗口", "放大", "缩小", "新建聊天", "新建窗口", "进入全屏幕",
    "访达", "计算器", "Safari浏览器", "Google Chrome", "Code", "系统设置", "废纸篓",
    "File", "Edit", "View", "Window", "Help", "Cut", "Copy", "Paste", "Select All", "Minimize"
]
var seen = Set<AXUIElement>()
var roles: [String: Int] = [:]
var index = 0, count = 0, incomplete = false, errors = 0
let cap = 800
let start = ProcessInfo.processInfo.systemUptime
while index < queue.count {
    if ProcessInfo.processInfo.systemUptime - start > 5 { incomplete = true; break }
    let (node, source) = queue[index]
    index += 1
    guard seen.insert(node).inserted else { continue }
    let role = attr(node, kAXRoleAttribute) as? String ?? "unknown"
    roles[role, default: 0] += 1
    var childCount = 0
    let status = AXUIElementGetAttributeValueCount(node, kAXChildrenAttribute as CFString, &childCount)
    if status == .success && childCount > 0 {
        let space = cap - queue.count
        if childCount > space { incomplete = true }
        if space > 0 {
            var children: CFArray?
            let read = AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0,
                                                      min(childCount, space), &children)
            if read == .success, let items = children as? [AXUIElement] {
                queue.append(contentsOf: items.map { ($0, source) })
            } else { errors += 1 }
        }
    } else if status != .attributeUnsupported && status != .noValue && status != .success {
        errors += 1
    }
    var names: CFArray?
    let actionStatus = AXUIElementCopyActionNames(node, &names)
    let actions = names as? [String] ?? []
    var writable: DarwinBoolean = false
    let valueStatus = AXUIElementIsAttributeSettable(node, kAXValueAttribute as CFString, &writable)
    guard !actions.isEmpty || (valueStatus == .success && writable.boolValue) else { continue }
    count += 1
    let standard = actions.filter { $0.hasPrefix("AX") }
    var row: [String: Any] = [
        "app": app.localizedName ?? "?", "id": count, "source": source, "AXRole": role,
        "actions": standard, "AXEnabled": attr(node, kAXEnabledAttribute) ?? NSNull(),
    ]
    if actions.count > standard.count { row["otherActionCount"] = actions.count - standard.count }
    if actionStatus != .success { row["actionsError"] = actionStatus.rawValue }
    if valueStatus == .success { row["valueSettable"] = writable.boolValue }
    row["AXSubrole"] = attr(node, kAXSubroleAttribute) as? String
    if calculator && role == "AXButton" {
        row["AXDescription"] = attr(node, kAXDescriptionAttribute) as? String
    } else if (source == "menu" || source == "dock"), let title = attr(node, kAXTitleAttribute) as? String,
              labels.contains(title) {
        row["AXTitle"] = title
    }
    if source != "menu" {
        var p = CGPoint.zero, s = CGSize.zero
        if let a = attr(node, kAXPositionAttribute), CFGetTypeID(a) == AXValueGetTypeID(),
           AXValueGetValue(a as! AXValue, .cgPoint, &p) { row["AXPosition"] = [p.x, p.y] }
        if let a = attr(node, kAXSizeAttribute), CFGetTypeID(a) == AXValueGetTypeID(),
           AXValueGetValue(a as! AXValue, .cgSize, &s) { row["AXSize"] = [s.width, s.height] }
    }
    try emit(row)
}
try emit(["app": app.localizedName ?? "?", "roles": roles, "candidates": count,
          "nodes": seen.count, "truncated": incomplete, "childErrors": errors,
          "reportedWindows": windows?.count ?? -1])
