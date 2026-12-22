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
    for phrase in ["Visual Studio Code", "VS code", "vscode", "v s code", "VS-Code", "ＶＳ Ｃｏｄｅ"] {
      precondition(InstalledApp.matches(phrase, in: apps).map(\.url) == [editor.url])
      precondition(editor.mentioned(in: "打开" + phrase + "。", among: apps))
    }
    precondition(InstalledApp.matches("Calendar", in: apps).first?.title == "日历")
    precondition(InstalledApp.matches("日历", in: apps).first?.url == calendar.url)
    precondition(!editor.mentioned(in: "打开Xcode", among: apps))
    precondition(InstalledApp.matches("studio", in: apps).isEmpty)
    precondition(InstalledApp.suggestions("studio", in: apps) == ["Visual Studio Code"])
    let duplicate = InstalledApp(url: URL(fileURLWithPath: "/Applications/Virtual Studio Code.app"),
                                 bundle: "dev.example.editor", title: "Virtual Studio Code")
    precondition(InstalledApp.matches("vscode", in: apps + [duplicate]).count == 2)
    precondition(!editor.mentioned(in: "打开vscode", among: apps + [duplicate]))
    for path in ["/tmp/Demo.app", "/Applications/Demo.app/Contents/Helper.app", "/Applications/.hidden/App.app"] {
      precondition(!InstalledApp.allowed(URL(fileURLWithPath: path)))
    }
    let twelve = Array(repeating: "8", count: 12)
    precondition(decode("ax_press", ["buttons": twelve]) == .press(twelve))
    precondition(decode("ax_press", ["buttons": twelve + ["8"]]) == nil)
    precondition(decode("ax_press", ["buttons": []]) == nil)
    precondition(decode("ax_press", ["buttons": "返回"]) == nil)
    let empty = AXCatalog()
    precondition((try? empty.describe(.open("计算器"))) == nil)
    precondition((try? empty.describe(.press(["返回"]))) == nil)
    precondition(decode("web_search", ["site": "", "query": "北京天气"]) == nil)
    precondition(decode("ax_set_value", ["target":"n1_2", "value":"北京"]) == .setValue("n1_2", "北京"))
    for input in ["", "a\nb", String(repeating:"x", count:161)] {
      precondition(decode("ax_set_value", ["target":"n1", "value":input]) == nil)
    }
    precondition(decode("ax_select", ["target":"n1_2"]) == .select("n1_2"))
    precondition(decode("ax_confirm", ["target":"n1_2"]) == .confirm("n1_2"))
    precondition((try? empty.describe(.setValue("n1","北京"))) == nil)
    precondition((try? empty.describe(.select("n1"))) == nil)
    precondition(AXCatalog.protectedField("AXSecureTextField", label: ""))
    precondition(AXCatalog.protectedField("", label: "验证码"))
    precondition(AXCatalog.lowRisk(.open("日历"), text:"打开日历"))
    precondition(!AXCatalog.lowRisk(.open("浏览器"), text:"看看天气"))
    func auto(_ plan: AXCatalog.Plan, _ label: String, _ role: String = "AXButton", _ sub: String = "") -> Bool {
      let control = AXCatalog.Control(role:role, subrole:sub, label:label,
        actions:["press","set_value","select","confirm"], sensitive:false)
      return AXCatalog.lowRisk(plan, text:"看看北京的天气", app:"示例", controls:["n1":control])
    }
    precondition(auto(.setValue("n1","北京"), "城市或机场", "AXTextField", "AXSearchField"))
    precondition(!auto(.setValue("n1","北京"), "编辑器", "AXTextField"))
    precondition(!auto(.confirm("n1"), "城市或机场", "AXTextField","AXSearchField"))
    do {
      _ = try AXCatalog().describe(.confirm("n4_113"))
      preconditionFailure("A missing snapshot must never authorize a control")
    } catch {
      precondition(error.localizedDescription.contains("快照"))
    }
    precondition(auto(.select("n1"), "北京市", "AXRow"))
    precondition(auto(.press(["n1"]), "北京市"))
    precondition(!auto(.press(["n2"]), "北京市"))
    for label in ["发送", "付款", "删除", "移到废纸篓", "授权", "支付", "确认", "Send", "Pay", "DELETE", "Install"] {
      precondition(!auto(.press(["n1"]), label))
      precondition(!auto(.select("n1"), label, "AXRow"))
    }
    print("PASS AX protocol, real control permissions, no direct web tool")
  }
}
