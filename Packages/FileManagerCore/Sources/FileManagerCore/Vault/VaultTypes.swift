import Foundation

/// Failed-entry state for the passcode screen.
public struct LockoutStatus: Sendable, Equatable {
    public var failures: Int
    /// Seconds until another passcode may be entered.
    public var remaining: TimeInterval
}

/// Security state of the open library, for Settings.
public struct VaultSecurity: Sendable, Equatable {
    /// Face ID (or Touch ID) opens this library after the folder sequence.
    public var biometrics: Bool
    public var biometricKind: BiometricKind
    /// The main library manages the second passcode.
    public var mainLibrary: Bool
    public var secondPasscode: Bool
}

public struct BackupReport: Sendable, Equatable {
    public var folder: URL
    /// Files that were damaged in the library and could not be copied.
    public var damaged: [String]
    /// Only lists omitted with the owner’s explicit approval, named by library.
    public var skippedLists: [String] = []
    /// Files written, when an earlier backup was brought up to date.
    public var updated: Int?
}

public struct RestoreReport: Sendable, Equatable {
    public var files: Int
    public var bytes: Int64
    /// Files whose data was missing or damaged in the backup. Everything else was restored.
    public var missing: [String]
    /// Small lists of the library that were damaged in the backup, by the names the owner knows ("playback positions").
    /// They start empty; files and folders are not concerned.
    public var lists: [String] = []
    /// The same of the second library, only for whoever replaces both.
    public var secondLists: [String] = []
    /// Recovery was partial: some data could not be verified, or unlisted files were rescued.
    public var incomplete: Bool
}

/// A file that could not be brought into the library, and why. The rest of its batch goes on.
public struct ItemFailure: Sendable, Equatable {
    public var name: String
    public var message: String
    public init(name: String, message: String) { self.name = name; self.message = message }
}

/// Files imported in one call, and the ones that failed.
public struct VaultImport: Sendable {
    public var items: [LibraryItem] = []
    public var failures: [ItemFailure] = []
}

/// A bounded, owned snapshot of short-lived provider bytes, or a URL whose owner
/// keeps it alive until import returns. Both use the same durable batch publication.
public struct VaultImportSource: Sendable {
    public static let memoryLimit = 4 * 1_048_576
    enum Payload: Sendable { case file(URL), memory(Data, modified: Date, created: Date?) }
    let payload: Payload
    public let name: String
    public var memoryBytes: Int? { if case .memory(let data, _, _) = payload { return data.count }; return nil }

    public static func file(_ url: URL, name: String? = nil) -> Self {
        Self(payload: .file(url), name: name ?? url.lastPathComponent)
    }
    /// Only known, regular files no larger than four MiB may enter RAM. The open
    /// descriptor and provider name must still identify the original after reading.
    /// A larger file returns nil without opening or reading any payload bytes.
    public static func capturingSmallFile(_ url: URL, named name: String) throws -> Self? {
        try Task.checkCancellation()
        try PathPolicy.filename(name)
        let original = try FileSystemSupport.Stamp(url)
        guard original.length <= UInt64(memoryLimit) else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        func verify() throws {
            guard try FileSystemSupport.Stamp(url) == original, original.describes(handle) else { throw FMError.conflict }
        }
        try verify()
        let created = (try? url.freshResourceValues(forKeys: [.creationDateKey]))?.creationDate
        let data = try BoundedIO.readUpTo(handle, count: Int(original.length) + 1)
        guard data.count == Int(original.length) else { throw FMError.conflict }
        try verify()
        try Task.checkCancellation()
        return Self(payload: .memory(data, modified: original.modified, created: created), name: name)
    }
}

/// What opening the library had to repair. Nothing is ever deleted by a repair.
public struct VaultRepair: Sendable, Equatable {
    /// Recent changes after a damaged change record were left out.
    public var droppedChanges: Bool
    /// The file list was rebuilt from the previous one and from the files themselves.
    public var rebuilt: Bool
    /// Files found without a record and placed in "Recovered Files".
    public var recoveredFiles: Int
    /// Both encrypted candidates are preserved; neither could safely replace the other.
    public var conflictingCopies: Int = 0
}

/// The private browser's saved documents.
public enum VaultBrowserPart: String, CaseIterable, Sendable {
    case sessions, history, library, websiteData

    var filename: String { "browser-" + rawValue + ".dat" }
    var domain: Data { Data(("FileManager/browser/v1/" + rawValue).utf8) }
}
