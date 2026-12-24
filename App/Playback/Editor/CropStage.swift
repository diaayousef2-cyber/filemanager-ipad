import SwiftUI
import UIKit
import FileManagerCore

/// Shapes offered for a crop.
enum CropShape: String, CaseIterable {
    case free, original, square, wide, tall, classic, portrait
    var title: String { switch self { case .free: "Free"; case .original: "Original"; case .square: "1:1"; case .wide: "16:9"; case .tall: "9:16"; case .classic: "4:3"; case .portrait: "3:4" } }
    /// Width ÷ height of the result; nil: whatever the finger makes it.
    func aspect(of picture: Double) -> Double? {
        switch self { case .free: nil; case .original: picture; case .square: 1; case .wide: 16.0 / 9; case .tall: 9.0 / 16; case .classic: 4.0 / 3; case .portrait: 3.0 / 4 }
    }
}

/// The crop drawn on the whole picture: drag it to move, a corner or an edge to resize, two fingers to do
/// both. The sheet around it stays still.
struct CropStage: View {
    @Binding var crop: CropFrame
    /// Width ÷ height of the picture, turned as it is.
    let aspect: Double
    let shape: CropShape
    @State private var start: CropFrame?
    @State private var handle: CropFrame.Handle?
    private var ratio: Double? { shape.aspect(of: aspect).map { $0 / max(0.01, aspect) } }

    var body: some View {
        GeometryReader { geometry in
            let picture = StageSnap.fitted(StageRect(x: 0, y: 0, width: Double(geometry.size.width), height: Double(geometry.size.height)), aspect: aspect).cgRect
            let frame = CGRect(x: picture.minX + crop.x * picture.width, y: picture.minY + crop.y * picture.height, width: crop.width * picture.width, height: crop.height * picture.height)
            ZStack(alignment: .topLeading) {
                CropShade(hole: frame).fill(.black.opacity(start == nil ? 0.6 : 0.4), style: FillStyle(eoFill: true)).frame(width: geometry.size.width, height: geometry.size.height)
                CropLines(frame: frame, grid: start != nil)
                CropSurface(one: { one($0, $1, $2, picture) }, two: { phase, scale, travel, _ in two(phase, scale, travel, picture) })
            }
        }
        .motion(Design.Motion.quick, value: start == nil)
        .ownsTouches()
        .accessibilityElement().accessibilityLabel("Crop")
        .accessibilityValue("\(Format.percent(crop.width)) wide, \(Format.percent(crop.height)) high")
        .accessibilityAdjustableAction { crop = crop.pinched(by: $0 == .increment ? 1.1 : 1 / 1.1, dx: 0, dy: 0, shape: ratio) }
        .accessibilityIdentifier("editor.crop")
    }

    private func one(_ phase: UIGestureRecognizer.State, _ point: CGPoint, _ travel: CGSize, _ picture: CGRect) {
        switch phase {
        case .began: start = crop; handle = grabbed(point, picture); Haptics.lift(); one(.changed, point, travel, picture)
        case .changed:
            guard let start, picture.width > 1, picture.height > 1 else { return }
            let dx = Double(travel.width / picture.width), dy = Double(travel.height / picture.height)
            crop = handle.map { start.resized($0, dx: dx, dy: dy, shape: ratio) } ?? start.moved(dx: dx, dy: dy)
        default: start = nil; handle = nil
        }
    }
    private func two(_ phase: UIGestureRecognizer.State, _ scale: CGFloat, _ travel: CGSize, _ picture: CGRect) {
        switch phase {
        case .began: start = crop; handle = nil
        case .changed:
            guard let start, picture.width > 1, picture.height > 1 else { return }
            crop = start.pinched(by: Double(scale), dx: Double(travel.width / picture.width), dy: Double(travel.height / picture.height), shape: ratio)
        default: start = nil
        }
    }

    /// The corner or edge within a finger's reach, corners first; nil moves the whole frame.
    private func grabbed(_ point: CGPoint, _ picture: CGRect) -> CropFrame.Handle? {
        let left = picture.minX + crop.x * picture.width, right = picture.minX + crop.maxX * picture.width
        let top = picture.minY + crop.y * picture.height, bottom = picture.minY + crop.maxY * picture.height
        // In a small frame the middle must stay reachable for moving it.
        let reachX = min(30, (right - left) / 3), reachY = min(30, (bottom - top) / 3)
        func near(_ handle: CropFrame.Handle) -> Bool {
            let x = handle.x < 0 ? left : right, y = handle.y < 0 ? top : bottom
            func edge(_ value: CGFloat, _ line: CGFloat, _ inward: CGFloat, _ reach: CGFloat) -> Bool { let inside = (line - value) * inward; return inside < reach && inside > -30 }
            let alongX = point.x > left - 30 && point.x < right + 30, alongY = point.y > top - 30 && point.y < bottom + 30
            return (handle.x == 0 ? alongX : edge(point.x, x, handle.x, reachX)) && (handle.y == 0 ? alongY : edge(point.y, y, handle.y, reachY))
        }
        return [.topLeading, .topTrailing, .bottomLeading, .bottomTrailing, .top, .bottom, .leading, .trailing].first(where: near)
    }
}

/// Everything but the hole.
struct CropShade: Shape {
    let hole: CGRect
    func path(in rect: CGRect) -> Path { var path = Path(rect); path.addRect(hole); return path }
}

/// The frame, its corners, and thirds while a finger holds it.
private struct CropLines: View {
    let frame: CGRect
    let grid: Bool
    var body: some View {
        ZStack {
            Rectangle().strokeBorder(.white.opacity(0.9), lineWidth: 1)
            Path { path in
                for part in [1.0 / 3, 2.0 / 3] {
                    path.move(to: CGPoint(x: frame.width * part, y: 0)); path.addLine(to: CGPoint(x: frame.width * part, y: frame.height))
                    path.move(to: CGPoint(x: 0, y: frame.height * part)); path.addLine(to: CGPoint(x: frame.width, y: frame.height * part))
                }
            }
            .stroke(.white.opacity(0.45), lineWidth: 0.5).opacity(grid ? 1 : 0)
            Path { path in
                let arm = min(22, frame.width / 3, frame.height / 3)
                for (x, y, dx, dy) in [(0.0, 0.0, 1.0, 1.0), (frame.width, 0, -1, 1), (0, frame.height, 1, -1), (frame.width, frame.height, -1, -1)] as [(CGFloat, CGFloat, CGFloat, CGFloat)] {
                    path.move(to: CGPoint(x: x + arm * dx, y: y)); path.addLine(to: CGPoint(x: x, y: y)); path.addLine(to: CGPoint(x: x, y: y + arm * dy))
                }
            }
            .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
        }
        .frame(width: max(1, frame.width), height: max(1, frame.height))
        .offset(x: frame.minX, y: frame.minY)
        .allowsHitTesting(false)
    }
}

/// One finger and two, told apart at once (SwiftUI's drag would follow either). `two` also gets the point between
/// the fingers where they went down.
struct CropSurface: UIViewRepresentable {
    let one: (UIGestureRecognizer.State, CGPoint, CGSize) -> Void
    let two: (UIGestureRecognizer.State, CGFloat, CGSize, CGPoint) -> Void
    var tap: (() -> Void)?
    /// Two taps with two fingers.
    var reset: (() -> Void)?
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.backgroundColor = .clear; view.isMultipleTouchEnabled = true
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:))); pan.maximumNumberOfTouches = 1
        let pair = TwoFingerGesture(target: context.coordinator, action: #selector(Coordinator.pair(_:)))
        pan.delegate = context.coordinator; pair.delegate = context.coordinator
        context.coordinator.panRecognizer = pan
        view.addGestureRecognizer(pan); view.addGestureRecognizer(pair)
        if tap != nil { view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:)))) }
        if reset != nil {
            let twice = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.reset(_:)))
            twice.numberOfTapsRequired = 2; twice.numberOfTouchesRequired = 2; view.addGestureRecognizer(twice)
        }
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { context.coordinator.parent = self }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: CropSurface
        weak var panRecognizer: UIPanGestureRecognizer?
        private var active = false
        init(_ parent: CropSurface) { self.parent = parent }
        @objc func pan(_ sender: UIPanGestureRecognizer) {
            guard let view = sender.view else { return }
            let point = sender.location(in: view), travel = sender.translation(in: view), size = CGSize(width: travel.x, height: travel.y)
            switch sender.state {
            // Where the finger went down decides what it holds.
            case .began: active = true; parent.one(.began, CGPoint(x: point.x - travel.x, y: point.y - travel.y), size)
            case .changed: if active { parent.one(.changed, point, size) }
            default: if active { active = false; parent.one(.ended, point, size) }
            }
        }
        @objc func pair(_ sender: TwoFingerGesture) {
            // Two fingers take over from one.
            if sender.state == .began, let pan = panRecognizer { active = false; pan.isEnabled = false; pan.isEnabled = true }
            parent.two(sender.state, sender.scale, sender.translation, sender.start)
        }
        @objc func tap(_ sender: UITapGestureRecognizer) { parent.tap?() }
        @objc func reset(_ sender: UITapGestureRecognizer) { parent.reset?() }
        func gestureRecognizer(_ first: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith second: UIGestureRecognizer) -> Bool {
            (first is TwoFingerGesture && second === panRecognizer) || (first === panRecognizer && second is TwoFingerGesture)
        }
    }
}
