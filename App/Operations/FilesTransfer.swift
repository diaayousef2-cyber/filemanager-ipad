import SwiftUI
import UIKit
import UniformTypeIdentifiers
import FileManagerCore

/// Presents the system document picker from UIKit, with the delegate owned here rather than by
/// a SwiftUI view. SwiftUI's `fileImporter` lost its result when the explorer that presented it
/// was rebuilt while the picker was open (and LiveContainer guests are fragile with pickers that
/// open files in place), so "Open" appeared to do nothing (B-199).
@MainActor final class DocumentPickerPresenter: NSObject, UIDocumentPickerDelegate {
    private var finish: (([URL]) -> Void)?
    private var current: UIDocumentPickerViewController?

    /// `picked` runs with the chosen URLs, or with none when the picker is cancelled.
    func present(_ picker: UIDocumentPickerViewController, for owner: AppModel, picked: @escaping ([URL]) -> Void) {
        dismiss()
        guard !owner.windowClosed, !owner.obscured, !owner.unlockPrompt, let presenter = Self.topController(in: owner.scene) else { picked([]); return }
        picker.delegate = self
        picker.modalPresentationStyle = .formSheet
        current = picker; finish = picked
        owner.corners.windows.makeWay()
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
    /// Never present a private export over a different scene. A single foreground host (including
    /// LiveContainer) may be used when SwiftUI hasn't supplied this window's scene yet.
    static func topController(in scene: UIWindowScene? = nil) -> UIViewController? {
        let foreground = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
        guard let host = scene ?? (foreground.count == 1 ? foreground.first : nil), foreground.contains(where: { $0 === host }) else { return nil }
        let windows = host.windows.filter { !$0.isHidden && $0.rootViewController != nil }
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
        let target = creationTarget, origin = fileInteractionSession, arrival = arrival(in: creationAlbum)
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        self.documentPicker.present(picker, for: self) { [weak self] urls in
            guard let self, !urls.isEmpty else { return }
            self.importURLs(urls, into: target, cleanup: urls, startedIn: origin, completed: arrival)
        }
    }
    /// Import a whole folder from Files, read in place with its security scope.
    func presentFolderImporter() {
        guard canImport else { return }
        let target = creationTarget, origin = fileInteractionSession, arrival = arrival(in: creationAlbum)
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = true
        self.documentPicker.present(picker, for: self) { [weak self] urls in
            guard let self, !urls.isEmpty else { return }
            self.importURLs(urls, into: target, startedIn: origin, completed: arrival)
        }
    }
    /// Export to Files: the person chooses where copies go (a USB drive, another app's folder).
    /// Private items ask first; their readable copies live in protected temporary storage only
    /// until the picker closes.
    func exportToFiles(_ entries: [ExplorerEntry], confirmed: Bool = false) {
        let items = entries.filter { !$0.inTrash && $0.id != Self.publicMirrorID }
        guard !items.isEmpty else { return }
        let encrypted = items.contains { $0.vaultID != nil }
        if encrypted && !confirmed { confirmation = .exportToFiles(items); return }
        let origin = fileInteractionSession, session = privateAlbumSession, request = UUID()
        exportPresentation = request
        run("Preparing export") {
            guard !self.windowClosed, self.fileInteractionSession == origin, self.exportPresentation == request else { throw CancellationError() }
            var scratch: URL?, handedToPicker = false
            defer { if !handedToPicker, let scratch { try? FileManager.default.removeItem(at: scratch) } }
            var urls: [URL] = []
            if encrypted {
                guard let session else { throw FMError.locked }
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Preview/Export-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
                scratch = directory
                urls = try await self.materializeVault(items.filter { $0.vaultID != nil }, into: directory, session: session)
            }
            guard !self.windowClosed, origin == self.fileInteractionSession, self.exportPresentation == request else { throw CancellationError() }
            urls += try items.filter { $0.vaultID == nil }.map(self.publicExportURL)
            try Task.checkCancellation()
            guard !urls.isEmpty else { throw FMError.invalidPath }
            let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
            let disposable = scratch
            handedToPicker = true
            self.documentPicker.present(picker, for: self) { [weak self] exported in
                if let disposable { try? FileManager.default.removeItem(at: disposable) }
                guard let self, origin == self.fileInteractionSession, request == self.exportPresentation, !exported.isEmpty else { return }
                self.selecting = false
                self.showToast("Exported " + Format.count(exported.count, "item") + " to Files", symbol: "square.and.arrow.up.on.square")
            }
        }
    }
}
