import SwiftUI
import PhotosUI

private enum RootSheet: String, Identifiable {
    case unlock, preview
    var id: String { rawValue }
}

/// The window: the explorer (with Settings pushed over it) or the browser. Each has a button in
/// the top-left corner that switches to the other, so no sidebar is needed. Recently Deleted and
/// Settings are tiles below the files and folders in each library root.
struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @State private var sheet: RootSheet?
    @State private var shownSheet: RootSheet?
    @State private var generation: UUID?
    var body: some View {
        presented
            .alert("File Manager", isPresented: noticeShown) {
                Button("OK", role: .cancel) { model.notice = nil }
            } message: { Text(model.notice ?? "") }
            .modifier(ExplorerDialogs())
            .overlay(alignment: .bottom) { FeedbackOverlay() }
            // Owned here, above every screen, so a rebuilt explorer cannot drop the result.
            .photosPicker(isPresented: $model.importingPhotos, selection: $model.pickedPhotos, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
            .sheet(item: $model.segmentCandidate) { entry in PreviewSegmentPicker(entry: entry) }
            .sheet(isPresented: $model.paletteShown) { CommandPalette() }
    }
    @ViewBuilder private var content: some View {
        if model.destination == .browser {
            NavigationStack { browser }
        } else {
            NavigationStack {
                ExplorerView()
                    .navigationDestination(isPresented: $model.settingsShown) { SettingsView() }
            }
        }
    }
    @ViewBuilder private var browser: some View {
        if model.opened == nil {
            let lockAction: (() -> Void)? = model.inVault ? { model.lock() } : nil
            BrowserView(model: model.activeBrowser, showFiles: { model.show(.files) }, lock: lockAction)
                .id(model.inVault)
        } else { Design.canvas }
    }
    private var presented: some View {
        content
            .fullScreenCover(item: $sheet, onDismiss: sheetDismissed) { route in
                Group {
                    switch route { case .unlock: VaultAccessView(); case .preview: PreviewHost() }
                }
                .modifier(StatusBarClearance())
            }
            .onAppear { generation = model.presentationID; reconcileSheet() }
            .onChange(of: model.unlockPrompt) { _, _ in reconcileSheet() }
            .onChange(of: model.opened?.id) { _, _ in reconcileSheet() }
    }
    private var noticeShown: Binding<Bool> {
        Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })
    }
    private var desiredSheet: RootSheet? { model.unlockPrompt ? .unlock : (model.opened == nil ? nil : .preview) }
    private func reconcileSheet() {
        guard generation == model.presentationID else { return }
        if let shownSheet {
            if shownSheet != desiredSheet { sheet = nil }
            // Even after the binding clears, wait for UIKit's real dismissal callback.
            return
        }
        shownSheet = desiredSheet; sheet = desiredSheet
    }
    private func sheetDismissed() {
        guard generation == model.presentationID else { return }
        let dismissed = shownSheet; shownSheet = nil; sheet = nil
        if dismissed == .unlock, model.unlockPrompt { model.unlockPrompt = false }
        if dismissed == .preview, desiredSheet == .preview { model.closePreview() }
        reconcileSheet()
    }
}

// MARK: Hosts

private struct PreviewHost: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        if let file = model.opened { FilePreview(file: file).id(file.id) }
        else { ProgressView() }
    }
}

struct ShareView: UIViewControllerRepresentable {
    var items: [Any]
    var completed: () -> Void = {}
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in completed() }
        return controller
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
