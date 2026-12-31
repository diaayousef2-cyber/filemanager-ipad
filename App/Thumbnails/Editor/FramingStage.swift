import SwiftUI
import UIKit
import FileManagerCore

/// A picture under a square window that shows what a thumbnail will show. One finger moves the picture, two move
/// and size it, and it is held gently in the middle, each way for itself (`CenterSnap`). `picture` fills the whole
/// frame of the picture, whatever part of it the window shows. The sheet around it stays still.
struct FramingStage<Picture: View>: View {
    /// Width ÷ height of the picture.
    let aspect: Double
    @Binding var placement: CropPlacement
    let matte: ThumbnailCrop.Matte
    /// Colors beside a picture that does not fill the window.
    let edges: ThumbnailEdges?
    var tap: () -> Void = {}
    @ViewBuilder let picture: Picture
    private struct Hold { let start: CropPlacement; var x: CenterSnap, y: CenterSnap }
    @State private var hold: Hold?

    var body: some View {
        GeometryReader { geometry in
            let side = max(40, (min(geometry.size.width, geometry.size.height) * 0.9).rounded())
            let box = CGRect(x: ((geometry.size.width - side) / 2).rounded(), y: ((geometry.size.height - side) / 2).rounded(), width: side, height: side)
            let size = CropPlacement.size(aspect: aspect, zoom: 1), zoom = placement.zoom
            let media = CGRect(x: box.midX + placement.offsetX * side - size.width * zoom * side / 2, y: box.midY + placement.offsetY * side - size.height * zoom * side / 2,
                               width: size.width * zoom * side, height: size.height * zoom * side)
            ZStack(alignment: .topLeading) {
                Color.black
                if zoom < 1, matte == .adaptive, let edges { bands(edges, media, box) }
                // Drawn once at its usual size and scaled: a player never has to draw twelve times as large.
                picture.frame(width: size.width * side, height: size.height * side).scaleEffect(zoom).position(x: media.midX, y: media.midY)
                CropShade(hole: box).fill(.black.opacity(hold == nil ? 0.62 : 0.45), style: FillStyle(eoFill: true))
                window(box)
            }
            // The source picture deliberately extends beyond the crop stage. Clipping its
            // pixels does not clip a combined accessibility frame or a sibling's hit area.
            // Give the actual gesture surface the same bounds as the painted viewport.
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .overlay {
                CropSurface(one: { phase, _, travel in moved(phase, travel, 1, nil, box) },
                            two: { phase, scale, travel, point in moved(phase, travel, scale, point, box) },
                            tap: tap, reset: { Design.Motion.run { placement = CropPlacement() } })
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore).accessibilityLabel("Thumbnail preview")
                    .accessibilityValue(Format.percent(placement.zoom))
                    .accessibilityHint("One finger moves the picture, two fingers zoom.")
                    .accessibilityAdjustableAction { direction in
                        var next = placement; next.zoom *= direction == .increment ? 1.1 : 1 / 1.1
                        placement = next.clamped(aspect: aspect)
                    }
                    .accessibilityIdentifier("thumbnail.preview")
            }
        }
        .clipShape(.rounded(Design.Radius.tile))
        .motion(Design.Motion.quick, value: hold == nil)
        .ownsTouches()
    }

    private func bands(_ edges: ThumbnailEdges, _ media: CGRect, _ box: CGRect) -> some View {
        let (first, last) = ThumbnailEdges.bands(media: media, canvas: box, horizontal: aspect >= 1)
        return ZStack(alignment: .topLeading) { band(edges.first, first); band(edges.last, last) }
    }
    private func band(_ image: CGImage, _ rect: CGRect) -> some View {
        Image(decorative: image, scale: 1).resizable().interpolation(.high).frame(width: max(0, rect.width), height: max(0, rect.height)).position(x: rect.midX, y: rect.midY)
    }
    /// The window's edge, thirds while a finger holds the picture, and a line through the middle where it is held.
    private func window(_ box: CGRect) -> some View {
        ZStack {
            Rectangle().strokeBorder(.white.opacity(0.9), lineWidth: 1.5)
            Path { path in
                for part in [box.width / 3, box.width * 2 / 3] {
                    path.move(to: CGPoint(x: part, y: 0)); path.addLine(to: CGPoint(x: part, y: box.height))
                    path.move(to: CGPoint(x: 0, y: part)); path.addLine(to: CGPoint(x: box.width, y: part))
                }
            }
            .stroke(.white.opacity(0.4), lineWidth: 0.5).opacity(hold == nil ? 0 : 1)
            Rectangle().fill(Design.accent).frame(width: 1.5).opacity(hold?.x.held == true ? 1 : 0)
            Rectangle().fill(Design.accent).frame(height: 1.5).opacity(hold?.y.held == true ? 1 : 0)
        }
        .frame(width: box.width, height: box.height).position(x: box.midX, y: box.midY)
        .allowsHitTesting(false)
    }

    /// - Parameter point: between two fingers, where they went down; the picture grows from there.
    private func moved(_ phase: UIGestureRecognizer.State, _ travel: CGSize, _ scale: CGFloat, _ point: CGPoint?, _ box: CGRect) {
        let side = box.width
        switch phase {
        case .began:
            hold = Hold(start: placement, x: CenterSnap(at: placement.offsetX * side), y: CenterSnap(at: placement.offsetY * side))
            moved(.changed, travel, scale, point, box)
        case .changed:
            guard var now = hold else { return }
            let start = now.start, zoom = min(CropPlacement.maximumZoom, max(CropPlacement.minimumZoom(aspect: aspect), start.zoom * scale)), ratio = zoom / start.zoom
            let fromX = point.map { ($0.x - box.midX) / side } ?? 0, fromY = point.map { ($0.y - box.midY) / side } ?? 0
            let size = CropPlacement.size(aspect: aspect, zoom: zoom), time = CACurrentMediaTime(), before = (now.x.held, now.y.held)
            let x = now.x.moved(to: ((start.offsetX - fromX) * ratio + fromX) * side + travel.width, at: time, limit: abs(size.width - 1) / 2 * side)
            let y = now.y.moved(to: ((start.offsetY - fromY) * ratio + fromY) * side + travel.height, at: time, limit: abs(size.height - 1) / 2 * side)
            if (now.x.held && !before.0) || (now.y.held && !before.1) { Haptics.tap() }
            hold = now
            let next = CropPlacement(zoom: zoom, offsetX: x / side, offsetY: y / side).clamped(aspect: aspect)
            if next != placement { placement = next }
        default: hold = nil
        }
    }
}
