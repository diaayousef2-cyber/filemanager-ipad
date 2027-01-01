import SwiftUI
import UIKit
import FileManagerCore

/// Shared stage geometry for two-finger lift from a tile.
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
