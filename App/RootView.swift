import PhotosUI
import SwiftUI

/// The window: the explorer (with Settings pushed over it) or the browser; a document over them;
/// the media stage over that (the full-screen player, floating and docked pictures, the shelf); and the
/// passcode screen over everything. The browser and lock buttons stand in windows of their own (Corners.swift).
struct RootView: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        let unlocking = model.unlockPrompt
        ZStack {
            StageHost(stage: model.stage, previewing: model.opened != nil || unlocking) { CurrentScreen() } preview: { OpenDocument() }
                .disabled(unlocking).accessibilityHidden(unlocking)
            // Part of the window rather than a cover of it: it opens and gives way without waiting for a presentation.
            if unlocking { VaultAccessView().screenChange(scale: 1.06).zIndex(1) }
        }
        .modifier(WindowPresentations())
        .overlay(alignment: .bottom) { Feedback() }
        .overlay { DebugTrailView() }
    }
}

/// Explorer or browser. They change in place, the one ahead coming closer.
private struct CurrentScreen: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        ZStack {
            if model.destination == .browser {
                NavigationStack {
                    BrowserView(model: model.activeBrowser, showFiles: { model.leaveBrowser() }).id(model.inVault)
                }
                // Pages make room for the keyboard themselves. The window's own room for it could stay after a change of apps with
                // the keyboard up, and left the lower half black.
                .ignoresSafeArea(.keyboard)
                .screenChange(scale: 1.04)
            } else {
                @Bindable var model = model
                NavigationStack {
                    ExplorerView().navigationDestination(isPresented: $model.settingsShown) { SettingsView() }
                }
                // Only fades: everything in the folder stands where it stood before the browser came.
                .transition(.opacity.combined(with: .letsGo).animation(Design.Motion.zoom))
            }
        }
        // The ground of the pages themselves: whatever shows between the two has the color of the one that comes.
        .background { PageBackground() }
        .environment(\.pageLight, model.destination == .browser ? nil : model.display.tint)
    }
}

/// A PDF, text, web page, archive or Office file, growing out of the item it was opened from.
private struct OpenDocument: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        ZStack {
            if let file = model.opened {
                let from = model.openedFrom
                FilePreview(file: file).id(file.id)
                    .screenChange(scale: from == nil ? 0.96 : 0.4, y: from == nil ? 80 : 0, anchor: from ?? .bottom)
            }
        }
    }
}

/// Running operations and the latest toast.
private struct Feedback: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        ToastHost(model.toasts, bottom: model.selecting ? 76 : 20) { OperationCapsule(center: model.operations) { model.operationsShown = true } }
    }
}

/// Sheets, covers and questions any part of the app may ask for. Owned here, above every screen, so a rebuilt
/// explorer cannot drop them.
private struct WindowPresentations: ViewModifier {
    @EnvironmentObject private var model: AppModel
    func body(content: Content) -> some View {
        @Bindable var model = model
        content
            .message("File Manager", $model.notice)
            .modifier(ExplorerDialogs())
            .photosPicker(isPresented: $model.importingPhotos, selection: $model.pickedPhotos, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
            .sheet(item: $model.thumbnailCandidate) { entry in
                if entry.folder { FolderThumbnailEditor(folder: entry) } else { ThumbnailEditor(entry: entry) }
            }
            .sheet(item: $model.descriptionCandidate) { entry in FileDescriptionEditor(entry: entry) }
            .sheet(isPresented: $model.paletteShown) { CommandPalette() }
            .sheet(isPresented: $model.pictureGroupsShown) { PictureGroupsPanel() }
            .sheet(item: $model.playlistCandidate) { request in AlbumPicker(adding: request.entries, model: model) }
            .sheet(item: $model.albumSheet) { sheet in AlbumPanel(sheet: sheet) }
    }
}
