import SwiftUI
import UIKit
import FileManagerCore

/// Shared stage geometry for two-finger lift from a folder or an album.
@MainActor enum LibraryMediaSpread {
    static func frame(_ gesture: UIPinchGestureRecognizer, tileWidth: CGFloat, id: UUID, model: AppModel) -> (points: CGRect, place: StageRect)? {
        guard let space: UIView = StageTouchSpace.space(of: gesture.view) ?? gesture.view?.window, space.bounds.width > 0, space.bounds.height > 0 else { return nil }
        let insets = space.safeAreaInsets
        let safe = StageRect(x: insets.left, y: insets.top, width: max(1, space.bounds.width - insets.left - insets.right), height: max(1, space.bounds.height - insets.top - insets.bottom))
        let aspect = model.stage.aspects[id] ?? 16.0 / 9
        let width = Double(tileWidth) * Double(gesture.scale)
        let sized = StageLayout.floating(StageRect(x: 0, y: 0, width: width, height: width / aspect), aspect: aspect, area: safe, minimum: 140)
        let center = gesture.location(in: space)
        let placed = StageSnap.keepVisible(StageRect(x: Double(center.x) - sized.width / 2, y: Double(center.y) - sized.height / 2, width: sized.width, height: sized.height),
                                           safe, keep: StageLayout.visible)
        return (placed.cgRect, placed.normalized(in: safe))
    }
}

/// Installed on the actual album card, not a hit-testing overlay. SwiftUI lets
/// the scroll view scroll normally; the two-touch recognizer tracks the same
/// stage coordinates and release/collapse semantics as the folder collection.
struct AlbumPictureSpread: ViewModifier {
    let entry: ExplorerEntry?
    let tileSide: Double
    let model: AppModel
    @ViewBuilder func body(content: Content) -> some View {
        if let entry {
            content.gesture(AlbumSpreadPinch(entry: entry, tileSide: tileSide, model: model))
        } else { content }
    }
}
@MainActor private struct AlbumSpreadPinch: UIGestureRecognizerRepresentable {
    let entry: ExplorerEntry, tileSide: Double, model: AppModel
    @MainActor final class Driver: NSObject, UIGestureRecognizerDelegate {
        var id: UUID?
        var closing = false
        var scope: FileInteractionSession?
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
    func makeCoordinator(converter: CoordinateSpaceConverter) -> Driver { Driver() }
    func makeUIGestureRecognizer(context: Context) -> UIPinchGestureRecognizer {
        let recognizer = UIPinchGestureRecognizer()
        recognizer.delegate = context.coordinator
        return recognizer
    }
    func handleUIGestureRecognizerAction(_ gesture: UIPinchGestureRecognizer, context: Context) {
        let driver = context.coordinator
        switch gesture.state {
        case .began:
            driver.scope = model.fileInteractionSession; driver.closing = false
        case .changed:
            guard driver.scope == model.fileInteractionSession, model.albumBrowserVisible else { return }
            let starting = driver.id == nil
            guard !starting || gesture.scale > 1.18 else { return }
            let id = driver.id ?? UUID()
            guard let frame = LibraryMediaSpread.frame(gesture, tileWidth: CGFloat(tileSide), id: id, model: model) else { return }
            driver.id = id
            let closing = gesture.scale < 1
            if starting || driver.closing != closing { UIImpactFeedbackGenerator(style: closing ? .medium : .light).impactOccurred() }
            driver.closing = closing
            model.stage.spread(id, frame: frame.points, place: frame.place, closing: closing)
            if starting { model.openLoopingPicture(entry, id: id) }
        case .ended, .cancelled, .failed:
            guard let id = driver.id else { return }
            let close = gesture.state == .ended && gesture.scale < 1
            model.stage.endSpread(id, close: close); driver.id = nil; driver.scope = nil
            if !close && model.albumBrowserModal { if let album = entry.presentationAlbumID { model.navigateToAlbum(album) }; model.showAlbumBehindPlayer() }
        default: break
        }
    }
}
