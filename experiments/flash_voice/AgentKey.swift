import Foundation
import Security

/// One generic password in the current user's login keychain. No preferences or file fallback.
enum AgentKey {
  #if KEYCHAIN_TEST
    private static let testID =
      ProcessInfo.processInfo.environment["ANTACT_TEST_ID"]
      .flatMap(UUID.init(uuidString:)) ?? UUID()
    private static let service = "com.antact.voice.test." + testID.uuidString
  #else
    private static let service = "com.antact.voice.local.deepseek"
  #endif
  private static var item: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: "DeepSeek",
      kSecAttrSynchronizable as String: false,
    ]
  }

  static func load() throws -> String? {
    var query = item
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

  static func store(_ key: String) throws {
    let data = [kSecValueData as String: Data(key.utf8)]
    var status = SecItemUpdate(item as CFDictionary, data as CFDictionary)
    if status == errSecItemNotFound {
      let entry = item.merging(data) { _, value in value }
      status = SecItemAdd(entry as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw CocoaError(.fileWriteNoPermission) }
  }

  static func remove() throws {
    let status = SecItemDelete(item as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw CocoaError(.fileWriteNoPermission)
    }
  }
}
