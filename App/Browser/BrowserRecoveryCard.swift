import SwiftUI
import FileManagerCore

/// Browser changes that could not be saved when the library closed: keep each as a separate file, or discard it.
struct BrowserRecoveryCard: View {
    @ObservedObject var memory: BrowserDraftMemory
    let model: BrowserModel
    let owner: UUID
    let vault: VaultStore
    @State private var working: UUID?
    @State private var asked: Confirmation?
    @State private var report: String?

    var body: some View {
        let entries = memory.items[owner] ?? []
        if !entries.isEmpty || memory.failed.contains(owner) || report != nil {
            Card("Unsaved Browser Changes", symbol: "tray.full.fill", tint: Design.warning, wash: true) {
                if memory.failed.contains(owner) {
                    Text("Some changes could not be kept in recovery memory. Check the saved browser data and your backup.").font(.subheadline)
                    Button("Dismiss Warning") { memory.acknowledgeWarning(owner: owner) }.rowAction()
                }
                ForEach(entries) { entry in row(entry) }
                if let report { Text(report).font(.footnote).foregroundStyle(.secondary) }
                if !entries.isEmpty {
                    Text("A saved document could not be safely replaced. Edits are held in encrypted memory until the app closes. Saving a separate copy leaves the original untouched.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .confirmation($asked)
        }
    }

    private func row(_ entry: BrowserDraftMemory.Entry) -> some View {
        VStack(alignment: .leading, spacing: Design.Space.xs) {
            HStack { Text(entry.part.rawValue.capitalized).font(.headline); Spacer(minLength: 0); if working == entry.id { ProgressRing(size: 20) } }
            FlowLayout {
                Button("Save a Separate Copy") { keep(entry) }.rowAction(prominent: true)
                Button("Discard Temporary Copy", role: .destructive) {
                    asked = Confirmation("Discard the only temporary copy?", action: "Discard Temporary Copy") { memory.remove(entry.id, owner: owner) }
                }
                .rowAction()
            }
            .disabled(working != nil)
        }
    }
    private func keep(_ entry: BrowserDraftMemory.Entry) {
        guard working == nil else { return }
        working = entry.id
        Task {
            defer { working = nil }
            do {
                let name = try await memory.keepCopy(entry, owner: owner, vault: vault)
                if model.browsingAvailable { report = "Saved " + name + " in the private library." }
            } catch { if model.browsingAvailable { report = error.localizedDescription } }
        }
    }
}
