#if canImport(Security) && canImport(LocalAuthentication)
import Foundation
import Security
import LocalAuthentication

/// The failed-attempt counter and the Face ID key in this device's Keychain ("this device
/// only", never synchronized). Neither opens the library: the passcode alone does, so a
/// lost Keychain only resets the counter and turns Face ID off. Counters fall back to
/// UserDefaults when the Keychain refuses writes.
public final class KeychainDeviceKeyStore: DeviceKeyStore, @unchecked Sendable {
    public static let service = "local.personal.filemanager.vault"
    private let service: String
    public init(service: String = KeychainDeviceKeyStore.service) { self.service = service }

    /// Passive capability check: look up a dedicated non-secret account without
    /// returning data, prompting for authentication, or creating a Keychain item.
    public func canQueryKeychain() -> Bool {
        let context = LAContext(); context.interactionNotAllowed = true
        var query = base(account: "diagnostics-read-only")
        query[kSecUseAuthenticationContext as String] = context
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: Attempts

    public func attempts(for library: UUID) -> UnlockAttempts {
        let account = library.uuidString + ".attempts"
        let data = read(account: account) ?? UserDefaults.standard.data(forKey: "vault." + account)
        return data.flatMap { try? JSONDecoder().decode(UnlockAttempts.self, from: $0) } ?? UnlockAttempts()
    }
    public func saveAttempts(_ value: UnlockAttempts, for library: UUID) throws {
        let account = library.uuidString + ".attempts"
        let data = try JSONEncoder().encode(value)
        if (try? write(data, account: account)) != nil { UserDefaults.standard.removeObject(forKey: "vault." + account) }
        else { UserDefaults.standard.set(data, forKey: "vault." + account) }
    }

    // MARK: Face ID

    public func biometricKind() -> BiometricKind {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else { return .none }
        switch context.biometryType {
        case .faceID: return .faceID
        case .touchID: return .touchID
        case .opticID: return .opticID
        default: return .none
        }
    }
    public func saveBiometricKey(_ data: Data, for library: UUID) throws {
        var failure: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, &failure) else {
            throw FMError.unsupported("Face ID needs a device passcode. Set one in Settings first.")
        }
        let account = library.uuidString + ".biometric"
        delete(account: account)
        var query = base(account: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessControl as String] = access
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw FMError.unsupported("Face ID could not be turned on (\(status)).") }
    }
    public func biometricKey(for library: UUID, reason: String) async throws -> Data {
        let context = LAContext()
        context.localizedFallbackTitle = "Enter Passcode"
        do { _ = try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) }
        catch let error as LAError where [.userCancel, .appCancel, .systemCancel, .userFallback].contains(error.code) { throw CancellationError() }
        var query = base(account: library.uuidString + ".biometric")
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data, data.count == 32 else {
            if status == errSecItemNotFound || status == errSecAuthFailed { deleteBiometricKey(for: library) }
            throw FMError.unsupported("Face ID did not open the library. Enter your passcode.")
        }
        return data
    }
    public func hasBiometricKey(for library: UUID) -> Bool {
        var query = base(account: library.uuidString + ".biometric")
        let context = LAContext(); context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        query[kSecReturnAttributes as String] = true
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        // Present but needing authentication counts as present.
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }
    public func deleteBiometricKey(for library: UUID) { delete(account: library.uuidString + ".biometric") }

    // MARK: Keychain

    private func base(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }
    private func write(_ data: Data, account: String) throws {
        let query = base(account: account)
        let update = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw FMError.unsupported("Keychain error \(status).") }
    }
    private func read(account: String) -> Data? {
        var query = base(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }
    private func delete(account: String) { SecItemDelete(base(account: account) as CFDictionary) }
}
#endif
