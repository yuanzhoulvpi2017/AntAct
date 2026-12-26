import Foundation
import Security

/// Independent login-keychain items. Preserve the original DeepSeek service and account.
enum AgentKey {
  #if KEYCHAIN_TEST
    private static let testID =
      ProcessInfo.processInfo.environment["ANTACT_TEST_ID"]
      .flatMap(UUID.init(uuidString:)) ?? UUID()
    private static let prefix = "com.antact.voice.test." + testID.uuidString
  #else
    private static let prefix = "com.antact.voice.local"
  #endif
  private static func item(_ provider: ModelProvider) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: prefix + "." + provider.rawValue,
      kSecAttrAccount as String: provider == .deepseek ? "DeepSeek" : provider.rawValue,
      kSecAttrSynchronizable as String: false,
    ]
  }

  static func exists(_ provider: ModelProvider) -> Bool {
    // Merely browsing the model list never fetches credential data.
    var query = item(provider)
    query[kSecReturnAttributes as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
  }

  static func load(_ provider: ModelProvider = .deepseek) throws -> String? {
    var query = item(provider)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var value: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &value)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = value as? Data,
      let key = String(data: data, encoding: .utf8), !key.isEmpty
    else { throw CocoaError(.fileReadNoPermission) }
    return key
  }

  static func store(_ key: String, for provider: ModelProvider = .deepseek) throws {
    let item = item(provider)
    let data = [kSecValueData as String: Data(key.utf8)]
    var status = SecItemUpdate(item as CFDictionary, data as CFDictionary)
    if status == errSecItemNotFound {
      let entry = item.merging(data) { _, value in value }
      status = SecItemAdd(entry as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw CocoaError(.fileWriteNoPermission) }
  }

  static func remove(_ provider: ModelProvider = .deepseek) throws {
    let status = SecItemDelete(item(provider) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw CocoaError(.fileWriteNoPermission)
    }
  }
}
