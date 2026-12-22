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
