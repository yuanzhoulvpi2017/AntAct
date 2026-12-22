import Foundation

// Pure protocol tests only. No capture, app launch, or AX operations.
@main
struct TestAXCatalog {
  @MainActor static func main() throws {
    let labels = AXCatalog.unique([("7", 1), ("7", 2), ("8", 3), ("7", 4)])
    precondition(labels == ["8": 3])
    let apps: Set<String> = ["计算器", "App Name", "/tmp/n.app", "../Shell"]
    let buttons: Set<String> = ["8", "9", "7", "乘", "等于", "显示边栏", "Show Sidebar", "A|B"]
    func parse(_ text: String) -> AXCatalog.Plan? {
      try? AXCatalog.parse(text, apps: apps, buttons: buttons)
    }
    precondition(parse("OPEN 计算器") == .open("计算器"))
    precondition(parse("OPEN App Name") == .open("App Name"))
    precondition(parse("PRESS 显示边栏") == .press(["显示边栏"]))
    precondition(parse("PRESS Show Sidebar") == .press(["Show Sidebar"]))
    precondition(parse("PRESS 8|9|乘|7|8|等于") == .press(["8", "9", "乘", "7", "8", "等于"]))
    let twelve = Array(repeating: "8", count: 12)
    precondition(parse("PRESS " + twelve.joined(separator: "|")) == .press(twelve))
    for input in [
      "", "OPEN ", "OPEN 未安装应用", "OPEN /tmp/n.app", "OPEN ../Shell", "OPEN  计算器",
      "OPEN 计算器\nPRESS 8", "PRESS", "PRESS 8|", "PRESS |8", "PRESS 8||7", "PRESS 8\n",
      "PRESS 8|不存在", "PRESS A|B", "CLICK 8", "PRESS 8;OPEN 计算器", "PRESS 7|OPEN 计算器",
      "PRESS " + (twelve + ["8"]).joined(separator: "|"),
    ] {
      precondition(parse(input) == nil, input)
    }
    for label in ["", "xxx.pdf", "https://example.com", "a@b", "foo|bar", "a\nPRESS b", "a\u{202E}b"] {
      precondition(!AXCatalog.validName(label), label)
    }
    func search(_ source: String, _ reply: String = "SEARCH B站") -> AXCatalog.Plan? {
      try? AXCatalog.parse(reply, apps: [], buttons: [], userText: source)
    }
    precondition(search("打开浏览器，搜索b站") == .search("b站"))
    let sitePlan = "SITE_SEARCH B站|编程教程"
    for phrase in ["打开浏览器，进入b站，然后搜索编程教程", "在 B 站上搜索编程教程",
                   "哔哩哔哩搜编程教程", "进入 bilibili，再搜索一下“编程教程”。"] {
      precondition(search(phrase, sitePlan) == .search("编程教程", site: "B站"), phrase)
      precondition(search(phrase, "SEARCH 编程教程") == nil)
      precondition(search(phrase, "SITE_SEARCH B站|编程") == nil)
      precondition(search(phrase, "SITE_SEARCH 其他|编程教程") == nil)
      precondition((try? AXCatalog.parse("OPEN 浏览器", apps: ["浏览器"], buttons: [],
                                       userText: phrase)) == nil)
    }
    precondition(search("搜索编程教程", sitePlan) == nil)
    precondition(search("在B站搜索https://example.org", "SITE_SEARCH B站|https://example.org") == nil)
    precondition(search("在其他网站搜索编程教程", sitePlan) == nil)
    precondition(search("别在B站搜索编程教程", sitePlan) == nil)
    precondition(AXCatalog.searchURL("猫咪", site: "未知") == nil)
    let siteURL = AXCatalog.searchURL("Swift C++", site: "B站")!
    precondition(siteURL.absoluteString == "https://search.bilibili.com/all?keyword=Swift%20C%2B%2B")
    precondition(search("对，打开浏览器，然后搜索 B 站。") == .search("B 站"))
    precondition(search("请在默认浏览器中搜索 Swift UI！", "SEARCH swift ui") == .search("Swift UI"))
    precondition(search("请帮我搜索一下“清明节”！", "SEARCH 清明节") == .search("清明节"))
    precondition(search("搜索 C++", "SEARCH C++") == .search("C++"))
    precondition(AXCatalog.searchURL("C++")?.absoluteString.hasSuffix("q=C%2B%2B") == true)
    precondition((try? AXCatalog.parse("OPEN 浏览器", apps: ["浏览器"], buttons: [],
                                     userText: "不要打开浏览器")) == nil)
    precondition(search("帮我搜索一下 B站", "SEARCH b 站") == .search("B站"))
    for invalid in ["不要搜索B站", "取消搜索B站", "想搜索B站吗", "B站", "别打开浏览器，搜索B站",
      "搜索 B站。算了", "搜索 B站，不要了", "搜索B站\n", "搜索b站视频", "打开浏览器"] {
      precondition(search(invalid) == nil, invalid)
    }
    for term in ["https://example.org", "/tmp/foo", "www.example.org", "x&y=1", "a\nOPEN", "B站取消", "B站别搜了"] {
      precondition(search("搜索" + term, "SEARCH " + term) == nil, term)
    }
    let url = AXCatalog.searchURL("B 站")!
    let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
    precondition(parts.scheme == "https" && parts.host == "cn.bing.com" && parts.path == "/search")
    precondition(parts.queryItems == [URLQueryItem(name: "q", value: "B 站")])
    precondition(url.absoluteString.contains("%20"))
    for text in ["然后搜索B站", "打开浏览器，然后搜索B站", "搜索 B 站", "请在默认浏览器中搜索 Swift UI！"] {
      guard let query = AXCatalog.searchQuery(text) else { preconditionFailure(text) }
      let catalog = AXCatalog()
      catalog.userText = text
      let proposed = "SEARCH " + query
      precondition(!catalog.canAutoPerform(proposed))
      _ = try catalog.describe(proposed)
      precondition(catalog.canAutoPerform(proposed))
      catalog.userText = "取消"
      precondition(!catalog.canAutoPerform(proposed))
    }
    precondition(AXCatalog.searchQuery("取消搜索B站") == nil)
    precondition(AXCatalog.lowRisk(.open("浏览器"), text: "帮我打开浏览器"))
    precondition(!AXCatalog.lowRisk(.open("浏览器"), text: "打开其他程序"))
    precondition(!AXCatalog.lowRisk(.open("浏览器"), text: "不要打开浏览器"))
    precondition(!AXCatalog.lowRisk(.open("计算器"), text: "如何打开计算器"))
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
    precondition(!auto(keys, "计算89乘以79等于多少"))
    precondition(!auto(keys, spoken, "其他程序"))
    precondition(!auto(["全部清除"], "按下全部清除"))
    precondition(auto(["8"], "按下8"))
    roles.removeValue(forKey: "等于")
    precondition(!auto(["8"], "按下8"))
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
