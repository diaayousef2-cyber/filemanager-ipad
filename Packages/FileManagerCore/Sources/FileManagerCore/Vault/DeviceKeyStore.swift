import Foundation

public enum BiometricKind: String, Sendable { case none, faceID, touchID, opticID }

/// What the vault keeps on this device outside the library folder: the failed-attempt
/// counter (so restarts do not reset the delay) and the key Face ID releases. Neither is
/// needed to open the library: losing them only resets the counter or turns Face ID off.
public protocol DeviceKeyStore: Sendable {
    func attempts(for library: UUID) -> UnlockAttempts
    func saveAttempts(_ value: UnlockAttempts, for library: UUID) throws
    func biometricKind() -> BiometricKind
    func saveBiometricKey(_ data: Data, for library: UUID) throws
    /// Shows the system prompt. Throws `CancellationError` when the person cancels.
    func biometricKey(for library: UUID, reason: String) async throws -> Data
    func hasBiometricKey(for library: UUID) -> Bool
    func deleteBiometricKey(for library: UUID)
}

/// In-memory store for tests and host checks. A new instance behaves like a new device.
public final class MemoryDeviceKeyStore: DeviceKeyStore, @unchecked Sendable {
    private let mutex = NSLock()
    private var counters: [UUID: UnlockAttempts] = [:]
    private var biometric: [UUID: Data] = [:]
    public var biometrics: BiometricKind
    /// When set, the next biometric prompt fails as if the person cancelled it.
    public var cancelBiometrics = false
    public init(biometrics: BiometricKind = .faceID) { self.biometrics = biometrics }
    public func attempts(for library: UUID) -> UnlockAttempts { mutex.lock(); defer { mutex.unlock() }; return counters[library] ?? UnlockAttempts() }
    public func saveAttempts(_ value: UnlockAttempts, for library: UUID) throws { mutex.lock(); counters[library] = value; mutex.unlock() }
    public func biometricKind() -> BiometricKind { mutex.lock(); defer { mutex.unlock() }; return biometrics }
    public func saveBiometricKey(_ data: Data, for library: UUID) throws {
        mutex.lock(); defer { mutex.unlock() }
        guard biometrics != .none else { throw FMError.unsupported("This iPad does not offer Face ID to File Manager.") }
        biometric[library] = data
    }
    public func biometricKey(for library: UUID, reason: String) async throws -> Data {
        try mutex.withLock {
            if cancelBiometrics { cancelBiometrics = false; throw CancellationError() }
            guard let data = biometric[library] else { throw FMError.unsupported("Face ID is not turned on.") }
            return data
        }
    }
    public func hasBiometricKey(for library: UUID) -> Bool { mutex.lock(); defer { mutex.unlock() }; return biometric[library] != nil }
    public func deleteBiometricKey(for library: UUID) { mutex.lock(); biometric.removeValue(forKey: library); mutex.unlock() }
}
