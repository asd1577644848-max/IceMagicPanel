import Foundation
import Security

struct StoredCredentials: Codable, Sendable {
    let accessToken: String
    let refreshToken: String
}

struct SessionGeneration: Equatable {
    private(set) var value = 0

    mutating func advance() -> Int {
        value &+= 1
        return value
    }

    func isCurrent(_ generation: Int) -> Bool {
        generation == value
    }
}

// Security.framework calls can block. This queue keeps them off the main
// actor while preserving save/clear ordering across fast account changes.
final class SerializedKeychainStore: @unchecked Sendable {
    private let store: KeychainStore
    private let queue = DispatchQueue(label: "cn.icemagic.panel.keychain", qos: .userInitiated)

    init(store: KeychainStore) {
        self.store = store
    }

    func load() async -> StoredCredentials? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.store.load()) }
        }
    }

    func save(_ credentials: StoredCredentials) async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.store.save(credentials)
                continuation.resume()
            }
        }
    }

    func clear() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.store.clear()
                continuation.resume()
            }
        }
    }

    func clearInBackground() {
        queue.async { self.store.clear() }
    }
}

final class KeychainStore: @unchecked Sendable {
    private let service = "cn.icemagic.panel"
    private let account = "session"

    func save(_ credentials: StoredCredentials) {
        guard let data = try? JSONEncoder().encode(credentials) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        SecItemAdd(item as CFDictionary, nil)
    }

    func load() -> StoredCredentials? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data {
            return try? JSONDecoder().decode(StoredCredentials.self, from: data)
        }

        return nil
    }

    func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
