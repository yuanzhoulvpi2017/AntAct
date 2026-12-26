import AppKit

@main
struct TestAppLaunch {
  @MainActor static func main() async throws {
    let apps = await Task.detached { InstalledApp.discover() }.value
    let expected = "com.microsoft.VSCode"
    let catalog = AXCatalog()
    _ = try catalog.capture(inventory: apps)
    for name in ["VS code", "vscode", "Visual Studio Code"] {
      let found = InstalledApp.matches(name, in: apps)
      guard found.count == 1, found[0].bundle == expected else {
        print("Expected one installed Visual Studio Code for", name)
        exit(1)
      }
      print(name, try catalog.describe(.open(name)))
      precondition(catalog.canAutoPerform(.open(name)))
    }
  }
}
