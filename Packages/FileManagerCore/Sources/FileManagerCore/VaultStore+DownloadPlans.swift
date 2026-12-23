import Foundation

extension VaultStore {
    /// Immutable, job-owned journal objects. The private filename accepts only our
    /// two object kinds followed by a SHA-256 hex digest; no user paths or URLs.
    static func validDownloadPart(_ name: String) -> Bool {
        let bytes = name.utf8
        return bytes.count == 65 && (bytes.first == 109 || bytes.first == 112) &&
            bytes.dropFirst().allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private static func planDomain(_ id: UUID, _ part: String) -> Data {
        Data("FileManager/download-plan/v1/".utf8) + KeyDerivation.uuidBytes(id) + Data(part.utf8)
    }
    public func saveDownloadPart(_ id: UUID, part: String, data: Data, session token: UUID) throws {
        guard Self.validDownloadPart(part) else { throw FMError.invalidPath }
        let s = try current(session: token)
        try writeMetadata(data, filename: Self.incomingFile(id, part), domain: Self.planDomain(id, part),
                          limit: 4 * 1_048_576, in: s, directory: try incoming(s),
                          protection: .completeFileProtectionUntilFirstUserAuthentication)
    }
    public func readDownloadPart(_ id: UUID, part: String, session token: UUID) throws -> Data {
        guard Self.validDownloadPart(part) else { throw FMError.invalidPath }
        let s = try current(session: token)
        guard let data = try readMetadata(Self.incomingFile(id, part), domain: Self.planDomain(id, part),
                                         limit: 4 * 1_048_576, in: s, directory: try incoming(s, create: false)) else { throw FMError.invalidData }
        return data
    }
    /// Called only after the small record durably points at its replacement manifest.
    public func pruneDownloadParts(_ id: UUID, keeping: Set<String>, session token: UUID) throws {
        let s = try current(session: token), folder = try incoming(s, create: false)
        let prefix = id.uuidString.lowercased() + "."
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        var changed = false
        for name in files where name.hasPrefix(prefix) {
            let part = String(name.dropFirst(prefix.count))
            guard Self.validDownloadPart(part), !keeping.contains(part) else { continue }
            try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            s.metadataRevisions[name] = nil; changed = true
        }
        if changed { try FileSystemSupport.synchronizeDirectory(folder) }
    }
}
