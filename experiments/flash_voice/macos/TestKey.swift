import Foundation
import Security

#if KEYCHAIN_TEST
  @main struct CheckKey {
    static func main() throws {
      // Never prompt the user to authorize a test item. A prompt would mean
      // that keychain access did not survive the update.
      guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else {
        throw CocoaError(.fileReadNoPermission)
      }
      #if UPDATED
        let previous = try AgentKey.load()
        precondition(previous == "offline-upgrade-fixture")
        print("PASS updated executable read its predecessor's keychain item without UI")
        return
      #else
        if CommandLine.arguments.contains("--prepare") {
          let existing = try AgentKey.load()
          precondition(existing == nil)
          try AgentKey.store("offline-upgrade-fixture")
          return
        }
        if CommandLine.arguments.contains("--clean") {
          try AgentKey.remove()
          return
        }
        defer { for p in ModelProvider.allCases { try? AgentKey.remove(p) } }
        let empty = try AgentKey.load()
        precondition(empty == nil)
        try AgentKey.store("offline-test-value")
        let saved = try AgentKey.load()
        precondition(saved == "offline-test-value")
        for p in ModelProvider.allCases where p != .deepseek {
          precondition(!AgentKey.exists(p))
          try AgentKey.store("fixture-" + p.rawValue, for: p)
          precondition(AgentKey.exists(p))
        }
        try AgentKey.store("offline-test-replacement")
        let replacement = try AgentKey.load()
        precondition(replacement == "offline-test-replacement")
        try AgentKey.remove()
        let removed = try AgentKey.load()
        precondition(removed == nil)
        for p in ModelProvider.allCases where p != .deepseek {
          let key = try AgentKey.load(p)
          precondition(key == "fixture-" + p.rawValue)
          try AgentKey.remove(p)
          precondition(!AgentKey.exists(p))
        }
        print("PASS four isolated keychain fixtures, save, read, replace, remove")
      #endif
    }
  }
#endif
