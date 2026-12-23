import SwiftUI
import PhotosUI

/// The window: the explorer (with Settings pushed over it) or the browser, a document preview over
/// them, and the media stage over everything: the full-screen player, floating and docked
/// pictures and the shelf. Each of the explorer and browser has a button in the top-left corner
/// that switches to the other.
struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @State private var unlocking = false
    @State private var shownUnlock = false
    @State private var generation: UUID?
    var body: some View {
        StageHost(stage: model.stage, previewing: model.opened != nil) {
            content
        } preview: {
            if let file = model.opened {
                FilePreview(file: file).id(file.id)
                    .transition(.move(edge: .bottom))
            }
        }
        .background { AppHUD(monitoring: model.hardwareMonitor).frame(width: 0, height: 0).accessibilityHidden(true) }
        .animation(Design.Motion.resolved(Design.Motion.move), value: model.opened?.id)
        .alert("File Manager", isPresented: noticeShown) {
            Button("OK", role: .cancel) { model.notice = nil }
        } message: { Text(model.notice ?? "") }
        .modifier(ExplorerDialogs())
        .overlay(alignment: .bottom) {
            ToastHost(model.toasts, bottom: model.selecting ? 76 : 20) { OperationCapsule(center: model.operations) }
        }
        // Owned here, above every screen, so a rebuilt explorer cannot drop the result.
        .photosPicker(isPresented: $model.importingPhotos, selection: $model.pickedPhotos, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
         .sheet(item: $model.thumbnailCandidate) { entry in
            if entry.folder { FolderThumbnailEditor(folder: entry) }
            else if entry.kind == .image { ImageThumbnailEditor(entry: entry) { model.setThumbnail(entry, choice: $0) } }
            else { ThumbnailEditor(entry: entry) }
        }
        .sheet(item: $model.descriptionCandidate) { entry in FileDescriptionEditor(entry: entry) }
        .sheet(isPresented: $model.paletteShown) { CommandPalette() }
        .fullScreenCover(isPresented: $model.albumBrowserModal) { AlbumLibraryView(modal: true) }
        .sheet(item: $model.playlistCandidate) { request in AlbumDestinationPicker(request: request) }
        .fullScreenCover(isPresented: $unlocking, onDismiss: unlockDismissed) { VaultAccessView().modifier(StatusBarClearance()) }
        .onAppear { generation = model.presentationID; reconcile() }
        .onChange(of: model.unlockPrompt) { _, _ in reconcile() }
    }
    @ViewBuilder private var content: some View {
        if model.playlistLibrary {
            AlbumLibraryView()
        } else if model.destination == .browser {
            NavigationStack {
                BrowserView(model: model.activeBrowser, showFiles: { model.show(.files) })
                    .id(model.inVault)
            }
        } else {
            NavigationStack {
                ExplorerView()
                    .navigationDestination(isPresented: $model.settingsShown) { SettingsView() }
            }
        }
    }
    private var noticeShown: Binding<Bool> {
        Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })
    }
    /// The passcode screen comes and goes with `unlockPrompt`, waiting for UIKit's real dismissal
    /// before presenting again.
    private func reconcile() {
        guard generation == model.presentationID else { return }
        if shownUnlock { if !model.unlockPrompt { unlocking = false }; return }
        if model.unlockPrompt { shownUnlock = true; unlocking = true }
    }
    private func unlockDismissed() {
        guard generation == model.presentationID else { return }
        shownUnlock = false; unlocking = false
        if model.unlockPrompt { model.unlockPrompt = false }
        reconcile()
    }
}

struct ShareView: UIViewControllerRepresentable {
    var items: [Any]
    var completed: () -> Void = {}
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.view.accessibilityIdentifier = "share.activityPanel"
        controller.completionWithItemsHandler = { _, _, _, _ in completed() }
        return controller
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
