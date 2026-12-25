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
        init(_ file: OpenFile) throws {
            members = try ArchiveEngine.contents(file)
            var files = 0, bytes: Int64 = 0
            for member in members ?? [] where !member.folder { files += 1; bytes = bytes.addingReportingOverflow(max(0, member.size ?? 0)).partialValue }
            self.files = files; self.bytes = members?.contains { $0.size == nil } == true ? nil : max(0, bytes)
        }
    }
}

private struct ArchiveList: View {
    @EnvironmentObject private var model: AppModel
    let file: OpenFile
    let contents: ArchiveView.Contents
    @State private var query = ""
    @State private var found: [Int]?
    @State private var started = false
    var body: some View {
        let members = contents.members ?? []
        CardList(tint: Design.color(.archive)) {
            Section {
                VStack(spacing: Design.Space.m) {
                    // It opens as the files come out.
                    SymbolTile(symbol: started ? "shippingbox.and.arrow.backward.fill" : "archivebox.fill", tint: Design.color(.archive), scale: 2.4)
                        .background { Ripples(active: started, tint: Design.color(.archive)).frame(width: 190, height: 190) }
                        .padding(.vertical, Design.Space.m)
                    Text(summary).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if !file.entry.inTrash {
                        HStack(spacing: Design.Space.m) {
                            Button(started ? "Extracting…" : "Extract", systemImage: "arrow.up.bin") { started = true; model.extract(file.entry) }
                                .primaryAction().disabled(started).accessibilityIdentifier("archive.extract")
                            Button("Extract To…", systemImage: "folder") { model.sheet = .destination(DestinationRequest(items: [file.entry], mode: .extract)) }.secondaryAction()
                        }
                        Text(started ? "You can close this: the new folder appears beside the archive." : "Extracting makes a new folder beside the archive.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity).padding(.vertical, Design.Space.s)
            }
            .listRowBackground(Color.clear)
            if !members.isEmpty {
                Section(found.map { $0.count == 1 ? "1 found" : $0.count.formatted() + " found" } ?? Format.count(members.count, "item")) {
                    if let found { ForEach(found, id: \.self) { row(members[$0]) } } else { ForEach(members.indices, id: \.self) { row(members[$0]) } }
                }
            }
        }
        .readableColumn()
        .overlay { if found?.isEmpty == true { NoResults(query: query) } }
        .searchable(text: $query, prompt: "Find in this archive").searchBeforeDone()
        .task(id: query) { await search() }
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
        let text = query, members = contents.members ?? []
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { found = nil; return }
        do {
            try await Task.sleep(for: .milliseconds(150))
            let matcher = TextMatcher(text)
            let hits = try await BackgroundWork.run { members.indices.filter { matcher.matches(members[$0].path) } }
            if !Task.isCancelled { found = hits }
        } catch {}
    }
}
