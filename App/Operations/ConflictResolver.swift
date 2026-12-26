import SwiftUI
import FileManagerCore

/// What to do with items whose names are already used in the destination.
enum ConflictPolicy: Sendable {
    /// Both stay; the new one gets a numbered name.
    case keepBoth
    /// Publish a completed replacement atomically and retain the previous item in Recently Deleted.
    case replace
    /// The conflicting items are left where they are.
    case skip
}

/// One question about name conflicts, answered once for every conflicting item of an operation.
struct ConflictQuestion: Identifiable {
    let id = UUID()
    /// Conflicting names, in the order of the operation.
    let names: [String]
    let folder: String
    let verb: String
    let canReplace: Bool
    fileprivate let answer: CheckedContinuation<ConflictPolicy?, Never>
    var title: String {
        names.count == 1 ? "“" + names[0] + "” already exists in “" + folder + "”" : Format.count(names.count, "item") + " already exist in “" + folder + "”"
    }
    var message: String {
        let listed = names.count > 1 ? "\n\n" + names.prefix(4).joined(separator: "\n") + (names.count > 4 ? "\n…" : "") : ""
        if !canReplace { return "Keep both or skip the conflicting items. Resumable transfers between libraries never remove an existing destination." + listed }
        return "Keep both, replace the existing " + (names.count == 1 ? "item" : "items") + " (moved to Recently Deleted), or skip " + (names.count == 1 ? "it." : "them.") + listed
    }
}

extension AppModel {
    /// Asks once and waits for the answer; nil means Cancel. Questions are asked one at a time.
    func askConflict(names: [String], folder: String, verb: String, canReplace: Bool = true) async -> ConflictPolicy? {
        guard !windowClosed else { return nil }
        return await withCheckedContinuation { continuation in
            let question = ConflictQuestion(names: names, folder: folder, verb: verb, canReplace: canReplace, answer: continuation)
            if conflict == nil && conflictPresentation == nil { conflict = question } else { conflictQueue.append(question) }
        }
    }
    /// Answers the question on screen and shows the next one.
    func answerConflict(_ policy: ConflictPolicy?) {
        guard let question = conflict else { return }
        conflict = nil
        question.answer.resume(returning: policy == .replace && !question.canReplace ? nil : policy)
        guard !conflictQueue.isEmpty else { return }
        // Leave the continuation in the queue until the previous alert has finished
        // dismissing. A lock can then cancel *every* question, including this one.
        conflictPresentation = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.conflictPresentation = nil
            if self.conflict == nil, !self.conflictQueue.isEmpty { self.conflict = self.conflictQueue.removeFirst() }
        }
    }
    /// Lock and library changes cancel every open question.
    func dropConflicts() {
        conflictPresentation?.cancel(); conflictPresentation = nil
        let pending = (conflict.map { [$0] } ?? []) + conflictQueue
        conflict = nil; conflictQueue = []
        for question in pending { question.answer.resume(returning: nil) }
    }

    /// Capture the destination owners *before* showing the conflict alert.
    /// Finder can replace a file at the same path while that alert is open.
    enum ReplacementOwner {
        case publicItem(path: String, id: PublicFileIdentity)
        case privateItem(FileManagerCore.LibraryItem)
    }
    func replacementOwners(_ names: [String], in target: FolderTarget, moving: Set<String> = []) async throws -> [String: ReplacementOwner] {
        var result: [String: ReplacementOwner] = [:]
        switch target {
        case .publicFolder(let folder):
            for (name, actual) in try await publicStore.existingNames(names, in: folder) {
                let path = PublicStore.join(folder, actual)
                guard !moving.contains(path) else { continue }
                guard let id = PublicFileIdentity.read(try publicStore.fileURL(path)) else { throw FMError.conflict }
                result[name] = .publicItem(path: path, id: id)
            }
        case .vaultFolder(let parent):
            for (name, id) in try await vault.owners(ofNames: names, in: parent) where !moving.contains(id.uuidString) {
                let item = try await vault.item(id)
                guard item.parent == parent, item.trashed == nil else { throw FMError.conflict }
                result[name] = .privateItem(item)
            }
        }
        return result
    }
    /// The display name of a folder target.
    func folderName(_ target: FolderTarget) async -> String {
        switch target {
        case .publicFolder(let folder): return folder.isEmpty ? "My Files" : (folder as NSString).lastPathComponent
        case .vaultFolder(let parent):
            guard let parent else { return "Private Library" }
            return (try? await vault.item(parent).name) ?? "Private Library"
        }
    }
}

/// The conflict question as a centered alert.
struct ConflictAlert: ViewModifier {
    let model: AppModel
    /// Closing the question without a button is Cancel.
    private var asking: Binding<Bool> { Binding(get: { model.conflict != nil }, set: { if !$0, model.conflict != nil { model.answerConflict(nil) } }) }
    func body(content: Content) -> some View {
        content.alert(Text(model.conflict?.title ?? ""), isPresented: asking,
                      presenting: model.conflict) { question in
            Button("Keep Both") { model.answerConflict(.keepBoth) }.accessibilityIdentifier("conflict.keepBoth")
            if question.canReplace { Button("Replace", role: .destructive) { model.answerConflict(.replace) }.accessibilityIdentifier("conflict.replace") }
            Button("Skip") { model.answerConflict(.skip) }.accessibilityIdentifier("conflict.skip")
            Button("Cancel", role: .cancel) { model.answerConflict(nil) }
        } message: { question in
            Text(question.message)
        }
    }
}
