import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(CommonCrypto)
import CommonCrypto
#else
import _CryptoExtras
#endif

/// Key derivation and random bytes shared by the vault. On Apple platforms this uses
/// CryptoKit and CommonCrypto; the host checks build the same source with swift-crypto.
enum KeyDerivation {
    /// PBKDF2-HMAC-SHA256 with a 32-byte output.
    static func pbkdf2(_ secret: [UInt8], salt: Data, rounds: Int) throws -> SymmetricKey {
        guard !secret.isEmpty, secret.count <= 1024, salt.count >= 16, rounds >= 100_000, rounds <= 10_000_000 else { throw FMError.invalidData }
        #if canImport(CommonCrypto)
        var output = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes { saltBytes in
            secret.withUnsafeBufferPointer { password in
                password.withMemoryRebound(to: Int8.self) { characters in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), characters.baseAddress, characters.count,
                                         saltBytes.bindMemory(to: UInt8.self).baseAddress, saltBytes.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds), &output, output.count)
                }
            }
        }
        guard status == kCCSuccess else { throw FMError.invalidData }
        defer { output.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) } }
        return SymmetricKey(data: output)
        #else
        return try KDF.Insecure.PBKDF2.deriveKey(from: secret, salt: salt, using: .sha256, outputByteCount: 32, unsafeUncheckedRounds: rounds)
        #endif
    }
    static func hkdf(_ input: SymmetricKey, salt: Data, info: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: input, salt: salt, info: Data(info.utf8), outputByteCount: 32)
    }
    static func randomData(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
    static func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }
    static func uuidBytes(_ id: Foundation.UUID) -> Data { var raw = id.uuid; return withUnsafeBytes(of: &raw) { Data($0) } }
    static func seal(_ plain: Data, key: SymmetricKey, aad: Data) throws -> Data {
        guard let combined = try AES.GCM.seal(plain, using: key, authenticating: aad).combined else { throw FMError.invalidData }
        return combined
    }
    /// The data is not what was written: a failed authentication or a malformed record. Never true
    /// for a missing file, a protected or failing device, or a cancellation, none of which may start a repair.
    static func isDamage(_ error: Error) -> Bool {
        if let error = error as? FMError { return error == .invalidData }
        guard let error = error as? CryptoKitError else { return false }
        switch error {
        // Too short to hold even an empty sealed box: an emptied or cut file.
        case .authenticationFailure, .incorrectParameterSize: return true
        #if !canImport(CryptoKit)
        case .underlyingCoreCryptoError: return true
        #endif
        default: return false
        }
    }
    static func open(_ sealed: Data, key: SymmetricKey, aad: Data) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: aad)
    }
}
