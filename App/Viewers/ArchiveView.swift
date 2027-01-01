import SwiftUI
import FileManagerCore

/// What an archive holds, and unpacking it.
struct ArchiveView: View {
    let file: OpenFile
    var body: some View {
        FileContents(file: file, read: { file in try await BackgroundWork.run { try Contents(file) } }) { ArchiveList(file: file, contents: $0) }
    }

    struct Contents: Sendable {
        /// Nil: only extracting tells.
        let members: [ArchiveMember]?
        let files: Int
        /// Nil: a packed file whose size only shows when it is unpacked.
        let bytes: Int64?
        /// Why not all of it can be read.
        let damage: String?
        init(_ file: OpenFile) throws {
            let listing = try ArchiveEngine.contents(file)
            members = listing.members; damage = listing.damage
            var files = 0, bytes: Int64? = members == nil ? nil : 0
            for (index, member) in (members ?? []).enumerated() {
                if index & 1023 == 0 { try Task.checkCancellation() }
                guard !member.folder else { continue }; files += 1
                if let sum = bytes, let size = member.size, size >= 0, sum <= Int64.max - size { bytes = sum + size }
                else { bytes = nil } // Unknown or unrepresentable, never a zero or wrapped total.
            }
            self.files = files; self.bytes = bytes
        }
        /// A 200k-member archive can outlive several successive searches. Stop old
        /// scans cooperatively and retain only integer positions, not path copies.
        nonisolated static func matches(_ members: [ArchiveMember], _ query: String) throws -> [Int] {
            let matcher = TextMatcher(query)
            guard !matcher.isEmpty else { return [] }
            var matches: [Int] = []
            for index in members.indices {
                if index & 255 == 0 { try Task.checkCancellation() }
                if matcher.matches(members[index].path) { matches.append(index) }
            }
            return matches
        }
    }
}

private struct ArchiveList: View {
    @EnvironmentObject private var model: AppModel
    let file: OpenFile
    let contents: ArchiveView.Contents
    @State private var query = ""
    @State private var result: (query: String, positions: [Int])?
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    @State private var started = false
    var body: some View {
        let members = contents.members ?? []
        if members.isEmpty, contents.members != nil || contents.damage != nil { nothing } else { list(members) }
    }
    /// Nothing in it, or nothing that can be read: why, and only what works.
    @ViewBuilder private var nothing: some View {
        if let damage = contents.damage {
            EmptyState("This Archive Can’t Be Read", symbol: "exclamationmark.triangle", message: damage + (contents.members == nil ? " Its list of contents is missing; some of the files may still come out." : " Nothing in it can be extracted. Download it again, or ask for another copy."), tint: Design.warning) {
                VStack(spacing: Design.Space.m) {
                    if contents.members == nil, !file.entry.inTrash { salvage.primaryAction() }
                    HStack(spacing: Design.Space.m) {
                        if !file.entry.inTrash { Button("Share", systemImage: "square.and.arrow.up") { model.shareOpenedFile(file.entry, scope: .current(model)) }.secondaryAction().accessibilityIdentifier("archive.share") }
                        Button("Get Info", systemImage: "info.circle") { model.sheet = .info([file.entry]) }.secondaryAction()
                        OpenWithMenu(file: file).secondaryAction()
                    }
                }
            }
        } else { EmptyState("This Archive Is Empty", symbol: "archivebox", message: "There is nothing in it to extract.", tint: Design.color(.archive)) }
    }
    /// The buttons rest until it has ended, however it did.
    private func extract(salvaging: Bool) {
        guard !started, let job = model.extract(file.entryAsShown, salvaging: salvaging) else { return }
        started = true
        Task { await job.finished(); started = false }
    }
    private var salvage: some View {
        Button(started ? "Extracting…" : "Extract What Is Readable", systemImage: "shippingbox.and.arrow.backward") { extract(salvaging: true) }
            .disabled(started).accessibilityIdentifier("archive.salvage")
    }
    private func list(_ members: [ArchiveMember]) -> some View {
        let found = result.flatMap { $0.query == term ? $0.positions : nil }
        return CardList(tint: Design.color(.archive)) {
            Section {
                VStack(spacing: Design.Space.m) {
                    // It opens as the files come out.
                    SymbolTile(symbol: started ? "shippingbox.and.arrow.backward.fill" : "archivebox.fill", tint: Design.color(.archive), scale: 2.4)
                        .background { if started { Ripples(tint: Design.color(.archive)).frame(width: 190, height: 190).transition(.opacity) } }
                        .padding(.vertical, Design.Space.m)
                    Text(summary).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if let damage = contents.damage {
                        NoticeBanner("Not all of it can be read", detail: damage + " These are the files before the damage; there may be more behind it.", symbol: "exclamationmark.triangle.fill", tone: .warning)
                        if !file.entry.inTrash { salvage.primaryAction() }
                    } else if !file.entry.inTrash {
                        HStack(spacing: Design.Space.m) {
                            Button(started ? "Extracting…" : "Extract", systemImage: "shippingbox.and.arrow.backward") { extract(salvaging: false) }
                                .primaryAction().disabled(started).accessibilityIdentifier("archive.extract")
                            Button("Extract To…", systemImage: "folder") { model.sheet = .destination(DestinationRequest(items: [file.entryAsShown], mode: .extract)) }.secondaryAction()
                        }
                        Text(started ? "You can close this: the new folder appears beside the archive." : "Extracting makes a new folder beside the archive.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity).padding(.vertical, Design.Space.s)
                .motion(value: started)
            }
            .listRowBackground(Color.clear)
            if !members.isEmpty {
                Section(found.map { $0.count == 1 ? "1 found" : $0.count.formatted() + " found" } ?? (term.isEmpty ? Format.count(members.count, "item") : "Search results")) {
                    if term.isEmpty { ForEach(members.indices, id: \.self) { row(members[$0]) } }
                    else if let found {
                        if found.isEmpty { NoResults(query: term) }
                        else { ForEach(found, id: \.self) { row(members[$0]) } }
                    } else { ProgressView("Searching…") }
                }
            }
        }
        .readableColumn()
        .searchable(text: $query, prompt: "Find in this archive").searchBeforeDone()
        .task(id: term) { await search() }
    }
    private var summary: String {
        guard contents.members != nil else { return "What is inside shows after extracting. Archives of this kind have to be read from front to back." }
        return Format.count(contents.files, "file") + (contents.bytes.map { " · " + Format.bytes($0) + " when extracted" } ?? "")
    }
    private func row(_ member: ArchiveMember) -> some View {
        let folder = PublicPath.parent(of: member.path), kind = member.folder ? FileKind.folder : FileKind(extension: (member.path as NSString).pathExtension)
        return RowLabel(member.name, detail: folder.isEmpty ? nil : folder, symbol: kind.symbol, tint: Design.color(kind), filled: false, value: member.folder ? nil : member.size.map { Format.bytes($0) })
    }
    private func search() async {
        let text = term, members = contents.members ?? []
        guard !text.isEmpty else { result = nil; return }
        do {
            try await Task.sleep(for: .milliseconds(150))
            let hits = try await BackgroundWork.run { try ArchiveView.Contents.matches(members, text) }
            if !Task.isCancelled, term == text { result = (text, hits) }
        } catch { /* This search was superseded. */ }
    }
}
