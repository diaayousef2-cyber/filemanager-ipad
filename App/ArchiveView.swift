import SwiftUI
import FileManagerCore
import LibArchive

struct ArchiveMember: Identifiable, Sendable { var id: String { path }; let path: String; let size: Int64; let directory: Bool }

/// Stream through the dependency's public API; all output goes through our path policy.
enum ArchiveEngine {
    static func walk(url: URL, output: URL? = nil) throws -> [ArchiveMember] {
        var members: [ArchiveMember] = [], names = Set<String>()
        var expanded: Int64 = 0, written: Int64 = 0
        var handle: FileHandle?
        var activePath: String?
        defer { try? handle?.close() }
        try ArchiveReader().readDataBlocks(in: url, selecting: { entry in
            try Task.checkCancellation()
            let directory = entry.fileType == .directory
            let path = directory && entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
            try PathPolicy.validate(path)
            guard (directory || entry.fileType == .regular), entry.symlinkTarget == nil, entry.hardlinkTarget == nil, !entry.isDataEncrypted, !entry.isMetadataEncrypted else { throw FMError.unsupported("Links, special files, and encrypted archive entries are not extracted.") }
            guard names.insert(path.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))).inserted, members.count < 10_000 else { throw FMError.invalidData }
            let size = entry.size
            guard size >= 0, size <= 20 * 1024 * 1_048_576 else { throw FMError.tooLarge }
            expanded += size
            guard expanded <= 50 * 1024 * 1_048_576 else { throw FMError.tooLarge }
            members.append(ArchiveMember(path: path, size: size, directory: directory))
            guard let output else { return .skip }
            let destination = try PathPolicy.child(path, of: output)
            if directory { try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true); return .skip }
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: destination, options: [.withoutOverwriting, .completeFileProtection])
            handle = try FileHandle(forWritingTo: destination); activePath = entry.path; written = 0
            return .read
        }, didFinishEntry: { entry, eof in
            guard eof, activePath == entry.path, let outputHandle = handle else { throw FMError.invalidData }
            try outputHandle.truncate(atOffset: UInt64(entry.size)); try outputHandle.close(); handle = nil; activePath = nil
        }, { entry, block in
            try Task.checkCancellation()
            guard activePath == entry.path, let outputHandle = handle, block.offset >= written, block.offset <= entry.size, Int64(block.data.count) <= entry.size - block.offset else { throw FMError.invalidData }
            try outputHandle.seek(toOffset: UInt64(block.offset)); try outputHandle.write(contentsOf: block.data)
            written = block.offset + Int64(block.data.count)
            return .continueReading
        })
        return members
    }
    static func extract(url: URL, destination: URL) throws {
        let staging = try StagingArea.freshURL()
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        defer { try? FileManager.default.removeItem(at: staging) }
        _ = try walk(url: url, output: staging)
        try Task.checkCancellation()
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw FMError.conflict }
        try FileManager.default.moveItem(at: staging, to: destination)
    }
}

struct ArchiveView: View {
    let file: OpenFile
    @EnvironmentObject private var model: AppModel
    @State private var members: [ArchiveMember] = []
    @State private var error: String?
    @State private var loading = true
    @State private var requested = false
    var body: some View {
        List {
            Section {
                if loading { ProgressView("Reading archive…") }
                if let error { Text(error).foregroundStyle(.secondary) }
                // Both libraries extract into a new folder beside the archive; private
                // archives are unpacked in protected staging and encrypted on import.
                Button(requested ? "Extracting into a folder beside the archive…" : "Extract to a Folder", systemImage: "archivebox") {
                    requested = true; model.extract(file.entry)
                }
                .disabled(requested || file.entry.inTrash)
                if requested { Text("You can close this viewer; the new folder appears when extraction finishes.").font(.subheadline).foregroundStyle(.secondary) }
                if file.url == nil { Text("Private archives list their contents after extraction.").font(.subheadline).foregroundStyle(.secondary) }
            }
            if !members.isEmpty {
                Section(AppModel.count(members.count, "item")) {
                    ForEach(members) { member in
                        HStack {
                            Image(systemName: member.directory ? "folder" : "doc").foregroundStyle(Design.accent)
                            Text(member.path).lineLimit(2)
                            Spacer()
                            if !member.directory { Text(ByteCountFormatter.string(fromByteCount: member.size, countStyle: .file)).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
        }
        .task {
            guard let url = file.url else { loading = false; return }
            do { members = try await BackgroundWork.run { try ArchiveEngine.walk(url: url) } }
            catch { self.error = error.localizedDescription }
            loading = false
        }
    }
}
