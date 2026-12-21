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
    print("PASS: unique labels, exact app and button membership, action limits, command rejection")
  }
}
