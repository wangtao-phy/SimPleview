import Foundation
import Security

enum WebDAVKeychain {
    // 旧连接补写索引 ID 时，不能与后台加载或保存另一份连接交错。
    private static let lock = NSLock()

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "SimPleviewPad.WebDAV",
         kSecAttrAccount as String: "connection"]
    }

    static func load() throws -> WebDAVConfiguration? {
        try lock.withLock { try read() }
    }

    private static func read() throws -> WebDAVConfiguration? {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw failure }
        var configuration = try JSONDecoder().decode(WebDAVConfiguration.self, from: data)
        if configuration.indexID == nil {
            configuration.indexID = UUID()
            try? write(configuration)
        }
        return configuration
    }

    static func save(_ configuration: WebDAVConfiguration) throws {
        try lock.withLock { try write(configuration) }
    }

    private static func write(_ configuration: WebDAVConfiguration) throws {
        let data = try JSONEncoder().encode(configuration)
        let value = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw failure }
        var request = query
        request[kSecValueData as String] = data
        request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(request as CFDictionary, nil) == errSecSuccess else { throw failure }
    }

    static func remove() throws {
        try lock.withLock {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw failure }
        }
    }

    private static var failure: PadError { .message("无法访问钥匙串中的 WebDAV 连接。") }
}
