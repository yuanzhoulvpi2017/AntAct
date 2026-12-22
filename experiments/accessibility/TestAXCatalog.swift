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
    let search = AXCatalog.Plan.search("编程教程", site: "B站")
    precondition(decode("web_search", ["site": "B站", "query": "编程教程"]) == search)
    for phrase in ["打开浏览器，进入b站，然后搜索编程教程", "在 B 站上搜索编程教程",
                   "哔哩哔哩搜编程教程", "进入 bilibili，再搜索一下“编程教程”。"] {
      precondition(AXCatalog.lowRisk(search, text: phrase))
    }
    precondition(!AXCatalog.lowRisk(search, text: "搜索编程教程"))
    precondition(!AXCatalog.lowRisk(search, text: "在B站搜索旅行"))
    for query in ["", "line\nbreak", String(repeating: "A", count: 81)] {
      precondition(decode("web_search", ["query": query, "site": ""]) == nil)
    }
    precondition(decode("web_search", ["query": "猫咪", "site": "未知"]) == nil)
    let siteURL = AXCatalog.searchURL("Swift C++", site: "B站")!
    precondition(siteURL.absoluteString == "https://search.bilibili.com/all?keyword=Swift%20C%2B%2B")
    let url = AXCatalog.searchURL("B 站&x=123")!
    let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
    precondition(parts.scheme == "https" && parts.host == "cn.bing.com" && parts.path == "/search")
    precondition(parts.queryItems == [URLQueryItem(name: "q", value: "B 站&x=123")])
    precondition(url.absoluteString.contains("%20"))
    empty.userText = "在B站搜索编程教程"
    precondition(!empty.canAutoPerform(search))
    _ = try empty.describe(search)
    precondition(empty.canAutoPerform(search))
    empty.userText = "另一句话"
    precondition(!empty.canAutoPerform(search))
    precondition(AXCatalog.lowRisk(.open("浏览器"), text: "帮我打开浏览器"))
    precondition(!AXCatalog.lowRisk(.open("浏览器"), text: "打开其他程序"))
    precondition(!AXCatalog.lowRisk(.search("词条"), text: "搜索其他词"))
    precondition(!AXCatalog.lowRisk(.search("账号密码"), text: "搜索账号密码"))
    let spoken = "打开计算器，然后计算八十九乘七十八等于多少"
    let keys = ["全部清除", "8", "9", "乘", "7", "8", "等于"]
    var roles = Dictionary(uniqueKeysWithValues: ((0...9).map(String.init)
      + ["全部清除", "等于", "乘", "加", "返回"]).map { ($0, "AXButton") })
    func auto(_ keys: [String], _ text: String, _ app: String = "计算器") -> Bool {
      AXCatalog.lowRisk(.press(keys), text: text, app: app, roles: roles)
    }
    precondition(AXCatalog.lowRisk(.open("计算器"), text: spoken))
    precondition(auto(keys, spoken))
    precondition(auto(keys, "算一下89*78"))
    precondition(auto(keys, "计算89乘以78等于多少"))
    precondition(!auto(keys, spoken, "密码管理"))
    precondition(!auto(["全部清除"], "按下全部清除"))
    precondition(!auto(["8"], "按下8"))
    roles.removeValue(forKey: "等于")
    precondition(!auto(keys, spoken))
    precondition(auto(["返回"], "点击返回"))
    precondition(!auto(["返回"], "点击其他按钮"))
    precondition(!auto(["返回"], "点击返回", "密码管理"))
    roles["秒表"] = "AXRadioButton"
    precondition(auto(["秒表"], "打开时钟，切换到秒表", "时钟"))
    precondition(!auto(["秒表"], "切换到闹钟", "时钟"))
    roles["秒表"] = "AXCheckBox"
    precondition(!auto(["秒表"], "切换到秒表", "时钟"))
    for label in ["付款", "确认转账", "发 送", "移到废纸篓", "授权访问", "删除全部", "确认", "Send",
                  "Send all", "DELETE", "Grant access", "Transfer", "Pay", "Continue", "Install"] {
      roles[label] = "AXRadioButton"
      precondition(!auto([label], "点击" + label), label)
    }
    print("PASS: protocol validation, explicit searches, automatic actions, risk and context checks")
  }
}
