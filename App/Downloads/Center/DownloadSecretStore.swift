import Foundation
import FileManagerCore
#if canImport(Security)
import Security
#endif

/// Names, passwords and headers a person gave for public downloads. Never in a file: the app's folder can be
/// opened in the Files app.
protocol SecretStore: Sendable {
    func save(_ secrets: DownloadSecrets, for id: UUID)
    func load(_ id: UUID) -> DownloadSecrets?
    func delete(_ id: UUID)
}

/// The Keychain where it works, memory otherwise: the person is then asked again after a relaunch.
final class DownloadSecretStore: SecretStore, @unchecked Sendable {
    static let standard = DownloadSecretStore()
    private let lock = NSLock()
    private var memory: [UUID: DownloadSecrets] = [:]
    private var pendingRetry = Set<UUID>()
    /// Which downloads have an entry, so that nothing is asked of the Keychain for the many that have none.
    private var stored: Set<String>
    private static let key = "downloadSecrets", service = "downloads"

    init() { stored = Set(UserDefaults.standard.stringArray(forKey: Self.key) ?? []) }

    func save(_ secrets: DownloadSecrets, for id: UUID) {
        lock.withLock {
            if memory[id] == secrets && stored.contains(id.uuidString) && !pendingRetry.contains(id) { return }
            memory[id] = secrets
            #if canImport(Security)
            guard let data = try? JSONEncoder().encode(secrets) else { return }
            let query = Self.query(id)
            let values: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
            var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
            if status == errSecItemNotFound { status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil) }
            if status == errSecSuccess {
                pendingRetry.remove(id)
                if stored.insert(id.uuidString).inserted { UserDefaults.standard.set(Array(stored), forKey: Self.key) }
            } else {
                // Retain the old durable item. The new credentials work in memory and can
                // be persisted on a future save even if their value does not change.
                pendingRetry.insert(id)
            }
            #endif
        }
    }
    func load(_ id: UUID) -> DownloadSecrets? {
        lock.withLock {
            if let known = memory[id] { return known }
            #if canImport(Security)
            guard stored.contains(id.uuidString) else { return nil }
            var query = Self.query(id), found: CFTypeRef?
            query[kSecReturnData as String] = true
            guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data,
                  let secrets = try? JSONDecoder().decode(DownloadSecrets.self, from: data) else { return nil }
            memory[id] = secrets
            return secrets
            #else
            return nil
            #endif
        }
    }
    func delete(_ id: UUID) {
        lock.withLock {
            memory[id] = nil
            pendingRetry.remove(id)
            #if canImport(Security)
            guard stored.remove(id.uuidString) != nil else { return }
            SecItemDelete(Self.query(id) as CFDictionary)
            UserDefaults.standard.set(Array(stored), forKey: Self.key)
            #endif
        }
    }
    #if canImport(Security)
    private static func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: id.uuidString]
    }
    #endif
}
