import UIKit

/// Moves rows from where they were to where they are after the list was laid out anew: sorting, grouping, other
/// sizes. The list changes at once; only what is on screen plays the way there, so it costs the same for ten rows
/// and for a hundred thousand. The animations sit on top of the layout (additive) and can be interrupted anywhere:
/// the next movement begins where the eye sees the row and takes the place of the one before.
@MainActor struct ListMotion {
    private struct Place { let frame: CGRect; let picture: UIView? }
    private var places: [String: Place] = [:]
    private var leaving: [(UIView, CGRect)] = []
    private var heads: [(view: ExplorerSupplement, section: Int?, centre: CGPoint)] = []
    private weak var view: UICollectionView?
    /// The rows become icons: their small pictures are not carried over, the new tiles grow out of them.
    private let grows: Bool

    /// Notes where the visible rows are now, in the middle of a movement too.
    /// - Parameters:
    ///   - stays: whether a row is still there afterwards. The others fade out where they stand.
    ///   - picture: part of a cell to carry over when its whole look changes (icons to list and back).
    ///   - heads: titles that keep their size and move along.
    init(_ view: UICollectionView, id: (IndexPath) -> String?, stays: (String) -> Bool, picture: ((UICollectionViewCell) -> CGRect)? = nil, grows: Bool = false, heads: [ExplorerSupplement] = []) {
        self.view = view; self.grows = grows
        guard !Design.Motion.reduced, view.window != nil else { return }
        let offset = view.contentOffset
        for path in view.indexPathsForVisibleItems {
            guard let cell = view.cellForItem(at: path), let id = id(path) else { continue }
            let frame = Self.seen(cell).offsetBy(dx: -offset.x, dy: -offset.y), kept = stays(id)
            if kept {
                let part = picture.map { $0(cell) }
                // Only a large picture is carried to a small place. A small one would be stretched and look blurred.
                let still = grows ? nil : part.flatMap { cell.resizableSnapshotView(from: $0, afterScreenUpdates: false, withCapInsets: .zero) }
                places[id] = Place(frame: part.map { $0.offsetBy(dx: frame.minX, dy: frame.minY) } ?? frame, picture: still)
            }
            if !kept || grows, leaving.count < 24, let still = cell.snapshotView(afterScreenUpdates: false) { leaving.append((still, frame)) }
        }
        self.heads = heads.filter { $0.window != nil }.map { head in
            let layer = head.layer.presentation() ?? head.layer
            return (head, head.section, CGPoint(x: layer.frame.midX - offset.x, y: layer.frame.midY - offset.y))
        }
    }
    /// Where a cell is seen: its own place and size, and what a movement still adds to both.
    private static func seen(_ cell: UICollectionViewCell) -> CGRect {
        let frame = (cell.layer.presentation() ?? cell.layer).frame
        let grown = cell.contentView.layer.animation(forKey: sizeKey) == nil ? 1 : cell.contentView.layer.presentation()?.affineTransform().a ?? 1
        return grown == 1 || !(0.02...50).contains(grown) ? frame : frame.insetBy(dx: frame.width * (1 - grown) / 2, dy: frame.height * (1 - grown) / 2)
    }

    /// Plays from the noted places to the present ones. Call it once the list is laid out.
    func play(_ curve: Design.Motion.Curve = .move, id: (IndexPath) -> String?, picture: ((UICollectionViewCell) -> CGRect)? = nil) {
        guard let view else { return }
        guard !Design.Motion.reduced else { Self.fade(view.layer); return }
        guard !places.isEmpty || !leaving.isEmpty else { return }
        let offset = view.contentOffset
        for path in view.indexPathsForVisibleItems {
            guard let cell = view.cellForItem(at: path), let id = id(path) else { continue }
            // Its place was noted with the rest of an earlier movement in it: that one is over now.
            Self.stop(cell)
            let frame = cell.frame.offsetBy(dx: -offset.x, dy: -offset.y)
            guard let old = places[id] else { Self.appear(cell.layer, scale: 1); continue }
            guard let picture else { Self.move(cell, from: old.frame, to: frame, curve); continue }
            let part = picture(cell)
            if let still = old.picture {
                // The picture travels; the rest of the new look fades in around it.
                let target = part.offsetBy(dx: cell.frame.minX, dy: cell.frame.minY)
                still.frame = old.frame.offsetBy(dx: offset.x, dy: offset.y)
                view.addSubview(still)
                Self.appear(cell.layer, scale: 1, after: 0.12)
                Design.Motion.animate(curve) { still.frame = target } then: { _ in UIView.animate(withDuration: 0.12) { still.alpha = 0 } completion: { _ in still.removeFromSuperview() } }
            } else if grows, part.width > 1 {
                // The new tile, drawn at its own size and only shown smaller, grows until its picture is in place.
                let scale = old.frame.width / part.width
                let centre = CGPoint(x: old.frame.midX + (cell.bounds.midX - part.midX) * scale, y: old.frame.midY + (cell.bounds.midY - part.midY) * scale)
                Self.appear(cell.layer, scale: 1)
                Self.move(cell, from: CGRect(x: centre.x - frame.width * scale / 2, y: centre.y - frame.height * scale / 2, width: frame.width * scale, height: frame.height * scale), to: frame, curve)
            }
        }
        for head in heads where head.view.window != nil && head.view.section == head.section {
            head.view.layer.removeAnimation(forKey: Self.placeKey)
            Self.glide(head.view.layer, by: CGPoint(x: head.centre.x + offset.x - head.view.frame.midX, y: head.centre.y + offset.y - head.view.frame.midY), curve)
        }
        for (still, frame) in leaving {
            still.frame = frame.offsetBy(dx: offset.x, dy: offset.y)
            still.isUserInteractionEnabled = false
            if let back = view.backgroundView { view.insertSubview(still, aboveSubview: back) } else { view.insertSubview(still, at: 0) }
            Design.Motion.fadeViews { still.alpha = 0; if !grows { still.transform = CGAffineTransform(scaleX: 0.9, y: 0.9) } } then: { _ in still.removeFromSuperview() }
        }
    }

    // MARK: Layers

    private static let placeKey = "list.place", sizeKey = "list.size"
    static func spring(_ key: String, _ curve: Design.Motion.Curve) -> CASpringAnimation {
        let spring = CASpringAnimation(perceptualDuration: curve.duration, bounce: curve.bounce)
        spring.keyPath = key
        spring.duration = spring.settlingDuration
        return spring
    }
    private static func stop(_ cell: UICollectionViewCell) {
        cell.layer.removeAnimation(forKey: placeKey); cell.contentView.layer.removeAnimation(forKey: sizeKey)
    }
    /// From one frame to another. The layer keeps its real place, so nothing that lays it out meanwhile disturbs this.
    /// The size is played on the content, the place on the cell: neither knows of the other, nor of the cell's own transform.
    private static func move(_ cell: UICollectionViewCell, from old: CGRect, to new: CGRect, _ curve: Design.Motion.Curve) {
        guard old.width > 1, new.width > 1, old != new else { return }
        glide(cell.layer, by: CGPoint(x: old.midX - new.midX, y: old.midY - new.midY), curve)
        guard abs(old.width - new.width) > 0.5 || abs(old.height - new.height) > 0.5 else { return }
        let size = spring("transform", curve)
        size.isAdditive = true
        // One scale for both directions: text and pictures keep their shape.
        let scale = old.width / new.width
        size.fromValue = CATransform3DMakeScale(scale, scale, 1); size.toValue = CATransform3DIdentity
        cell.contentView.layer.add(size, forKey: sizeKey)
    }
    private static func glide(_ layer: CALayer, by way: CGPoint, _ curve: Design.Motion.Curve) {
        guard abs(way.x) > 0.25 || abs(way.y) > 0.25 else { return }
        let glide = spring("position", curve)
        glide.isAdditive = true
        glide.fromValue = way; glide.toValue = CGPoint.zero
        layer.add(glide, forKey: placeKey)
    }
    static func appear(_ layer: CALayer, scale: CGFloat = 0.9, after delay: Double = 0) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0; fade.toValue = 1; fade.duration = Design.Motion.fadeDuration * 1.4
        fade.beginTime = delay > 0 ? CACurrentMediaTime() + delay : 0; fade.fillMode = .backwards
        layer.add(fade, forKey: "appear")
        guard scale != 1 else { return }
        let grow = spring("transform", .move)
        grow.isAdditive = true
        grow.fromValue = CATransform3DMakeScale(scale, scale, 1); grow.toValue = CATransform3DIdentity
        layer.add(grow, forKey: nil)
    }
    private static func fade(_ layer: CALayer) {
        let fade = CATransition()
        fade.type = .fade; fade.duration = Design.Motion.fadeDuration
        layer.add(fade, forKey: "fade")
    }
}

/// From one place to another: a folder grows out of its picture, and shrinks back into it.
/// The picture of the place before (`cover`) lies over the list until the new rows are in it.
@MainActor final class PlaceMotion {
    private weak var container: UIView?
    private weak var list: UIView?
    private var cover: UIView?
    private var patience: Task<Void, Never>?

    init(container: UIView, list: UIView) { self.container = container; self.list = list }
    var covering: Bool { cover != nil }

    /// Shows how the place before looked until `arrive`, but not for longer than a wait stays unnoticed.
    func hold(_ still: UIView) {
        finish()
        guard let container, let list else { return }
        reset(still)
        still.frame = container.bounds
        container.insertSubview(still, aboveSubview: list)
        cover = still
        patience = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
            self?.dissolve()
        }
    }
    /// The new rows are in the list.
    /// - Parameters:
    ///   - rect: the picture of the folder that was opened, or that the list came back from, in the container.
    func arrive(deeper: Bool, rect: CGRect?) {
        patience?.cancel(); patience = nil
        guard let container, let list, let still = cover else { return }
        guard !Design.Motion.reduced else { dissolve(); return }
        let bounds = container.bounds
        let source = rect ?? bounds.insetBy(dx: bounds.width * (deeper ? 0.04 : -0.03), dy: bounds.height * (deeper ? 0.04 : -0.03))
        let scale = max(0.12, source.width / max(1, bounds.width))
        let small = CGAffineTransform(translationX: source.midX - bounds.midX, y: source.midY - bounds.midY).scaledBy(x: scale, y: scale)
        if deeper {
            container.insertSubview(still, belowSubview: list)
            // Only drawn smaller, never laid out smaller: its safe area and rows stay as they are.
            let grow = ListMotion.spring("transform", .zoom)
            grow.fromValue = CATransform3DMakeAffineTransform(small); grow.toValue = CATransform3DIdentity
            list.layer.add(grow, forKey: "place")
            let round = ListMotion.spring("cornerRadius", .zoom)
            round.fromValue = Design.Radius.tile / scale; round.toValue = 0
            list.layer.add(round, forKey: "place.round")
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = rect == nil ? 0 : 0.3; fade.toValue = 1; fade.duration = Design.Motion.fadeDuration
            list.layer.add(fade, forKey: "place.fade")
            Design.Motion.animate(.zoom) { still.transform = CGAffineTransform(scaleX: 1.04, y: 1.04); still.alpha = 0.5 } then: { [weak self] _ in self?.retire(still) }
        } else {
            still.layer.cornerRadius = 0; still.clipsToBounds = true
            Design.Motion.animate(.zoom) { still.transform = small; still.layer.cornerRadius = Design.Radius.tile / scale }
            // It is gone just before it lands, so the folder itself shows.
            UIView.animate(withDuration: rect == nil ? Design.Motion.fadeDuration : 0.3, delay: rect == nil ? 0 : 0.06, options: [.curveEaseIn]) { still.alpha = 0 } completion: { [weak self] _ in self?.retire(still) }
        }
    }
    private func dissolve() {
        patience?.cancel(); patience = nil
        guard let still = cover else { return }
        Design.Motion.fadeViews { still.alpha = 0 } then: { [weak self] _ in self?.retire(still) }
    }
    private func retire(_ still: UIView) {
        guard still === cover else { return }
        cover = nil; reset(still)
    }
    /// Ends at once: another place, a lock, or a finger that starts to swipe.
    func finish() {
        patience?.cancel(); patience = nil
        for key in ["place", "place.round", "place.fade"] { list?.layer.removeAnimation(forKey: key) }
        guard let still = cover else { return }
        cover = nil
        still.layer.removeAllAnimations(); reset(still)
    }
    private func reset(_ still: UIView) {
        still.removeFromSuperview()
        still.transform = .identity; still.alpha = 1; still.layer.cornerRadius = 0
    }
}
