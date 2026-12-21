import SwiftUI
import FileManagerCore

/// Only ciphertext survives a private lock. The plaintext document and its verified
/// base digest live inside the existing vault-sealed workspace envelope.
struct BrowserRecoveryDraft: Codable, Equatable {
    let part: String
    let base: Data?
    let data: Data
    let requiresDecision: Bool
}

struct BrowserLockDrafts {
    var sealed: [VaultBrowserPart: Data] = [:]
    var unsaved: Set<VaultBrowserPart> = []
}

@MainActor final class BrowserDraftMemory: ObservableObject {
    struct Entry: Identifiable {
        let id = UUID()
        let part: VaultBrowserPart
        let sealed: Data
    }
    @Published private(set) var items: [UUID: [Entry]] = [:]
    @Published private(set) var failed: Set<UUID> = []
    // Fail visibly rather than evict another library's sole copy under pressure.
    private static let maximumBytes = 144 * 1_048_576
    private static let maximumCount = 32

    func remember(_ result: BrowserLockDrafts, owner: UUID, vault: VaultStore) async {
        if !result.unsaved.isEmpty { failed.insert(owner) }
        for part in VaultBrowserPart.allCases {
            guard let sealed = result.sealed[part] else { continue }
            let existing = items[owner] ?? []
            // Equal drafts get fresh random envelopes. Compare only while this
            // library is still open, and only on the rare failed-save path.
            if !existing.isEmpty, let incoming = try? await vault.openWorkspace(sealed) {
                var duplicate = false
                for prior in existing where prior.part == part {
                    if let older = try? await vault.openWorkspace(prior.sealed), older == incoming { duplicate = true; break }
                }
                if duplicate { continue }
            }
            let all = items.values.joined()
            guard all.count < Self.maximumCount, sealed.count <= Self.maximumBytes - all.reduce(0, { $0 + $1.sealed.count }) else {
                failed.insert(owner); continue
            }
            items[owner, default: []].append(Entry(part: part, sealed: sealed))
        }
    }

    /// Retry only against the authenticated baseline, not an externally changed
    /// document. A conflict remains available as a separate, user-requested file.
    func recover(owner: UUID, vault: VaultStore, state: [VaultBrowserPart: Data],
                 active: @MainActor () -> Bool) async -> [VaultBrowserPart: Data] {
        var result = state
        for entry in items[owner] ?? [] {
            guard active() else { break }
            do {
                let draft = try await decode(entry, vault: vault)
                guard active() else { break }
                guard !draft.requiresDecision else { continue }
                try await vault.restoreBrowserDraft(draft.data, part: entry.part, base: draft.base, vaultID: owner)
                // The actor either published these exact bytes or verified that
                // they were already there. It is safe to release this RAM copy.
                result[entry.part] = draft.data
                remove(entry.id, owner: owner)
            } catch { continue }
        }
        return result
    }

    func keepCopy(_ entry: Entry, owner: UUID, vault: VaultStore) async throws -> String {
        guard items[owner]?.contains(where: { $0.id == entry.id }) == true else { throw FMError.invalidData }
        let draft = try await decode(entry, vault: vault)
        let name = try await vault.keepBrowserRecoveryCopy(draft.data, part: entry.part, vaultID: owner)
        remove(entry.id, owner: owner)
        return name
    }

    private func decode(_ entry: Entry, vault: VaultStore) async throws -> BrowserRecoveryDraft {
        let data = try await vault.openWorkspace(entry.sealed)
        let draft = try PropertyListDecoder().decode(BrowserRecoveryDraft.self, from: data)
        guard draft.part == entry.part.rawValue, draft.data.count <= 16 * 1_048_576,
              draft.base == nil || draft.base?.count == 32 else { throw FMError.invalidData }
        return draft
    }

    func remove(_ id: UUID, owner: UUID) {
        items[owner]?.removeAll { $0.id == id }
        if items[owner]?.isEmpty == true { items[owner] = nil }
    }

    func acknowledgeWarning(owner: UUID) { failed.remove(owner) }
    func reset() { items = [:]; failed = [] }
}

struct BrowserRecoverySection: View {
    @ObservedObject var memory: BrowserDraftMemory
    @ObservedObject var model: BrowserModel
    let owner: UUID
    let vault: VaultStore
    @State private var working: UUID?
    @State private var discard: BrowserDraftMemory.Entry?
    @State private var report: String?

    var body: some View {
        let entries = memory.items[owner] ?? []
        if !entries.isEmpty || memory.failed.contains(owner) {
            Section {
                if memory.failed.contains(owner) {
                    Label("Some changes could not be kept in recovery memory. Check the saved browser data and your backup.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                    Button("Dismiss Warning") { memory.acknowledgeWarning(owner: owner) }
                }
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(entry.part.rawValue.capitalized).font(.headline)
                        Button("Save a Separate Copy in Private Files", systemImage: "doc.on.doc") {
                            guard working == nil else { return }
                            working = entry.id
                            Task {
                                defer { working = nil }
                                do {
                                    let name = try await memory.keepCopy(entry, owner: owner, vault: vault)
                                    if model.browsingAvailable { report = "Saved " + name + " in the private library." }
                                } catch { if model.browsingAvailable { report = error.localizedDescription } }
                            }
                        }.disabled(working != nil)
                        Button("Discard Temporary Copy", role: .destructive) { discard = entry }
                            .disabled(working != nil)
                    }.padding(.vertical, 4)
                }
                if let report { Text(report).font(.footnote).foregroundStyle(.secondary) }
            } header: { Text("Unsaved Browser Changes") } footer: {
                Text("A saved document could not be safely replaced. Edits are held in encrypted memory until the app closes. Saving a separate copy leaves the original untouched.")
            }
            .confirmationDialog("Discard the only temporary copy?", isPresented: Binding(get: { discard != nil }, set: { if !$0 { discard = nil } }),
                                titleVisibility: .visible, presenting: discard) { entry in
                Button("Discard Temporary Copy", role: .destructive) { memory.remove(entry.id, owner: owner) }
            }
        }
    }
}
