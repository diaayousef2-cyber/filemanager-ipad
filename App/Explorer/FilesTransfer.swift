import SwiftUI
import UIKit
import UniformTypeIdentifiers
import FileManagerCore

/// Presents the system document picker from UIKit, with the delegate owned here rather than by
/// a SwiftUI view. SwiftUI's `fileImporter` lost its result when the explorer that presented it
/// was rebuilt while the picker was open (and LiveContainer guests are fragile with pickers that
/// open files in place), so "Open" appeared to do nothing (B-199).
@MainActor final class DocumentPickerPresenter: NSObject, UIDocumentPickerDelegate {
    static let shared = DocumentPickerPresenter()
    private var finish: (([URL]) -> Void)?
    private var current: UIDocumentPickerViewController?

    /// `picked` runs with the chosen URLs, or with none when the picker is cancelled.
    func present(_ picker: UIDocumentPickerViewController, picked: @escaping ([URL]) -> Void) {
        if let current { current.dismiss(animated: false); let previous = finish; finish = nil; previous?([]) }
        guard let presenter = Self.topController() else { picked([]); return }
        picker.delegate = self
        picker.modalPresentationStyle = .formSheet
        current = picker; finish = picked
        presenter.present(picker, animated: true)
    }
    /// Closes an open picker (the library locked); its owner hears nothing was chosen.
    func dismiss() {
        guard let current else { return }
        let handler = finish
        finish = nil; self.current = nil
        current.dismiss(animated: false)
        handler?([])
    }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { complete(controller, urls) }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { complete(controller, []) }
    private func complete(_ controller: UIDocumentPickerViewController, _ urls: [URL]) {
        guard controller === current else { return }
        let handler = finish
        finish = nil; current = nil
        handler?(urls)
    }
    static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.sorted { ($0.activationState == .foregroundActive ? 0 : 1) < ($1.activationState == .foregroundActive ? 0 : 1) }.flatMap(\.windows)
        // The privacy cover lives in its own window above the app; never present onto it.
        guard let window = windows.first(where: { $0.isKeyWindow && $0.windowLevel == .normal }) ?? windows.first(where: { $0.windowLevel == .normal }) else { return nil }
        var top = window.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}

extension AppModel {
    /// Import from Files. Files arrive as copies made by the system (no security scope to keep),
    /// which are removed after the import.
    func presentFileImporter() {
        guard canImport else { return }
        let target = creationTarget, origin = fileInteractionSession
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        DocumentPickerPresenter.shared.present(picker) { [weak self] urls in
            guard let self, !urls.isEmpty else { return }
            self.importURLs(urls, into: target, cleanup: urls, startedIn: origin)
        }
    }
    /// Import a whole folder from Files, read in place with its security scope.
    func presentFolderImporter() {
        guard canImport else { return }
        let target = creationTarget, origin = fileInteractionSession
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = true
        DocumentPickerPresenter.shared.present(picker) { [weak self] urls in
            guard let self, !urls.isEmpty else { return }
            self.importURLs(urls, into: target, startedIn: origin)
        }
    }
    /// Export to Files: the person chooses where copies go (a USB drive, another app's folder).
    /// Private items ask first; their readable copies live in protected temporary storage only
    /// until the picker closes.
    func exportToFiles(_ entries: [ExplorerEntry], confirmed: Bool = false) {
        let items = entries.filter { !$0.inTrash }
        guard !items.isEmpty else { return }
        let encrypted = items.contains { $0.vaultID != nil }
        if encrypted && !confirmed { confirmation = .exportToFiles(items); return }
        run("Preparing export") {
            var urls: [URL] = []
            var scratch: URL?
            if encrypted {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Preview/Export-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
                scratch = directory
                do { urls = try await self.materializeVault(items, into: directory) }
                catch { try? FileManager.default.removeItem(at: directory); throw error }
            } else {
                urls = try items.compactMap(\.publicPath).map { try self.publicStore.fileURL($0) }
            }
            let token = self.epoch
            let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
            DocumentPickerPresenter.shared.present(picker) { [weak self] exported in
                if let scratch { try? FileManager.default.removeItem(at: scratch) }
                guard let self, token == self.epoch, !exported.isEmpty else { return }
                self.selecting = false
                self.showToast("Exported " + Self.count(exported.count, "item") + " to Files", symbol: "folder.badge.plus")
            }
        }
    }
}
