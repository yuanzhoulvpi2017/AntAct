import Foundation

#if KEYCHAIN_TEST
  @main struct CheckKey {
    static func main() throws {
      defer { try? AgentKey.remove() }
      let empty = try AgentKey.load()
      precondition(empty == nil)
      try AgentKey.store("offline-test-value")
      let saved = try AgentKey.load()
      precondition(saved == "offline-test-value")
      try AgentKey.store("offline-test-replacement")
      let replacement = try AgentKey.load()
      precondition(replacement == "offline-test-replacement")
      try AgentKey.remove()
      let removed = try AgentKey.load()
      precondition(removed == nil)
      print("PASS keychain save, read, replace, remove using a unique fixture")
    }
  }
#endif
