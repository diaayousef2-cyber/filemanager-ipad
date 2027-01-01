import SwiftUI
import UIKit
import FileManagerCore

/// What is dragged turns red wherever letting go would only bring it back. There is one drag of rows at a time in the
/// app, so this exists once. Whoever holds the finger says so with `hover`. For everything that takes no drops at all
/// (buttons, empty room) the windows themselves answer, below every real target, for as long as the drag lasts; and where
/// nobody says anything, as over the system's own bars, it is refused as well.
///
/// The system draws what hangs at the finger. The way to change it meanwhile is another `previewProvider`: it asks for
/// that as the finger moves on, and blends the two.
@MainActor final class DragRefuser: NSObject, UIDropInteractionDelegate {
    static let shared = DragRefuser()

    /// One dragged thing as it looks, and how it looks in red.
    struct Look {
        let item: UIDragItem
        let picture: @MainActor (_ red: Bool) -> UIDragPreview
        fileprivate let usual: (() -> UIDragPreview?)?
        init(_ item: UIDragItem, picture: @escaping @MainActor (_ red: Bool) -> UIDragPreview) { self.item = item; self.picture = picture; usual = item.previewProvider }
    }
    private var looks: [Look] = [], running = false
    private var hooks: [(window: UIWindow, interaction: UIDropInteraction)] = []
    private weak var holder: AnyObject?
    private var unheld: Task<Void, Never>?
    private(set) var refusing = false

    func begin(_ looks: [Look]) {
        end()
        self.looks = looks; running = true
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows where !window.isHidden {
                let interaction = UIDropInteraction(delegate: self)
                window.addInteraction(interaction); hooks.append((window, interaction))
            }
        }
    }
    /// Another row joined the drag.
    func add(_ look: Look) {
        guard running else { return }
        looks.append(look)
        if refusing { paint() }
    }
    func end() {
        unheld?.cancel(); unheld = nil
        for hook in hooks { hook.window.removeInteraction(hook.interaction) }
        hooks = []; running = false; refusing = false; holder = nil
        for look in looks { look.item.previewProvider = look.usual }
        looks = []
    }

    /// The finger is over `place`, which takes what is dragged or refuses it.
    func hover(_ place: AnyObject, refused: Bool) {
        guard running else { return }
        unheld?.cancel(); unheld = nil
        holder = place; turn(refused)
    }
    /// It left `place`. Another place may have taken over already, or does in a moment.
    func leave(_ place: AnyObject) {
        guard running, holder === place else { return }
        holder = nil
        unheld?.cancel()
        unheld = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            self?.turn(true)
        }
    }

    private func turn(_ refused: Bool) {
        guard running, refusing != refused else { return }
        refusing = refused
        if refused {
            Haptics.tap()
            UIAccessibility.post(notification: .announcement, argument: "Can’t be put here.")
        }
        paint()
    }
    /// Once red, the usual look is a picture as well: without one the system may keep the last it was given.
    private func paint() {
        let refusing = refusing
        for look in looks { let picture = look.picture; look.item.previewProvider = { picture(refusing) } }
    }

    // MARK: The windows

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool { running && session.localDragSession != nil }
    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        hover(interaction, refused: true)
        return UIDropProposal(operation: .cancel)
    }
    func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) { leave(interaction) }
    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) { leave(interaction) }
}

extension DragRefuser.Look {
    /// A tile or row as it looks now. Take it before its place shows empty.
    @MainActor init(_ item: UIDragItem, cell: UICollectionViewCell) {
        let bounds = cell.bounds, tile = cell as? ExplorerTileCell
        let radius = tile.map { $0.shown?.radius ?? Design.Radius.card } ?? Design.Radius.control
        let outline = UIBezierPath(roundedRect: bounds, cornerRadius: radius)
        let picture = UIGraphicsImageRenderer(size: bounds.size).image { _ in
            if tile == nil { Design.uiPanel.setFill(); outline.fill() }
            cell.contentView.drawHierarchy(in: cell.contentView.frame, afterScreenUpdates: false)
        }
        self.init(item) { refused in
            let red = UIColor(Design.danger)
            let image = UIGraphicsImageRenderer(size: bounds.size).image { _ in
                outline.addClip()
                picture.draw(in: bounds)
                // Only what is drawn turns red, not the empty room around a folder.
                guard refused else { return }
                red.withAlphaComponent(0.6).setFill()
                UIRectFillUsingBlendMode(bounds, .sourceAtop)
                red.setStroke()
                outline.lineWidth = 6; outline.stroke()
            }
            let parameters = UIDragPreviewParameters()
            parameters.backgroundColor = .clear; parameters.visiblePath = outline
            return UIDragPreview(view: UIImageView(image: image), parameters: parameters)
        }
    }
}

/// Lies over a name of the path, or another place that takes rows, only while rows are dragged, and answers for it. It is
/// UIKit's: a drop target of SwiftUI answers for the whole screen it is in, and the red of a refusal would have gaps.
struct RowCatcher: UIViewRepresentable {
    let model: AppModel
    let target: DropTarget?
    @Binding var targeted: Bool
    /// What a tap of another finger, or staying on it, does.
    var opens: (() -> Void)?
    func makeCoordinator() -> Handler { Handler() }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(), handler = context.coordinator
        view.isAccessibilityElement = false
        view.addInteraction(UIDropInteraction(delegate: handler))
        if opens != nil {
            view.addGestureRecognizer(UITapGestureRecognizer(target: handler, action: #selector(Handler.tapped)))
            view.addInteraction(UISpringLoadedInteraction { [weak handler] _, _ in handler?.tapped() })
        }
        handler.shown = self
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { context.coordinator.shown = self }

    @MainActor final class Handler: NSObject, UIDropInteractionDelegate {
        var shown: RowCatcher?
        @objc func tapped() { shown?.opens?() }
        private func light(_ on: Bool) {
            guard let shown, shown.targeted != on else { return }
            if on { Haptics.select() }
            shown.targeted = on
        }
        func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool { session.localDragSession != nil && shown?.model.activeExplorerDrag != nil }
        func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
            let effect = shown.flatMap { shown in shown.target.map { shown.model.dropEffect(on: $0) } } ?? .none
            light(effect != .none)
            DragRefuser.shared.hover(self, refused: effect == .none)
            switch effect {
            case .none, .arrange: return UIDropProposal(operation: .cancel)
            case .move: return UIDropProposal(operation: .move)
            case .copy: return UIDropProposal(operation: .copy)
            }
        }
        func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
            guard let shown, let target = shown.target else { return }
            _ = shown.model.dropDragged(Array(shown.model.dragging), into: target)
        }
        /// It shrinks into the place.
        func dropInteraction(_ interaction: UIDropInteraction, previewForDropping item: UIDragItem, withDefault preview: UITargetedDragPreview) -> UITargetedDragPreview? {
            guard let view = interaction.view, let window = view.window else { return preview }
            let centre = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: window)
            return preview.retargetedPreview(with: UIDragPreviewTarget(container: window, center: centre, transform: CGAffineTransform(scaleX: 0.1, y: 0.1)))
        }
        func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) { light(false); DragRefuser.shared.leave(self) }
        func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) { light(false); DragRefuser.shared.leave(self) }
    }
}
