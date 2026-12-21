import SwiftUI
import FileManagerCore

/// What to do with items whose names are already used in the destination.
enum ConflictPolicy: Sendable {
    /// Both stay; the new one gets a numbered name.
    case keepBoth
    /// The existing item moves to Recently Deleted first (never deleted outright).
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
    fileprivate let answer: CheckedContinuation<ConflictPolicy?, Never>
    var title: String {
        names.count == 1 ? "“" + names[0] + "” already exists in “" + folder + "”" : AppModel.count(names.count, "item") + " already exist in “" + folder + "”"
    }
    var message: String {
        let listed = names.count > 1 ? "\n\n" + names.prefix(4).joined(separator: "\n") + (names.count > 4 ? "\n…" : "") : ""
        return "Keep both, replace the existing " + (names.count == 1 ? "item" : "items") + " (moved to Recently Deleted), or skip " + (names.count == 1 ? "it." : "them.") + listed
    }
}

extension AppModel {
    /// Asks once and waits for the answer; nil means Cancel. Questions are asked one at a time.
    func askConflict(names: [String], folder: String, verb: String) async -> ConflictPolicy? {
        await withCheckedContinuation { continuation in
            let question = ConflictQuestion(names: names, folder: folder, verb: verb, answer: continuation)
            if conflict == nil && conflictPresentation == nil { conflict = question } else { conflictQueue.append(question) }
        }
    }
    /// Answers the question on screen and shows the next one.
    func answerConflict(_ policy: ConflictPolicy?) {
        guard let question = conflict else { return }
        conflict = nil
        question.answer.resume(returning: policy)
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

    /// The names among `names` already used in `target`, ignoring items that are themselves
    /// part of the operation (`moving`).
    func conflictingNames(_ names: [String], in target: FolderTarget, moving: Set<String> = []) async throws -> [String] {
        switch target {
        case .publicFolder(let folder):
            let taken = try await publicStore.existingNames(names, in: folder)
            return names.filter { name in taken[name].map { !moving.contains(PublicStore.join(folder, $0)) } ?? false }
        case .vaultFolder(let parent):
            let owners = try await vault.owners(ofNames: names, in: parent)
            return names.filter { name in owners[name].map { !moving.contains($0.uuidString) } ?? false }
        }
    }
    /// Moves the items that use `names` in `target` to Recently Deleted, for Replace. Returns the
    /// change to record for Undo.
    func trashExisting(_ names: [String], in target: FolderTarget) async throws -> ReversibleChange {
        switch target {
        case .publicFolder(let folder):
            // The existing items under their own names, so Recently Deleted restores them exactly.
            let actual = try await publicStore.existingNames(names, in: folder)
            let ids = try await publicStore.moveToTrash(names.compactMap { actual[$0] }.map { PublicStore.join(folder, $0) })
            return .publicTrashed(ids)
        case .vaultFolder(let parent):
            let owners = try await vault.owners(ofNames: names, in: parent)
            let ids = names.compactMap { owners[$0] }
            try await vault.moveToTrash(ids)
            return .vaultTrashed(ids)
        }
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
    @ObservedObject var model: AppModel
    func body(content: Content) -> some View {
        content.alert(Text(model.conflict?.title ?? ""), isPresented: Binding(get: { model.conflict != nil }, set: { if !$0, model.conflict != nil { model.answerConflict(nil) } }),
                      presenting: model.conflict) { question in
            Button("Keep Both") { model.answerConflict(.keepBoth) }.accessibilityIdentifier("conflict.keepBoth")
            Button("Replace", role: .destructive) { model.answerConflict(.replace) }.accessibilityIdentifier("conflict.replace")
            Button("Skip") { model.answerConflict(.skip) }.accessibilityIdentifier("conflict.skip")
            Button("Cancel", role: .cancel) { model.answerConflict(nil) }
        } message: { question in
            Text(question.message)
        }
    }
}
