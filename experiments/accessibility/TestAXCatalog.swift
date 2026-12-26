import Foundation

// Pure protocol tests only. No capture, app launch, or AX operations.
@main
struct TestAXCatalog {
  @MainActor static func main() throws {
    let labels = AXCatalog.unique([("7", 1), ("7", 2), ("8", 3), ("7", 4)])
    precondition(labels == ["8": 3])
    func decode(_ tool: String, _ args: [String: Any]) -> AXCatalog.Plan? {
      try? AXCatalog.decode(tool, args)
    }
    precondition(decode("open_app", ["name": "计算器"]) == .open("计算器"))
    precondition(decode("open_app", ["name": "App Name"]) == .open("App Name"))
    precondition(decode("close_app", ["name": "地图"]) == .close("地图"))
    precondition(decode("close_app", ["name": "/tmp/地图.app"]) == nil)
    precondition(decode("shell", ["command": "pwd"]) == nil)
    for label in ["", "xxx.pdf", "/tmp/n.app", "../Shell", "https://example.com", "a@b", "foo|bar", "a\nb", "a\u{202E}b"] {
      precondition(decode("open_app", ["name": label]) == nil)
      precondition(decode("ax_press", ["buttons": [label]]) == nil)
    }
    precondition(decode("open_app", ["name": "VS code."]) == .open("VS code"))
    let editor = InstalledApp(url: URL(fileURLWithPath: "/Applications/Visual Studio Code.app"),
                              bundle: "com.microsoft.VSCode", title: "Visual Studio Code", aliases: ["Code"])
    let xcode = InstalledApp(url: URL(fileURLWithPath: "/Applications/Xcode.app"),
                             bundle: "com.apple.dt.Xcode", title: "Xcode")
    let calendar = InstalledApp(url: URL(fileURLWithPath: "/System/Applications/Calendar.app"),
                                bundle: "com.apple.iCal", title: "日历")
    let apps = [editor, xcode, calendar]
    let application = "Identifier:ResultCell,Section:0,Row:0,Bundle:com.apple.applications"
    precondition(editor.matchesSpotlightSelection(identifier: application, title: "Visual Studio Code"))
    precondition(!editor.matchesSpotlightSelection(identifier: application, title: "Xcode"))
    precondition(!editor.matchesSpotlightSelection(identifier: "Bundle:com.apple.files", title: "Visual Studio Code"))
    for phrase in ["Visual Studio Code", "VS code", "vscode", "v s code", "VS-Code", "ＶＳ Ｃｏｄｅ"] {
      precondition(InstalledApp.matches(phrase, in: apps).map(\.url) == [editor.url])
    }
    precondition(InstalledApp.matches("Calendar", in: apps).first?.title == "日历")
    precondition(InstalledApp.matches("日历", in: apps).first?.url == calendar.url)
    let maps = InstalledApp(url: URL(fileURLWithPath: "/System/Applications/Maps.app"),
                            bundle: "com.apple.Maps", title: "Maps")
    for name in ["地图", "地圖", "Maps", "Apple Maps", "苹果地图", "Apple 地图", "蘋果地圖"] {
      precondition(InstalledApp.matches(name, in: apps + [maps]).map(\.url) == [maps.url])
    }
    for name in ["Google Maps", "高德地图", "地图.app", "打开地图"] {
      precondition(InstalledApp.matches(name, in: [maps]).isEmpty)
    }
    let otherMaps = InstalledApp(url: URL(fileURLWithPath: "/Applications/Maps.app"),
                                 bundle: "dev.example.maps", title: "Maps")
    precondition(InstalledApp.matches("Apple Maps", in: [otherMaps]).isEmpty)
    precondition(InstalledApp.matches("Maps", in: [maps, otherMaps]).count == 2)
    precondition(InstalledApp.matches("studio", in: apps).isEmpty)
    precondition(InstalledApp.suggestions("studio", in: apps) == ["Visual Studio Code"])
    let duplicate = InstalledApp(url: URL(fileURLWithPath: "/Applications/Virtual Studio Code.app"),
                                 bundle: "dev.example.editor", title: "Virtual Studio Code")
    precondition(InstalledApp.matches("vscode", in: apps + [duplicate]).count == 2)
    for path in ["/tmp/Demo.app", "/Applications/Demo.app/Contents/Helper.app", "/Applications/.hidden/App.app"] {
      precondition(!InstalledApp.allowed(URL(fileURLWithPath: path)))
    }
    let batch = Array(repeating: "8", count: 48)
    precondition(decode("ax_press", ["buttons": batch]) == .press(batch))
    precondition(decode("ax_press", ["buttons": batch + ["8"]]) == nil)
    precondition(decode("ax_press", ["buttons": []]) == nil)
    precondition(decode("ax_press", ["buttons": "返回"]) == nil)
    let move = AXCatalog.Plan.move("n1_2", .up)
    precondition(decode("ax_move", ["target":"n1_2", "direction":"up"]) == move)
    precondition(decode("ax_move", ["target":"n1_2", "direction":"down"]) == .move("n1_2", .down))
    for key in ["向上移动", "AXPress", "delete", "Name:删除\nTarget:0x0", ""] {
      precondition(decode("ax_move", ["target":"n1_2", "direction":key]) == nil)
    }
    let up = AXCatalog.Direction.up, down = AXCatalog.Direction.down
    let action = "Name:向上移动\nTarget:0x0\nSelector:(null)"
    let english = "Name:Move Down\nTarget:0x0\nSelector:(null)"
    let actions = ["AXPress", "Name:删除\nTarget:0x0", "Name:向上移动并删除", action, english]
    precondition(up.native(in: actions) == action && down.native(in: actions) == english)
    precondition(up.native(in: actions + [action]) == nil)
    precondition(up.native(in: ["AXPress", "Name:向上移动并删除"]) == nil)
    let rows = ["起点", "甲", "乙", "添加"]
    let swapped = ["起点", "乙", "甲", "添加"]
    precondition(up.reordered(rows, at: 2) == swapped && down.reordered(rows, at: 1) == swapped)
    precondition(up.reordered(rows, at: 0) == nil && down.reordered(rows, at: 3) == nil)
    precondition(up.reordered(["甲", "甲"], at: 1) == nil)
    let empty = AXCatalog()
    precondition((try? empty.describe(move)) == nil)
    precondition((try? AXCatalog.decodeEffect(move, [:])) == nil)
    precondition((try? empty.describe(.open("计算器"))) == nil)
    precondition((try? empty.describe(.press(["返回"]))) == nil)
    precondition(decode("web_search", ["site": "", "query": "北京天气"]) == nil)
    precondition(decode("ax_set_value", ["target":"n1_2", "value":"北京"]) == .setValue("n1_2", "北京"))
    for input in ["", "a\nb", String(repeating:"x", count:161)] {
      precondition(decode("ax_set_value", ["target":"n1", "value":input]) == nil)
    }
    precondition(decode("ax_select", ["target":"n1_2"]) == .select("n1_2"))
    precondition(decode("ax_confirm", ["target":"n1_2"]) == .confirm("n1_2"))
    for role in ["AXTextField", "AXComboBox"] {
      precondition(AXCatalog.allowsReturn(role: role, expected: "查询", current: "查询", age: 10))
      precondition(!AXCatalog.allowsReturn(role: role, expected: "查询", current: "已修改", age: 10))
      precondition(!AXCatalog.allowsReturn(role: role, expected: "查询", current: nil, age: 10))
      precondition(!AXCatalog.allowsReturn(role: role, expected: "查询", current: "查询", age: 121))
      precondition(!AXCatalog.allowsReturn(role: role, expected: "", current: "", age: 1))
    }
    for role in ["AXButton", "AXTextArea", "AXSecureTextField"] {
      precondition(!AXCatalog.allowsReturn(role: role, expected: "查询", current: "查询", age: 1))
    }
    precondition((try? empty.describe(.press(["Return"]))) == nil)
    precondition(decode("ax_key", ["key":"Return"]) == nil)
    precondition((try? empty.describe(.setValue("n1","北京"))) == nil)
    precondition((try? empty.describe(.select("n1"))) == nil)
    precondition(AXCatalog.protectedField("AXSecureTextField", label: ""))
    precondition(AXCatalog.protectedField("", label: "验证码"))
    func effect(_ plan: AXCatalog.Plan, _ label: String, _ declared: AXCatalog.Effect = .other,
                role: String = "AXButton", subrole: String = "", hints: [String] = [],
                file: Bool = false, finder: Bool = false) -> AXCatalog.Effect {
      let control = AXCatalog.Control(role: role, subrole: subrole, label: label,
        actions: ["press", "set_value", "select", "confirm"], hints: hints)
      return AXCatalog.confirmation(plan, declared: declared, controls: ["n1": control],
                                    document: file, finder: finder)
    }
    let press = AXCatalog.Plan.press(["n1"])
    precondition((try? AXCatalog.decodeEffect(press, [:])) == nil)
    precondition((try? AXCatalog.decodeEffect(press, ["effect": "unknown"])) == nil)
    precondition((try? AXCatalog.decodeEffect(.open("浏览器"), [:])) == .other)
    for category in [AXCatalog.Effect.fileChange, .sendMessage, .sendEmail, .other] {
      precondition((try? AXCatalog.decodeEffect(press, ["effect": category.rawValue])) == category)
      for action in [press, move, .setValue("n1", "内容"), .confirm("n1"), .select("n1")] {
        precondition(effect(action, "继续", category) == category)
      }
    }
    for name in ["付款", "安装", "授权", "确认", "登录", "购买", "删除搜索记录", "发送反馈", "Pay", "Install", ""] {
      precondition(effect(press, name) == .other)
    }
    precondition(effect(.open("浏览器"), "") == .other)
    precondition(effect(move, "测试", file: true) == .fileChange)
    precondition(effect(.setValue("n1", "删除文件，发送邮件"), "搜索", subrole: "AXSearchField", file: true) == .other)
    precondition(effect(.confirm("n1"), "城市或机场", subrole: "AXSearchField") == .other)
    precondition(effect(.setValue("n1", "草稿"), "消息", role: "AXTextArea") == .other)
    precondition(effect(.select("n1"), "发送邮件", role: "AXRow") == .other)
    precondition(effect(press, "删除文件", role: "AXRow") == .other)
    precondition(effect(press, "发送", .sendMessage, role: "AXLink") == .sendMessage)
    precondition(effect(.setValue("n1", "新内容"), "正文", role: "AXTextArea", file: true) == .fileChange)
    precondition(effect(.setValue("n1", "新名称"), "名称", role: "AXTextField", finder: true) == .fileChange)
    precondition(effect(.confirm("n1"), "消息", role: "AXTextField") == .sendMessage)
    precondition(effect(press, "删除", finder: true) == .fileChange)
    precondition(effect(press, "保存", file: true) == .fileChange)
    precondition(effect(press, "移到废纸篓") == .fileChange)
    precondition(effect(press, "", hints: ["Send email"]) == .sendEmail)
    precondition(effect(.press(["n2", "n1"]), "发送") == .sendMessage)
    precondition(effect(press, "Send") == .sendMessage)
    precondition(!empty.canAutoPerform(press))
    do {
      _ = try AXCatalog().describe(.confirm("n4_113"))
      preconditionFailure("A missing snapshot must never authorize a control")
    } catch {
      precondition(error.localizedDescription.contains("快照"))
    }
    print("PASS AX protocol, file changes, outgoing messages, ordinary controls")
  }
}
