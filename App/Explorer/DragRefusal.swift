import SwiftUI
import UIKit
import FileManagerCore

/// Letting go here would cancel the drag: over the top bar, or over a place that does not take what is dragged.
enum DragRefusal: Equatable { case bar, place }

extension AppModel {
    /// Only what really refuses calls this, from the same answer it gives UIKit.
    func refuseDrag(_ next: DragRefusal?) {
        guard dragRefusal != next else { return }
        if next != nil, dragRefusal == nil {
            Haptics.tap()
            UIAccessibility.post(notification: .announcement, argument: "Can’t be put here. Release to cancel.")
        }
        dragRefusal = next
    }
}

/// While rows are dragged: the top bar as a place that surely cancels, and the words and the red outline wherever
/// letting go would do so. `room` is what the docks leave to the app.
struct DragRefusalView: View {
    @EnvironmentObject private var model: AppModel
    /// Of it, only what Files have beside the browser.
    private var content: CGRect {
        guard let split = model.beside, model.bothShown else { return room }
        let width = split.width(of: .files, in: room.width - between)
        return CGRect(x: split.leading == .files ? room.minX : room.maxX - width, y: room.minY, width: width, height: room.height)
    }
    let room: CGRect
    /// The width of a picture between the two.
    let between: CGFloat
    let safe: CGRect
    let full: CGRect
    var body: some View {
        let dragging = !model.draggedEntries.isEmpty && model.destination.explorer, refusal = dragging ? model.dragRefusal : nil
        let top = content.minY, bottom = max(content.minY, safe.minY) + 58
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            if dragging {
                BarDropRefuser(model: model).frame(width: content.width, height: bottom - top).offset(x: content.minX, y: top)
            }
            if refusal == .bar {
                RoundedRectangle.rounded(Design.Radius.card).fill(Design.danger.opacity(0.14))
                    .overlay { RoundedRectangle.rounded(Design.Radius.card).strokeBorder(Design.danger, lineWidth: 2.5) }
                    .padding(6).frame(width: content.width, height: bottom - top).offset(x: content.minX, y: top)
                    .arrives(y: -14).allowsHitTesting(false)
            }
            if refusal != nil {
                Label("Release to Cancel", systemImage: "arrow.uturn.backward").font(.headline).foregroundStyle(.white)
                    .padding(.horizontal, Design.Space.l).frame(minHeight: Design.Size.touch)
                    .floatingGlass(.tinted(Design.danger))
                    .frame(width: content.width).offset(x: content.minX, y: bottom + Design.Space.s)
                    .arrives(y: -18, scale: 0.9, anchor: .top).allowsHitTesting(false)
            }
        }
        .frame(width: full.width, height: full.height, alignment: .topLeading)
        .motion(Design.Motion.quick, value: refusal)
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// Lies over the top bar only during a drag of the explorer's own rows and answers "cancel": the system then takes
/// the rows back to their places. Drags from other apps do not see it.
private struct BarDropRefuser: UIViewRepresentable {
    let model: AppModel
    func makeCoordinator() -> Handler { Handler(model) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.backgroundColor = .clear; view.isAccessibilityElement = false
        view.addInteraction(UIDropInteraction(delegate: context.coordinator))
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {}

    @MainActor final class Handler: NSObject, UIDropInteractionDelegate {
        private weak var model: AppModel?
        init(_ model: AppModel) { self.model = model }
        func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool { session.localDragSession != nil && model?.activeExplorerDrag != nil }
        func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
            model?.refuseDrag(.bar)
            return UIDropProposal(operation: .cancel)
        }
        func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) { model?.refuseDrag(nil) }
        func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) { model?.refuseDrag(nil) }
    }
}
